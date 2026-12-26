package com.carriez.flutter_hbb

import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaCodecList
import android.media.MediaFormat
import android.os.Build
import android.os.Handler
import android.os.HandlerThread
import android.os.Looper
import android.os.SystemClock
import android.util.Log
import android.view.Surface
import androidx.annotation.Keep
import ffi.FFI
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import io.flutter.view.TextureRegistry
import java.util.ArrayDeque

class PrivateDeskDecoder(private val engine: FlutterEngine) {
    private val channel = MethodChannel(engine.dartExecutor.binaryMessenger, "private_desk/video")
    private val main = Handler(Looper.getMainLooper())
    private val worker = HandlerThread("PrivateDeskDecoder").apply { start() }
    private val handler = Handler(worker.looper)
    private val lock = Object()
    @Volatile private var current: Session? = null
    private var closed = false

    private class Packet(val codec: Int, val key: Boolean, val data: ByteArray)
    private class Session(
        val peer: String, val display: Int, val width: Int, val height: Int,
        val texture: TextureRegistry.SurfaceTextureEntry, val surface: Surface
    ) {
        val queue = ArrayDeque<Packet>()
        @Volatile var failed = false
        var codec: MediaCodec? = null
        var codecType = 0
        var decoder = ""
        var lowLatency = false
        var announced = false
        var frames = 0
        var decodeTotalMs = 0.0
        var statsAt = SystemClock.elapsedRealtime()
        var released = false
    }

