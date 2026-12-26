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
import android.view.Window
import androidx.annotation.Keep
import ffi.FFI
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import io.flutter.view.TextureRegistry
import java.nio.ByteBuffer
import java.util.ArrayDeque
import java.util.concurrent.atomic.AtomicInteger

class PrivateDeskDecoder(private val engine: FlutterEngine, private val window: Window) {
    private val channel = MethodChannel(engine.dartExecutor.binaryMessenger, "private_desk/video")
    private val main = Handler(Looper.getMainLooper())
    private val worker = HandlerThread("PrivateDeskDecoder").apply { start() }
    private val handler = Handler(worker.looper)
    private val lock = Object()
    @Volatile private var current: Session? = null
    private var closed = false
    private var originalRate: Float? = null

    private class Packet(val codec: Int, val key: Boolean, var data: ByteArray)
    private class Session(
        val peer: String, val display: Int, val width: Int, val height: Int,
        val texture: TextureRegistry.SurfaceTextureEntry, val surface: Surface
    ) {
        val queue = ArrayDeque<Packet>()
        val inputs = ArrayDeque<Int>()
        var awaitingFirst = true
        @Volatile var failed = false
        var codec: MediaCodec? = null
        var codecType = 0
        var decoder = ""
        var lowLatency = false
        var announced = false
        var frames = 0
        val consumed = AtomicInteger()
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
                    if (closed || Build.VERSION.SDK_INT < 23 || peer == null || display == null || width == null || height == null || width <= 0 || height <= 0) {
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
                // Flutter 消费纹理与解码器提交输出是两个不同的计数点。
                texture.setOnFrameConsumedListener { session.consumed.incrementAndGet() }
                current = session
                try {
                    FFI.setPrivateDeskDecoder(this)
                } catch (e: Exception) {
                    current = null
                    session.surface.release()
                    throw e
                }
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
            if (session.queue.size == 1) handler.post { pump(session) }
        }
        return true
    }

    // 网络到帧和硬件归还输入缓冲区都会唤醒同一个线程，静止画面无需定时轮询。
    private fun pump(session: Session) {
        try {
            while (current === session && !session.failed) {
                val packet = synchronized(lock) { session.queue.peekFirst() } ?: return
                if (session.codec == null || session.codecType != packet.codec) {
                    val stream = if (packet.key) parseAnnexB(packet.data, packet.codec) else null
                    if (stream == null) {
                        fail(session, "关键帧缺少视频参数")
                        return
                    }
                    releaseCodec(session)
                    configure(session, packet.codec, stream)
                    packet.data = stream.frame
                }
                val decoder = session.codec ?: return
                val index = session.inputs.pollFirst() ?: return
                val buffer = decoder.getInputBuffer(index) ?: error("解码输入缓冲区不可用")
                if (buffer.capacity() < packet.data.size) error("视频帧超过输入缓冲区")
                buffer.clear()
                buffer.put(packet.data)
                decoder.queueInputBuffer(index, 0, packet.data.size, SystemClock.elapsedRealtimeNanos() / 1000, 0)
                synchronized(lock) { session.queue.pollFirst(); lock.notifyAll() }
            }
        } catch (e: Exception) {
            Log.w("PrivateDeskDecoder", "硬件解码失败", e)
            fail(session, "硬件解码初始化或输入失败")
        }
    }

