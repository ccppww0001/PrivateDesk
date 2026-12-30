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
import android.view.SurfaceHolder
import android.view.SurfaceView
import android.view.View
import android.content.Context
import android.content.pm.ActivityInfo
import io.flutter.plugin.common.StandardMessageCodec
import io.flutter.plugin.platform.PlatformView
import io.flutter.plugin.platform.PlatformViewFactory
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
    private var hdrView: SurfaceView? = null
    @Volatile private var hdrSurface: Surface? = null
    private var originalColorMode: Int? = null
    // Flutter 需要先用软件首帧建立坐标。只暂存该会话的连续帧，交接后立即清空。
    private var preparingPeer: String? = null
    private var preparingDisplay = -1
    private val startup = ArrayDeque<Packet>()

    private class Packet(val codec: Int, val key: Boolean, var data: ByteArray)
    private class Session(
        val peer: String, val display: Int, val width: Int, val height: Int,
        val texture: TextureRegistry.SurfaceTextureEntry, val surface: Surface,
        val allowHdr: Boolean, val sdr10: Boolean
    ) {
        val queue = ArrayDeque<Packet>()
        val inputs = ArrayDeque<Int>()
        @Volatile var awaitingFirst = true
        @Volatile var waitingForKey = false
        @Volatile var resyncs = 0
        @Volatile var queueWaits = 0
        var reused = false
        @Volatile var failed = false
        var codec: MediaCodec? = null
        var codecType = 0
        var decoder = ""
        var lowLatency = false
        var lowLatencyStatus = "未请求"
        var lowLatencyAdvertised = false
        var lowLatencyRequested = false
        var vendorParameters = emptyList<String>()
        var decoderHdr10 = false
        var main10 = false
        var outputColor = ""
        var headroom = 0f
        var hdrOffered = false
        @Volatile var hdrOutputVerified = false
        @Volatile var hdrRendered = false
        var hdrOutputFormat = ""
        var hdrMetadata = false
        @Volatile var hdrSurfaceRequested = false
        var forceNormal = false
        var initialPacket: Packet? = null
        val submitted = AtomicInteger()
        var announced = false
        var frames = 0
        val consumed = AtomicInteger()
        var decodeTotalMs = 0.0
        var statsAt = SystemClock.elapsedRealtime()
        var released = false
    }

    init {
        engine.platformViewsController.registry.registerViewFactory("private_desk/hdr_surface", object : PlatformViewFactory(StandardMessageCodec.INSTANCE) {
            override fun create(context: Context, viewId: Int, args: Any?): PlatformView {
                val view = SurfaceView(context)
                val owner = current
                // 仅对本次原生显示层请求亮度比例，系统仍决定实际亮度。
                if (Build.VERSION.SDK_INT >= 35 && owner != null && owner.headroom > 1f) {
                    view.setDesiredHdrHeadroom(owner.headroom)
                }
                hdrView = view
                view.holder.addCallback(object : SurfaceHolder.Callback {
                    override fun surfaceCreated(holder: SurfaceHolder) {
                        if (hdrView !== view || current !== owner) return
                        hdrSurface = holder.surface
                        current?.let { session -> handler.post { pump(session) } }
                    }
                    override fun surfaceChanged(holder: SurfaceHolder, format: Int, width: Int, height: Int) = Unit
                    override fun surfaceDestroyed(holder: SurfaceHolder) {
                        if (hdrView !== view || current !== owner) return
                        hdrSurface = null
                        current?.let { session ->
                            if (session.hdrSurfaceRequested) fail(session, "高动态范围显示表面已销毁")
                        }
                    }
                })
                return object : PlatformView {
                    override fun getView(): View = view
                    override fun dispose() {
                        if (hdrView === view) {
                            hdrView = null
                            hdrSurface = null
                        }
                    }
                }
            }
        })
        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "prepare" -> {
                    if (!closed && Build.VERSION.SDK_INT >= 23) {
                        stop()
                        synchronized(lock) { preparingPeer = call.argument<String>("peer") }
                        FFI.setPrivateDeskDecoder(this)
                    }
                    result.success(null)
                }
                "start" -> {
                    val peer = call.argument<String>("peer")
                    val display = call.argument<Int>("display")
                    val width = call.argument<Int>("width")
                    val height = call.argument<Int>("height")
                    if (closed || Build.VERSION.SDK_INT < 23 || peer == null || display == null || width == null || height == null || width <= 0 || height <= 0) {
                        result.success("failed")
                    } else {
                        val started = start(peer, display, width, height, call.argument<Boolean>("allowHdr") != false, call.argument<Boolean>("sdr10") == true)
                        if (started) {
                            val white = call.argument<Int>("white") ?: 0
                            val target = call.argument<Int>("target") ?: 0
                            current?.headroom = if (white in 80..240 && target in 250..2000)
                                target.toFloat() / white else 0f
                        }
                        result.success(when {
                            !started -> "failed"
                            current?.reused == true -> "reused"
                            else -> "refresh"
                        })
                    }
                }
                "stop" -> { stop(); result.success(true) }
                else -> result.notImplemented()
            }
        }
    }

    private fun start(peer: String, display: Int, width: Int, height: Int, allowHdr: Boolean, sdr10: Boolean): Boolean {
        val old = current
        if (old != null && !old.failed && old.peer == peer && old.display == display && old.width == width && old.height == height) return true
        if (old != null) stop()
        return try {
            val texture = engine.renderer.createSurfaceTexture()
            try {
                texture.surfaceTexture().setDefaultBufferSize(width, height)
                val session = Session(peer, display, width, height, texture, Surface(texture.surfaceTexture()), allowHdr, sdr10)
                // 菜单动画也会重绘同一张纹理，只统计新视频缓冲区的时间戳。
                val surfaceTexture = texture.surfaceTexture()
                var lastTimestamp = 0L
                texture.setOnFrameConsumedListener {
                    if (current === session && !session.failed) {
                        val timestamp = surfaceTexture.timestamp
                        if (timestamp != 0L && timestamp != lastTimestamp) {
                            lastTimestamp = timestamp
                            session.consumed.incrementAndGet()
                        }
                    }
                }
                synchronized(lock) {
                    if (peer == preparingPeer && display == preparingDisplay && startup.isNotEmpty()) {
                        session.queue.addAll(startup)
                        session.submitted.set(startup.size)
                        session.reused = true
                    }
                    startup.clear()
                    preparingPeer = null
                    current = session
                }
                try {
                    FFI.setPrivateDeskDecoder(this)
                } catch (e: Exception) {
                    current = null
                    session.surface.release()
                    throw e
                }
                if (session.reused) handler.post { pump(session) }
                true
            } catch (e: Exception) {
                texture.release()
                throw e
            }
        } catch (e: Exception) {
            current = null
            stop()
            Log.w("PrivateDeskDecoder", "创建视频纹理失败", e)
            false
        }
    }

    private fun stop() {
        val session = current
        synchronized(lock) {
            preparingPeer = null
            startup.clear()
            current = null
        }
        FFI.setPrivateDeskDecoder(null)
        hdrView = null
        hdrSurface = null
        if (session == null) return
        FFI.setPrivateDeskHdrCapability(session.peer, false)
        if (Build.VERSION.SDK_INT >= 26) originalColorMode?.let { window.colorMode = it; originalColorMode = null }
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

    @Keep
    fun maxRefreshHz(): Int = Math.round(maxRefreshRate())

    private fun maxRefreshRate(): Float {
        val display = window.decorView.display ?: return 0f
        if (Build.VERSION.SDK_INT < 23) return 0f
        val mode = display.mode
        return display.supportedModes.filter {
            it.physicalWidth == mode.physicalWidth && it.physicalHeight == mode.physicalHeight
        }.maxOfOrNull { it.refreshRate } ?: 0f
    }

    // Rust 视频线程与网络收包线程独立。临时满队列只等待输入缓冲区归还，保留压缩帧的依赖关系。
    @Keep
    fun submit(peer: String, display: Int, codec: Int, key: Boolean, data: ByteArray): Boolean {
        val session = current ?: synchronized(lock) {
            current ?: run {
                if (peer != preparingPeer || (codec != 264 && codec != 265 && codec != 26510 && codec != 26511)) return false
                if (key) {
                    startup.clear()
                    preparingDisplay = display
                }
                if (display != preparingDisplay || (!key && startup.isEmpty())) return false
                if (startup.size >= 8 || startup.sumOf { it.data.size.toLong() } + data.size > 8388608L) {
                    startup.clear()
                    preparingPeer = null
                    return false
                }
                startup.addLast(Packet(codec, key, data))
                return true
            }
        }
        if (session.peer != peer || session.display != display || session.failed) return false
        if (codec == 0) {
            fail(session, "软件解码")
            return false
        }
        if (codec != 264 && codec != 265 && codec != 26510 && codec != 26511) return false
        synchronized(lock) {
            if (session.waitingForKey && !key) return true
            if (session.queue.size >= 8) {
                session.queueWaits++
                val deadline = SystemClock.elapsedRealtime() + if (session.awaitingFirst) 500L else 150L
                while (session.queue.size >= 8 && current === session && !session.failed) {
                    val remaining = deadline - SystemClock.elapsedRealtime()
                    if (remaining <= 0) break
                    try {
                        lock.wait(remaining)
                    } catch (_: InterruptedException) {
                        Thread.currentThread().interrupt()
                        return false
                    }
                }
            }
            if (current !== session || session.failed) return false
            if (session.queue.size >= 8) {
                if (session.waitingForKey) {
                    fail(session, "重新同步后解码器仍无可用输入缓冲区")
                    return false
                }
                // 交接超时后不再接收缺少参考帧的预测帧，继续显示上一张纹理，等待新的关键帧。
                session.waitingForKey = true
                val attempt = ++session.resyncs
                main.post {
                    if (current === session && !session.failed && session.waitingForKey && session.resyncs == attempt) {
                        channel.invokeMethod("requestKeyFrame", mapOf("peer" to peer, "display" to display))
                    }
                }
                main.postDelayed({
                    if (current === session && session.resyncs == attempt && session.waitingForKey) {
                        fail(session, "硬解重新同步等待关键帧超时")
                    }
                }, 3000)
                return true
            }
            session.waitingForKey = false
            session.queue.addLast(Packet(codec, key, data))
            session.submitted.incrementAndGet()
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
                    if (packet.codec == 26510 && (!session.hdrSurfaceRequested || hdrSurface?.isValid != true)) {
                        if (!session.hdrSurfaceRequested) {
                            session.hdrSurfaceRequested = true
                            main.post {
                                if (current === session && !session.failed) {
                                    if (Build.VERSION.SDK_INT >= 26 && originalColorMode == null) {
                                        originalColorMode = window.colorMode
                                        window.colorMode = ActivityInfo.COLOR_MODE_HDR
                                    }
                                    channel.invokeMethod("prepareHdrSurface", mapOf("peer" to session.peer, "display" to session.display))
                                }
                            }
                            handler.postDelayed({
                                if (current === session && !session.failed && session.hdrSurfaceRequested &&
                                    hdrSurface?.isValid != true) fail(session, "高动态范围显示表面创建超时")
                            }, 3000)
                        }
                        return
                    }
                    val stream = if (packet.key) parseAnnexB(packet.data, packet.codec) else null
                    if (stream == null) {
                        fail(session, "关键帧缺少视频参数")
                        return
                    }
                    releaseCodec(session)
                    session.initialPacket = Packet(packet.codec, packet.key, packet.data)
                    session.codecType = packet.codec
                    session.announced = false
                    session.frames = 0
                    session.decodeTotalMs = 0.0
                    session.hdrRendered = false
                    if (packet.codec != 26510 && session.hdrSurfaceRequested) {
                        session.hdrSurfaceRequested = false
                        main.post {
                            if (Build.VERSION.SDK_INT >= 26) originalColorMode?.let { window.colorMode = it; originalColorMode = null }
                            channel.invokeMethod("removeHdrSurface", mapOf("peer" to session.peer, "display" to session.display))
                        }
                    }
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
            val render = info.size > 0 && (info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG) == 0 &&
                (session.codecType != 26510 || session.hdrOutputVerified)
            try {
                codec.releaseOutputBuffer(index, render)
            } catch (e: IllegalStateException) {
                fail(session, "硬件画面提交失败")
                return
            }
            if (!render) return
            session.awaitingFirst = false
            session.initialPacket = null
            session.frames++
            session.decodeTotalMs += (SystemClock.elapsedRealtimeNanos() / 1000 - info.presentationTimeUs).coerceAtLeast(0) / 1000.0
            val now = SystemClock.elapsedRealtime()
            if (!session.announced || now - session.statsAt >= 1000) {
                val elapsed = (now - session.statsAt).coerceAtLeast(1)
                val fps = if (session.announced) (session.frames * 1000L / elapsed).toInt() else 0
                val consumed = session.consumed.getAndSet(0)
                val submitted = session.submitted.getAndSet(0)
                val decoded = session.frames
                val textureFps = if (session.announced) (consumed * 1000L / elapsed).toInt() else 0
                val decodeMs = session.decodeTotalMs / session.frames
                session.announced = true
                session.frames = 0
                session.decodeTotalMs = 0.0
                session.statsAt = now
                main.post {
                    if (current === session && !session.failed) {
                        // 每个显示器独立探测，旧屏失败只结束原来的解码会话。
                        // 十位普通画面只要求解码器支持 Main10，不要求屏幕具备 HDR。
                        if (!session.hdrOffered && session.codecType == 265 &&
                            ((session.sdr10 && session.main10 && Build.VERSION.SDK_INT >= 24) ||
                            (!session.sdr10 && session.allowHdr &&
                            session.decoderHdr10 && Build.VERSION.SDK_INT >= 26 &&
                            window.decorView.display?.hdrCapabilities?.supportedHdrTypes
                                ?.contains(android.view.Display.HdrCapabilities.HDR_TYPE_HDR10) == true))) {
                            session.hdrOffered = true
                            FFI.setPrivateDeskHdrCapability(session.peer, true)
                        }
                        notifyVideo(session, session.texture.id(), null, fps, decodeMs, textureFps, submitted, decoded, consumed, elapsed)
                    }
                }
            }
        }

        override fun onError(codec: MediaCodec, error: MediaCodec.CodecException) {
            if (active(codec) && !retryNormal(session)) fail(session, "硬件解码器异常")
        }

        override fun onOutputFormatChanged(codec: MediaCodec, format: MediaFormat) {
            if (!active(codec)) return
            if (session.codecType != 26510) {
                if (Build.VERSION.SDK_INT < 24) return
                fun field(key: String) = if (format.containsKey(key)) format.getInteger(key) else -1
                val standard = field(MediaFormat.KEY_COLOR_STANDARD)
                val range = field(MediaFormat.KEY_COLOR_RANGE)
                val transfer = field(MediaFormat.KEY_COLOR_TRANSFER)
                val name = when (standard) {
                    MediaFormat.COLOR_STANDARD_BT709 -> "BT.709"
                    MediaFormat.COLOR_STANDARD_BT601_NTSC, MediaFormat.COLOR_STANDARD_BT601_PAL -> "BT.601"
                    MediaFormat.COLOR_STANDARD_BT2020 -> "BT.2020"
                    else -> "?"
                }
                val limits = when (range) {
                    MediaFormat.COLOR_RANGE_LIMITED -> "limited"
                    MediaFormat.COLOR_RANGE_FULL -> "full"
                    else -> "?"
                }
                session.outputColor = "$name · $limits · " + when (transfer) {
                    MediaFormat.COLOR_TRANSFER_SDR_VIDEO -> "SDR"
                    MediaFormat.COLOR_TRANSFER_ST2084 -> "PQ"
                    else -> "?"
                }
                if (session.codecType == 26511 && (standard != MediaFormat.COLOR_STANDARD_BT709 ||
                    range != MediaFormat.COLOR_RANGE_LIMITED || transfer != MediaFormat.COLOR_TRANSFER_SDR_VIDEO)) {
                    fail(session, "十位普通画面色彩未确认")
                }
                return
            }
            val verified = Build.VERSION.SDK_INT >= 24 &&
                format.containsKey(MediaFormat.KEY_COLOR_STANDARD) &&
                format.containsKey(MediaFormat.KEY_COLOR_TRANSFER) &&
                format.containsKey(MediaFormat.KEY_COLOR_RANGE) &&
                format.getInteger(MediaFormat.KEY_COLOR_STANDARD) == MediaFormat.COLOR_STANDARD_BT2020 &&
                format.getInteger(MediaFormat.KEY_COLOR_TRANSFER) == MediaFormat.COLOR_TRANSFER_ST2084 &&
                format.getInteger(MediaFormat.KEY_COLOR_RANGE) == MediaFormat.COLOR_RANGE_LIMITED
            if (!verified) {
                fail(session, "解码器输出未确认高动态范围色彩")
                return
            }
            // Surface 模式的私有格式值并不代表八位或十位。单独报告驱动提供的信息。
            val value = if (format.containsKey(MediaFormat.KEY_COLOR_FORMAT)) format.getInteger(MediaFormat.KEY_COLOR_FORMAT) else -1
            session.hdrOutputFormat = when (value) {
                54 -> "P010"
                -1 -> "位深未报告"
                else -> "格式 0x${value.toString(16)}，位深未报告"
            }
            session.hdrMetadata = format.getByteBuffer(MediaFormat.KEY_HDR_STATIC_INFO)?.remaining() == 25
            session.hdrOutputVerified = true
        }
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
            val main10 = caps.profileLevels.any { it.profile == MediaCodecInfo.CodecProfileLevel.HEVCProfileMain10 }
            if (type == 26511 && !main10) continue
            if (type == 26510 && caps.profileLevels.none {
                    it.profile == MediaCodecInfo.CodecProfileLevel.HEVCProfileMain10HDR10 ||
                        (Build.VERSION.SDK_INT >= 29 && it.profile == MediaCodecInfo.CodecProfileLevel.HEVCProfileMain10HDR10Plus)
                }) continue
            val lowLatency = Build.VERSION.SDK_INT >= 30 && caps.isFeatureSupported(MediaCodecInfo.CodecCapabilities.FEATURE_LowLatency)
            for (low in if (Build.VERSION.SDK_INT >= 30 && !session.forceNormal) listOf(true, false) else listOf(false)) {
                var codec: MediaCodec? = null
                try {
                    val format = MediaFormat.createVideoFormat(mime, session.width, session.height)
                    if (type == 26510 && Build.VERSION.SDK_INT >= 24) {
                        format.setInteger(MediaFormat.KEY_PROFILE, MediaCodecInfo.CodecProfileLevel.HEVCProfileMain10HDR10)
                        format.setInteger(MediaFormat.KEY_COLOR_STANDARD, MediaFormat.COLOR_STANDARD_BT2020)
                        format.setInteger(MediaFormat.KEY_COLOR_TRANSFER, MediaFormat.COLOR_TRANSFER_ST2084)
                        format.setInteger(MediaFormat.KEY_COLOR_RANGE, MediaFormat.COLOR_RANGE_LIMITED)
                    }
                    if (type == 26511 && Build.VERSION.SDK_INT >= 24) {
                        format.setInteger(MediaFormat.KEY_PROFILE, MediaCodecInfo.CodecProfileLevel.HEVCProfileMain10)
                        format.setInteger(MediaFormat.KEY_COLOR_STANDARD, MediaFormat.COLOR_STANDARD_BT709)
                        format.setInteger(MediaFormat.KEY_COLOR_TRANSFER, MediaFormat.COLOR_TRANSFER_SDR_VIDEO)
                        format.setInteger(MediaFormat.KEY_COLOR_RANGE, MediaFormat.COLOR_RANGE_LIMITED)
                    }
                    stream.config.forEachIndexed { index, bytes ->
                        format.setByteBuffer("csd-$index", ByteBuffer.wrap(bytes))
                    }
                    if (low && Build.VERSION.SDK_INT >= 30) format.setInteger(MediaFormat.KEY_LOW_LATENCY, 1)
                    // 实时优先级不指定固定处理帧率，交由硬件按实际能力调度。
                    if (low && Build.VERSION.SDK_INT >= 23) format.setInteger(MediaFormat.KEY_PRIORITY, 0)
                    codec = MediaCodec.createByCodecName(info.name)
                    codec.setCallback(callbacks(session), handler)
                    if (type == 26510 && Build.VERSION.SDK_INT >= 23) {
                        codec.setOnFrameRenderedListener({ source, _, _ ->
                            if (session.codec === source && session.hdrOutputVerified && !session.hdrRendered) {
                                session.hdrRendered = true
                                session.announced = false
                            }
                        }, handler)
                    }
                    codec.configure(format, if (type == 26510) hdrSurface ?: error("高动态范围显示表面不可用") else session.surface, null, 0)
                    codec.start()
                    session.codec = codec
                    session.codecType = type
                    session.main10 = main10
                    session.outputColor = ""
                    session.hdrOutputVerified = false
                    session.decoder = info.name
                    session.lowLatencyAdvertised = lowLatency
                    session.lowLatencyRequested = low
                    // 配置成功只表示请求被接受，驱动是否实际启用无法由此确认。
                    session.lowLatency = false
                    session.lowLatencyStatus = when {
                        low && lowLatency -> "系统声明支持，已请求，实际状态未知"
                        low -> "系统未声明支持，已试探请求，实际状态未知"
                        session.forceNormal -> "低延迟启动失败，已回退普通硬件解码"
                        Build.VERSION.SDK_INT < 30 -> "系统版本不支持标准低延迟请求"
                        else -> "低延迟请求失败，已回退普通硬件解码"
                    }
                    session.vendorParameters = if (Build.VERSION.SDK_INT >= 31) {
                        try { codec.supportedVendorParameters.toList() } catch (_: Exception) { emptyList() }
                    } else emptyList()
                    session.decoderHdr10 = (type != 264) && caps.profileLevels.any {
                        it.profile == MediaCodecInfo.CodecProfileLevel.HEVCProfileMain10HDR10 ||
                            (Build.VERSION.SDK_INT >= 29 && it.profile == MediaCodecInfo.CodecProfileLevel.HEVCProfileMain10HDR10Plus)
                    }
                    session.awaitingFirst = true
                    // 启动成功但驱动未输出首帧时，静止桌面也能退回软件显示。
                    handler.postDelayed({
                        if (session.codec === codec && session.awaitingFirst) {
                            if (!retryNormal(session)) fail(session, "硬件解码器未输出首帧")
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

    // 首帧前的低延迟尝试失败时，用原始关键帧重新启动普通硬件解码。
    private fun retryNormal(session: Session): Boolean {
        val packet = session.initialPacket ?: return false
        if (!session.awaitingFirst || !session.lowLatencyRequested || session.forceNormal) return false
        session.forceNormal = true
        releaseCodec(session)
        synchronized(lock) { session.queue.addFirst(packet) }
        pump(session)
        return true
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
                if (session.hdrOffered || session.codecType == 26510 || session.hdrSurfaceRequested) {
                    FFI.setPrivateDeskHdrCapability(session.peer, false)
                    if (Build.VERSION.SDK_INT >= 26) originalColorMode?.let { window.colorMode = it; originalColorMode = null }
                }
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
                            decodeMs: Double = 0.0, textureFps: Int = 0, submitted: Int = 0,
                            decoded: Int = 0, consumed: Int = 0, statsMs: Long = 0) {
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
            "lowLatencyStatus" to session.lowLatencyStatus,
            "lowLatencyAdvertised" to session.lowLatencyAdvertised,
            "lowLatencyRequested" to session.lowLatencyRequested,
            "vendorParameters" to session.vendorParameters,
            "decoderHdr10" to session.decoderHdr10,
            "sdr10" to (textureId >= 0 && session.codecType == 26511 && !session.failed),
            "sdr10Selected" to session.sdr10,
            "outputColor" to session.outputColor,
            "hdrAllowed" to session.allowHdr,
            "hdrOffered" to (session.hdrOffered && !session.failed),
            "hdrSurface" to (textureId >= 0 && session.codecType == 26510 && session.hdrOutputVerified),
            "hdrRendered" to session.hdrRendered,
            "hdrOutputFormat" to session.hdrOutputFormat,
            "hdrMetadata" to session.hdrMetadata,
            "displayHdr10" to (Build.VERSION.SDK_INT >= 24 && display?.hdrCapabilities?.supportedHdrTypes
                ?.contains(android.view.Display.HdrCapabilities.HDR_TYPE_HDR10) == true),
            "reused" to session.reused, "submittedFrames" to submitted, "decodedFrames" to decoded,
            "queueWaits" to session.queueWaits, "resyncs" to session.resyncs,
            "textureFrames" to consumed, "statsMs" to statsMs,
            "fps" to fps, "decodeMs" to decodeMs, "textureFps" to textureFps,
            "refreshHz" to (display?.refreshRate?.toInt() ?: 0))
        if (reason != null) event["reason"] = reason
        if (textureId >= 0 && session.codecType == 26510 && session.hdrOutputVerified) {
            val view = hdrView
            if (view != null && view.width > 0 && view.height > 0) {
                event["surfaceSize"] = "${session.width}×${session.height} → ${view.width}×${view.height}"
            }
            if (Build.VERSION.SDK_INT >= 34 && display?.isHdrSdrRatioAvailable == true) {
                event["displayRatio"] = display.hdrSdrRatio.toDouble()
            }
        }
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