    init {
        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "start" -> {
                    val peer = call.argument<String>("peer")
                    val display = call.argument<Int>("display")
                    val width = call.argument<Int>("width")
                    val height = call.argument<Int>("height")
                    if (closed || peer == null || display == null || width == null || height == null || width <= 0 || height <= 0) {
                        result.success(false)
                    } else {
                        result.success(start(peer, display, width, height))
                    }
                }
                "stop" -> { stop(); result.success(true) }
                else -> result.notImplemented()
            }
        }
    }

    private fun start(peer: String, display: Int, width: Int, height: Int): Boolean {
        val old = current
        if (old != null && !old.failed && old.peer == peer && old.display == display && old.width == width && old.height == height) return true
        stop()
        return try {
            val texture = engine.renderer.createSurfaceTexture()
            try {
                texture.surfaceTexture().setDefaultBufferSize(width, height)
                val session = Session(peer, display, width, height, texture, Surface(texture.surfaceTexture()))
                current = session
                try {
                    FFI.setPrivateDeskDecoder(this)
                } catch (e: Exception) {
                    current = null
                    session.surface.release()
                    throw e
                }
                handler.post { pump(session) }
                true
            } catch (e: Exception) {
                texture.release()
                throw e
            }
        } catch (e: Exception) {
            current = null
            Log.w("PrivateDeskDecoder", "创建视频纹理失败", e)
            false
        }
    }

    private fun stop() {
        val session = current ?: return
        current = null
        FFI.setPrivateDeskDecoder(null)
        synchronized(lock) { session.queue.clear(); lock.notifyAll() }
        notifyVideo(session, -1, null)
        handler.post { release(session) }
    }

    fun close() {
        if (closed) return
        closed = true
        stop()
        channel.setMethodCallHandler(null)
        handler.post { worker.quitSafely() }
    }

    // Rust 接收线程只等待短暂背压；解码和释放均在专用线程执行。
    @Keep
    fun submit(peer: String, display: Int, codec: Int, key: Boolean, data: ByteArray): Boolean {
        val session = current ?: return false
        if (session.peer != peer || session.display != display || session.failed) return false
        if (codec == 0) {
            fail(session, "软件解码")
            return false
        }
        if (codec != 264 && codec != 265) return false
        synchronized(lock) {
            if (session.queue.size >= 8 && current === session && !session.failed) {
                try { lock.wait(3) } catch (_: InterruptedException) { Thread.currentThread().interrupt() }
            }
            if (current !== session || session.failed) return false
            if (session.queue.size >= 8) {
                fail(session, "解码队列已满")
                return false
            }
            session.queue.addLast(Packet(codec, key, data))
        }
        return true
    }

    private fun pump(session: Session) {
        if (current !== session || session.failed) return
        try {
            val packet = synchronized(lock) { session.queue.peekFirst() }
            if (packet != null) {
                if (session.codec == null || session.codecType != packet.codec) {
                    if (!packet.key || !hasParameterSets(packet.data, packet.codec)) {
                        fail(session, "关键帧缺少视频参数")
                        return
                    }
                    releaseCodec(session)
                    configure(session, packet.codec)
                }
                val decoder = session.codec ?: throw IllegalStateException("解码器不可用")
                val index = decoder.dequeueInputBuffer(0)
                if (index >= 0) {
                    val buffer = decoder.getInputBuffer(index) ?: throw IllegalStateException("解码输入缓冲区不可用")
                    if (buffer.capacity() < packet.data.size) throw IllegalStateException("视频帧超过输入缓冲区")
                    buffer.clear()
                    buffer.put(packet.data)
                    decoder.queueInputBuffer(index, 0, packet.data.size, SystemClock.elapsedRealtimeNanos() / 1000, 0)
                    synchronized(lock) { session.queue.pollFirst(); lock.notifyAll() }
                }
            }
            val decoder = session.codec
            if (decoder != null) {
                val info = MediaCodec.BufferInfo()
                while (true) {
                    val index = decoder.dequeueOutputBuffer(info, 0)
                    if (index == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) continue
                    if (index < 0) break
                    val render = info.size > 0
                    decoder.releaseOutputBuffer(index, render)
                    if (render) {
                        session.frames++
                        session.decodeTotalMs += (SystemClock.elapsedRealtimeNanos() / 1000 - info.presentationTimeUs).coerceAtLeast(0) / 1000.0
                        val now = SystemClock.elapsedRealtime()
                        if (!session.announced || now - session.statsAt >= 1000) {
                            val elapsed = (now - session.statsAt).coerceAtLeast(1)
                            val fps = if (session.announced) (session.frames * 1000L / elapsed).toInt() else 0
                            val decodeMs = session.decodeTotalMs / session.frames
                            session.announced = true
                            session.frames = 0
                            session.decodeTotalMs = 0.0
                            session.statsAt = now
                            main.post { if (current === session && !session.failed) notifyVideo(session, session.texture.id(), null, fps, decodeMs) }
                        }
                    }
                }
            }
            handler.postDelayed({ pump(session) }, 5)
        } catch (e: Exception) {
            Log.w("PrivateDeskDecoder", "硬件解码失败", e)
            fail(session, "硬件解码失败")
        }
    }

    private fun configure(session: Session, type: Int) {
        val mime = if (type == 264) MediaFormat.MIMETYPE_VIDEO_AVC else MediaFormat.MIMETYPE_VIDEO_HEVC
        val candidates = MediaCodecList(MediaCodecList.REGULAR_CODECS).codecInfos.filter { info ->
            !info.isEncoder && info.supportedTypes.any { it.equals(mime, true) } &&
                if (Build.VERSION.SDK_INT >= 29) info.isHardwareAccelerated else {
                    val name = info.name.lowercase()
                    !name.startsWith("omx.google.") && !name.startsWith("c2.android.") && !name.startsWith("omx.ffmpeg.")
                }
        }
        for (info in candidates) {
            val caps = try { info.getCapabilitiesForType(mime) } catch (_: Exception) { continue }
            val supported = try { caps.videoCapabilities.isSizeSupported(session.width, session.height) } catch (_: Exception) { false }
            if (!supported) continue
            val lowLatency = Build.VERSION.SDK_INT >= 30 && caps.isFeatureSupported(MediaCodecInfo.CodecCapabilities.FEATURE_LowLatency)
            for (low in if (lowLatency) listOf(true, false) else listOf(false)) {
                var codec: MediaCodec? = null
                try {
                    val format = MediaFormat.createVideoFormat(mime, session.width, session.height)
                    if (low && Build.VERSION.SDK_INT >= 30) format.setInteger(MediaFormat.KEY_LOW_LATENCY, 1)
                    // 实时优先级不指定固定处理帧率，交由硬件按实际能力调度。
                    if (low && Build.VERSION.SDK_INT >= 23) format.setInteger(MediaFormat.KEY_PRIORITY, 0)
                    codec = MediaCodec.createByCodecName(info.name)
                    codec.configure(format, session.surface, null, 0)
                    codec.start()
                    session.codec = codec
                    session.codecType = type
                    session.decoder = info.name
                    session.lowLatency = low
                    return
                } catch (e: Exception) {
                    Log.w("PrivateDeskDecoder", "解码器 ${info.name} 初始化失败", e)
                    try { codec?.release() } catch (_: Exception) { }
                }
            }
        }
        throw IllegalStateException("没有可用的硬件解码器")
    }

    // 仅在关键帧携带完整参数集时切换，确保硬件解码器能独立启动。
    private fun hasParameterSets(data: ByteArray, type: Int): Boolean {
        var vps = type == 264
        var sps = false
        var pps = false
        var i = 0
        while (i + 3 < data.size) {
            val offset = when {
                data[i] == 0.toByte() && data[i + 1] == 0.toByte() && data[i + 2] == 1.toByte() -> 3
                i + 4 < data.size && data[i] == 0.toByte() && data[i + 1] == 0.toByte() && data[i + 2] == 0.toByte() && data[i + 3] == 1.toByte() -> 4
                else -> { i++; continue }
            }
            val header = data[i + offset].toInt() and 0xff
            val nal = if (type == 264) header and 31 else (header shr 1) and 63
            if (type == 264) {
                if (nal == 7) sps = true
                if (nal == 8) pps = true
            } else {
                if (nal == 32) vps = true
                if (nal == 33) sps = true
                if (nal == 34) pps = true
            }
            i += offset + 1
        }
        return vps && sps && pps
    }

    private fun fail(session: Session, reason: String) {
        synchronized(lock) {
            if (current !== session || session.failed) return
            session.failed = true
            session.queue.clear()
            lock.notifyAll()
        }
        main.post {
            if (current === session) {
                FFI.setPrivateDeskDecoder(null)
                notifyVideo(session, -1, reason)
            }
        }
        handler.post { release(session) }
    }

    private fun releaseCodec(session: Session) {
        val codec = session.codec ?: return
        session.codec = null
        try { codec.stop() } catch (e: Exception) { Log.w("PrivateDeskDecoder", "停止解码器失败", e) }
        try { codec.release() } catch (e: Exception) { Log.w("PrivateDeskDecoder", "释放解码器失败", e) }
    }

    private fun release(session: Session) {
        if (session.released) return
        session.released = true
        releaseCodec(session)
        try { session.surface.release() } catch (e: Exception) { Log.w("PrivateDeskDecoder", "释放解码表面失败", e) }
        main.post { session.texture.release() }
    }

    private fun notifyVideo(session: Session, textureId: Long, reason: String?, fps: Int = 0, decodeMs: Double = 0.0) {
        val event = mutableMapOf<String, Any>("peer" to session.peer, "display" to session.display,
            "textureId" to textureId, "decoder" to session.decoder, "lowLatency" to session.lowLatency,
            "fps" to fps, "decodeMs" to decodeMs)
        if (reason != null) event["reason"] = reason
        channel.invokeMethod("onVideo", event)
    }
}