    private fun callbacks(session: Session) = object : MediaCodec.Callback() {
        private fun active(codec: MediaCodec) =
            current === session && session.codec === codec && !session.failed

        override fun onInputBufferAvailable(codec: MediaCodec, index: Int) {
            if (!active(codec)) return
            session.inputs.addLast(index)
            pump(session)
        }

        override fun onOutputBufferAvailable(codec: MediaCodec, index: Int, info: MediaCodec.BufferInfo) {
            if (!active(codec)) return
            val render = info.size > 0 && (info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG) == 0
            try {
                codec.releaseOutputBuffer(index, render)
            } catch (e: IllegalStateException) {
                fail(session, "硬件画面提交失败")
                return
            }
            if (!render) return
            session.awaitingFirst = false
            session.frames++
            session.decodeTotalMs += (SystemClock.elapsedRealtimeNanos() / 1000 - info.presentationTimeUs).coerceAtLeast(0) / 1000.0
            val now = SystemClock.elapsedRealtime()
            if (!session.announced || now - session.statsAt >= 1000) {
                val elapsed = (now - session.statsAt).coerceAtLeast(1)
                val fps = if (session.announced) (session.frames * 1000L / elapsed).toInt() else 0
                val consumed = session.consumed.getAndSet(0)
                val textureFps = if (session.announced) (consumed * 1000L / elapsed).toInt() else 0
                val decodeMs = session.decodeTotalMs / session.frames
                session.announced = true
                session.frames = 0
                session.decodeTotalMs = 0.0
                session.statsAt = now
                main.post {
                    if (current === session && !session.failed) {
                        notifyVideo(session, session.texture.id(), null, fps, decodeMs, textureFps)
                    }
                }
            }
        }

        override fun onError(codec: MediaCodec, error: MediaCodec.CodecException) {
            if (active(codec)) fail(session, "硬件解码器异常")
        }

        override fun onOutputFormatChanged(codec: MediaCodec, format: MediaFormat) = Unit
    }

    private fun configure(session: Session, type: Int, stream: VideoStart) {
        val mime = if (type == 264) MediaFormat.MIMETYPE_VIDEO_AVC else MediaFormat.MIMETYPE_VIDEO_HEVC
        val candidates = MediaCodecList(MediaCodecList.REGULAR_CODECS).codecInfos.filter { info ->
            !info.isEncoder && info.supportedTypes.any { it.equals(mime, true) } &&
                if (Build.VERSION.SDK_INT >= 29) info.isHardwareAccelerated else {
                    val name = info.name.lowercase()
                    !name.startsWith("omx.google.") && !name.startsWith("c2.android.") && !name.startsWith("omx.ffmpeg.")
                }
        }
        // 天玑固件常见 c2.mtk 和 OMX.MTK，仍以系统报告的硬件能力和尺寸为准。
        val ordered = candidates.sortedByDescending {
            it.name.startsWith("c2.mtk.", true) || it.name.startsWith("OMX.MTK.", true)
        }
        for (info in ordered) {
            val caps = try { info.getCapabilitiesForType(mime) } catch (_: Exception) { continue }
            val supported = caps.videoCapabilities?.isSizeSupported(session.width, session.height) == true
            if (!supported) continue
            val lowLatency = Build.VERSION.SDK_INT >= 30 && caps.isFeatureSupported(MediaCodecInfo.CodecCapabilities.FEATURE_LowLatency)
            for (low in if (lowLatency) listOf(true, false) else listOf(false)) {
                var codec: MediaCodec? = null
                try {
                    val format = MediaFormat.createVideoFormat(mime, session.width, session.height)
                    stream.config.forEachIndexed { index, bytes ->
                        format.setByteBuffer("csd-$index", ByteBuffer.wrap(bytes))
                    }
                    if (low && Build.VERSION.SDK_INT >= 30) format.setInteger(MediaFormat.KEY_LOW_LATENCY, 1)
                    // 实时优先级不指定固定处理帧率，交由硬件按实际能力调度。
                    if (low && Build.VERSION.SDK_INT >= 23) format.setInteger(MediaFormat.KEY_PRIORITY, 0)
                    codec = MediaCodec.createByCodecName(info.name)
                    codec.setCallback(callbacks(session), handler)
                    codec.configure(format, session.surface, null, 0)
                    codec.start()
                    session.codec = codec
                    session.codecType = type
                    session.decoder = info.name
                    session.lowLatency = low
                    session.awaitingFirst = true
                    // 启动成功但驱动未输出首帧时，静止桌面也能退回软件显示。
                    handler.postDelayed({
                        if (session.codec === codec && session.awaitingFirst) {
                            fail(session, "硬件解码器未输出首帧")
                        }
                    }, 1500)
                    return
                } catch (e: Exception) {
                    Log.w("PrivateDeskDecoder", "解码器 ${info.name} 初始化失败", e)
                    try { codec?.release() } catch (_: Exception) { }
                }
            }
        }
        throw IllegalStateException("没有可用的硬件解码器")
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
        session.inputs.clear()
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

    private fun notifyVideo(session: Session, textureId: Long, reason: String?, fps: Int = 0,
                            decodeMs: Double = 0.0, textureFps: Int = 0) {
        // 仅在实际输出超过 60 帧时向系统申请高刷新率，不改变分辨率和全局设置。
        val display = window.decorView.display
        if (textureId < 0) {
            originalRate?.let { rate ->
                window.attributes = window.attributes.apply { preferredRefreshRate = rate }
                originalRate = null
            }
        } else if (fps > 60 && originalRate == null && display != null && Build.VERSION.SDK_INT >= 23) {
            val mode = display.mode
            val rate = display.supportedModes.filter {
                it.physicalWidth == mode.physicalWidth && it.physicalHeight == mode.physicalHeight
            }.maxOfOrNull { it.refreshRate }
            if (rate != null && rate > display.refreshRate && window.attributes.preferredDisplayModeId == 0) {
                originalRate = window.attributes.preferredRefreshRate
                window.attributes = window.attributes.apply { preferredRefreshRate = rate }
            }
        }
        val event = mutableMapOf<String, Any>("peer" to session.peer, "display" to session.display,
            "textureId" to textureId, "decoder" to session.decoder, "lowLatency" to session.lowLatency,
            "fps" to fps, "decodeMs" to decodeMs, "textureFps" to textureFps,
            "refreshHz" to (display?.refreshRate?.toInt() ?: 0))
        if (reason != null) event["reason"] = reason
        channel.invokeMethod("onVideo", event)
    }
}

// Android 要求 H.264 的序列和图像参数分开传递，H.265 则按视频、序列、图像参数拼接。
// 仅在解码器启动时拆分 Annex B 首帧，普通帧原样入队。
internal class VideoStart(val config: List<ByteArray>, val frame: ByteArray)

internal fun parseAnnexB(data: ByteArray, codec: Int): VideoStart? {
    val start = byteArrayOf(0, 0, 0, 1)
    fun next(from: Int): Int {
        var i = from
        while (i + 2 < data.size) {
            if (data[i] == 0.toByte() && data[i + 1] == 0.toByte() && data[i + 2] == 1.toByte()) {
                return if (i > from && data[i - 1] == 0.toByte()) i - 1 else i
            }
            i++
        }
        return data.size
    }

    val sets = mutableMapOf<Int, ByteArray>()
    val prefix = java.io.ByteArrayOutputStream()
    var pos = next(0)
    while (pos < data.size) {
        val header = pos + if (data[pos + 2] == 1.toByte()) 3 else 4
        if (header >= data.size) return null
        val byte = data[header].toInt() and 255
        val type = if (codec == 264) byte and 31 else (byte shr 1) and 63
        if (if (codec == 264) type in 1..5 else type in 0..31) {
            val config = if (codec == 264) {
                listOf(sets[7] ?: return null, sets[8] ?: return null)
            } else {
                listOf((sets[32] ?: return null) + (sets[33] ?: return null) + (sets[34] ?: return null))
            }
            return VideoStart(config, prefix.toByteArray() + data.copyOfRange(pos, data.size))
        }
        val end = next(header + 1)
        if (if (codec == 264) type in 7..8 else type in 32..34) {
            sets[type] = start + data.copyOfRange(header, end)
        } else {
            prefix.write(data, pos, end - pos)
        }
        pos = end
    }
    return null
}
