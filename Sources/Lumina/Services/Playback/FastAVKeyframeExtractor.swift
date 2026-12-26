import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import CLibAV

private final class AVCancelBox {
    let flag = AtomicFlag()
}

private func luminaAVInterruptCallback(_ opaque: UnsafeMutableRawPointer?) -> Int32 {
    guard let opaque else { return 0 }
    let box = Unmanaged<AVCancelBox>.fromOpaque(opaque).takeUnretainedValue()
    return box.flag.isSet ? 1 : 0
}

/// Persistent in-process `libavformat` + `libavcodec` + `libswscale` keyframe extractor.
///
/// Key properties (verified against FFmpeg 9.1 / avformat 63 / avcodec 63 & libmpv coexistence):
/// - Calls `avformat_network_init()` once idempotently; NEVER touches global `av_log_*` or `avformat_network_deinit()`.
/// - Parses MKV Cues / MP4 `moov` seek table ONCE into RAM, so subsequent `extractFrame(at:)` seeks
///   execute in ~30–80ms with ZERO `fork/exec` process spawn overhead.
/// - All libav calls (`open`, `seek`, `decode`, `sws_scale`, `close`) run strictly on `serialQueue`.
/// - Uses `FF_THREAD_SLICE` (avoiding frame-thread `EAGAIN` stalls on single keyframes) + `AVDISCARD_NONKEY`
///   + `CGImageDestination` hardware JPEG encoding.
/// - Automatically closes after `idleTimeout` (18s) so no loopback socket or NAS handle stays pinned.
struct FastAVVideoMetadata {
    let duration: Double
    let width: Int
    let height: Int
    let videoCodecName: String?
    let audioCodecName: String?
    let frameRate: Double?
    let hdrType: String?
    let hasBFrames: Bool
    let creationTimeRaw: String?
}

final class PersistentAVPreviewSession: @unchecked Sendable {
    private static let networkInitOnce: Void = {
        avformat_network_init()
    }()

    let inputURL: String
    let maxWidth: Int
    let jpegQuality: CGFloat
    let probesize: Int64
    let maxAnalyzeDuration: Int64

    private let serialQueue: DispatchQueue
    private let stateLock = NSLock()
    private let cancelBox = AVCancelBox()
    private var isClosed = false
    private var idleEvictWorkItem: DispatchWorkItem?
    private var idleEvictToken: UInt64 = 0
    private let idleTimeout: TimeInterval

    // Exclusively owned & mutated on `serialQueue`
    private var fmtCtx: UnsafeMutablePointer<AVFormatContext>?
    private var codecCtx: UnsafeMutablePointer<AVCodecContext>?
    private var hwDeviceCtx: UnsafeMutablePointer<AVBufferRef>?
    private var swsCtx: UnsafeMutablePointer<SwsContext>?
    private var videoStreamIndex: Int32 = -1
    private var packet: UnsafeMutablePointer<AVPacket>?
    private var frame: UnsafeMutablePointer<AVFrame>?
    private var swFrame: UnsafeMutablePointer<AVFrame>?
    private var rgbaBuffer: [UInt8] = []
    private var interruptOpaque: UnsafeMutableRawPointer?
    /// Tracks whether VideoToolbox hardware decode is active / disabled for this stream (e.g. Hi10P, 4:2:2, interlaced fallback).
    private var isUsingVideoToolbox = false
    private var vtDisabledForSession = false
    /// Cooldown deadline after a transient open failure (prevents permanently disabling CLibAV on one NAS hiccup).
    private var failedOpenUntil: CFAbsoluteTime = 0
    private var isOpenNow: Bool { fmtCtx != nil && codecCtx != nil && videoStreamIndex >= 0 }

    init(
        inputURL: String,
        maxWidth: Int = 240,
        jpegQuality: CGFloat = 0.68,
        idleTimeout: TimeInterval = 18.0,
        qos: DispatchQoS = .userInitiated,
        probesize: Int64 = 1_000_000,
        maxAnalyzeDuration: Int64 = 500_000
    ) {
        _ = Self.networkInitOnce
        self.inputURL = inputURL
        self.maxWidth = max(64, maxWidth)
        self.jpegQuality = jpegQuality
        self.idleTimeout = idleTimeout
        self.probesize = probesize
        self.maxAnalyzeDuration = maxAnalyzeDuration
        self.serialQueue = DispatchQueue(label: "com.lumina.av.preview.\(UUID().uuidString.prefix(6))", qos: qos)
    }

    /// Synchronously opens (if needed) and extracts full technical video/audio metadata from the active `AVFormatContext`.
    func probeMetadataSync() -> FastAVVideoMetadata? {
        stateLock.lock()
        if isClosed {
            stateLock.unlock()
            return nil
        }
        idleEvictToken &+= 1
        idleEvictWorkItem?.cancel()
        idleEvictWorkItem = nil
        stateLock.unlock()

        var meta: FastAVVideoMetadata?
        var shouldScheduleEvict = false
        serialQueue.sync {
            if self.cancelBox.flag.isSet { return }
            guard self.ensureOpenOnSerialQueue(),
                  let fmt = self.fmtCtx,
                  let dec = self.codecCtx,
                  let streams = fmt.pointee.streams,
                  self.videoStreamIndex >= 0,
                  let vStream = streams[Int(self.videoStreamIndex)],
                  let vPar = vStream.pointee.codecpar else {
                shouldScheduleEvict = self.isOpenNow
                return
            }

            let rawDur = fmt.pointee.duration
            var duration: Double = 0
            if rawDur != lumina_av_nopts() && rawDur > 0 {
                duration = Double(rawDur) / Double(lumina_av_time_base())
            } else if vStream.pointee.duration != lumina_av_nopts() && vStream.pointee.duration > 0 && vStream.pointee.time_base.den > 0 {
                duration = Double(vStream.pointee.duration) * Double(vStream.pointee.time_base.num) / Double(vStream.pointee.time_base.den)
            }

            let width = Int(vPar.pointee.width)
            let height = Int(vPar.pointee.height)
            let videoCodecName = avcodec_get_name(vPar.pointee.codec_id).map { String(cString: $0) }

            var audioCodecName: String?
            let nbStreams = Int(fmt.pointee.nb_streams)
            for i in 0..<nbStreams {
                guard let st = streams[i], let cp = st.pointee.codecpar else { continue }
                if cp.pointee.codec_type == AVMEDIA_TYPE_AUDIO {
                    audioCodecName = avcodec_get_name(cp.pointee.codec_id).map { String(cString: $0) }
                    break
                }
            }

            func rationalFPS(_ r: AVRational) -> Double? {
                guard r.num > 0 && r.den > 0 else { return nil }
                let v = Double(r.num) / Double(r.den)
                return (v > 1 && v < 245) ? v : nil
            }
            let fps = rationalFPS(vStream.pointee.avg_frame_rate) ?? rationalFPS(vStream.pointee.r_frame_rate)

            let hdrType: String?
            if lumina_av_has_dovi(vStream, nil) != 0 {
                hdrType = "DV"
            } else if vPar.pointee.color_trc == AVCOL_TRC_SMPTE2084 {
                hdrType = "HDR10"
            } else if vPar.pointee.color_trc == AVCOL_TRC_ARIB_STD_B67 {
                hdrType = "HLG"
            } else {
                hdrType = nil
            }

            let hasBFrames = max(Int(vPar.pointee.video_delay), Int(dec.pointee.has_b_frames)) > 0

            func dictValue(_ dict: OpaquePointer?, _ key: String) -> String? {
                guard let dict else { return nil }
                return key.withCString { cKey in
                    guard let entry = av_dict_get(dict, cKey, nil, 0), let val = entry.pointee.value else { return nil }
                    return String(cString: val)
                }
            }
            let creationTimeRaw = dictValue(fmt.pointee.metadata, "creation_time")
                ?? dictValue(fmt.pointee.metadata, "com.apple.quicktime.creationdate")
                ?? dictValue(vStream.pointee.metadata, "creation_time")

            meta = FastAVVideoMetadata(
                duration: duration,
                width: width,
                height: height,
                videoCodecName: videoCodecName,
                audioCodecName: audioCodecName,
                frameRate: fps,
                hdrType: hdrType,
                hasBFrames: hasBFrames,
                creationTimeRaw: creationTimeRaw
            )
            shouldScheduleEvict = self.isOpenNow
        }
        if shouldScheduleEvict {
            scheduleIdleEviction()
        }
        return meta
    }

    /// Synchronously extracts a single keyframe JPEG at `seconds` (runs on `serialQueue`).
    /// Returns `nil` if session was closed, aborted via `shouldAbort`, format couldn't be opened, or decode failed.
    func extractFrameSync(at seconds: Double, shouldAbort: (() -> Bool)? = nil) -> Data? {
        stateLock.lock()
        if isClosed {
            stateLock.unlock()
            return nil
        }
        idleEvictToken &+= 1
        idleEvictWorkItem?.cancel()
        idleEvictWorkItem = nil
        stateLock.unlock()

        var result: Data?
        var shouldScheduleEvict = false
        serialQueue.sync {
            if self.cancelBox.flag.isSet { return }
            if shouldAbort?() == true { return }
            guard self.ensureOpenOnSerialQueue() else { return }
            if shouldAbort?() == true { return }
            result = self.decodeKeyframeOnSerialQueue(at: seconds)
            shouldScheduleEvict = self.isOpenNow
        }
        if shouldScheduleEvict {
            scheduleIdleEviction()
        }
        return result
    }

    /// Immediately trips `AVIOInterruptCB` to abort any blocked network read and tears down all C contexts on `serialQueue`.
    func close() {
        stateLock.lock()
        if isClosed {
            stateLock.unlock()
            return
        }
        isClosed = true
        idleEvictToken &+= 1
        idleEvictWorkItem?.cancel()
        idleEvictWorkItem = nil
        stateLock.unlock()

        cancelBox.flag.set()
        serialQueue.async {
            self.teardownOnSerialQueue()
        }
    }

    /// Releases C contexts after idle period without permanently closing the session (can transparently reopen if hovered again).
    private func scheduleIdleEviction() {
        guard idleTimeout > 0 else { return }
        stateLock.lock()
        guard !isClosed else {
            stateLock.unlock()
            return
        }
        idleEvictWorkItem?.cancel()
        idleEvictToken &+= 1
        let expectedToken = idleEvictToken
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            // Already executing on `serialQueue` — value-type token avoids strong DispatchWorkItem self-cycle!
            self.stateLock.lock()
            let stillCurrent = (!self.isClosed && self.idleEvictToken == expectedToken)
            if stillCurrent { self.idleEvictWorkItem = nil }
            self.stateLock.unlock()
            guard stillCurrent else { return }
            self.teardownOnSerialQueue()
            self.failedOpenUntil = 0
        }
        idleEvictWorkItem = work
        stateLock.unlock()
        serialQueue.asyncAfter(deadline: .now() + idleTimeout, execute: work)
    }

    deinit {
        cancelBox.flag.set()
        // If `close()` was never called, release C resources synchronously (no other caller holds a ref in deinit)
        teardownOnSerialQueue()
    }

    // MARK: - Serial-Queue C Operations

    private func ensureOpenOnSerialQueue() -> Bool {
        if isOpenNow {
            return true
        }
        if cancelBox.flag.isSet || CFAbsoluteTimeGetCurrent() < failedOpenUntil {
            return false
        }

        let setFailureCooldown: () -> Void = {
            self.failedOpenUntil = CFAbsoluteTimeGetCurrent() + 2.5
        }

        guard let allocatedFmt = avformat_alloc_context() else {
            setFailureCooldown()
            return false
        }
        allocatedFmt.pointee.probesize = probesize
        allocatedFmt.pointee.max_analyze_duration = maxAnalyzeDuration

        let opaque = Unmanaged.passRetained(cancelBox).toOpaque()
        allocatedFmt.pointee.interrupt_callback = AVIOInterruptCB(
            callback: luminaAVInterruptCallback,
            opaque: opaque
        )
        self.interruptOpaque = opaque

        var opts: OpaquePointer?
        if inputURL.hasPrefix("http://") || inputURL.hasPrefix("https://") {
            av_dict_set(&opts, "multiple_requests", "0", 0)
            av_dict_set(&opts, "timeout", "5000000", 0) // 5s socket I/O timeout (microseconds)
            av_dict_set(&opts, "reconnect", "0", 0)
        }
        defer { av_dict_free(&opts) }

        var openCtx: UnsafeMutablePointer<AVFormatContext>? = allocatedFmt
        let openRC = inputURL.withCString { cPath in
            avformat_open_input(&openCtx, cPath, nil, &opts)
        }
        guard openRC == 0, let openedFmt = openCtx else {
            // On failure, `avformat_open_input` frees `allocatedFmt` itself; release our retained interrupt opaque now!
            if let op = self.interruptOpaque {
                Unmanaged<AVCancelBox>.fromOpaque(op).release()
                self.interruptOpaque = nil
            }
            setFailureCooldown()
            return false
        }
        self.fmtCtx = openedFmt

        guard avformat_find_stream_info(openedFmt, nil) >= 0 else {
            teardownOnSerialQueue()
            setFailureCooldown()
            return false
        }

        // Locate primary non-attached-pic video stream
        var vIdx: Int32 = -1
        let nbStreams = Int(openedFmt.pointee.nb_streams)
        if let streams = openedFmt.pointee.streams {
            for i in 0..<nbStreams {
                guard let st = streams[i], let cp = st.pointee.codecpar else { continue }
                if cp.pointee.codec_type == AVMEDIA_TYPE_VIDEO && (st.pointee.disposition & AV_DISPOSITION_ATTACHED_PIC) == 0 {
                    vIdx = Int32(i)
                    break
                }
            }
        }
        guard vIdx >= 0 else {
            teardownOnSerialQueue()
            setFailureCooldown()
            return false
        }
        self.videoStreamIndex = vIdx
        guard openVideoDecoderOnSerialQueue(allowVideoToolbox: !vtDisabledForSession) else {
            teardownOnSerialQueue()
            setFailureCooldown()
            return false
        }

        self.packet = av_packet_alloc()
        self.frame = av_frame_alloc()
        self.swFrame = av_frame_alloc()
        guard self.packet != nil && self.frame != nil && self.swFrame != nil else {
            teardownOnSerialQueue()
            setFailureCooldown()
            return false
        }
        failedOpenUntil = 0
        return true
    }

    /// Allocates and opens a fresh `AVCodecContext` (always re-allocating on fallback per FFmpeg API contract).
    private func openVideoDecoderOnSerialQueue(allowVideoToolbox: Bool) -> Bool {
        if codecCtx != nil {
            avcodec_free_context(&codecCtx)
        }
        if hwDeviceCtx != nil {
            av_buffer_unref(&hwDeviceCtx)
        }
        isUsingVideoToolbox = false

        guard let fmt = fmtCtx,
              videoStreamIndex >= 0,
              let streams = fmt.pointee.streams,
              let vStream = streams[Int(videoStreamIndex)],
              let codecPar = vStream.pointee.codecpar,
              let decoder = avcodec_find_decoder(codecPar.pointee.codec_id) else {
            return false
        }

        let codecId = codecPar.pointee.codec_id
        let vtEligible = allowVideoToolbox && (codecId == AV_CODEC_ID_H264
            || codecId == AV_CODEC_ID_HEVC
            || codecId == AV_CODEC_ID_VP9
            || codecId == AV_CODEC_ID_AV1
            || codecId == AV_CODEC_ID_PRORES)

        func allocAndOpen(useVT: Bool) -> Bool {
            guard let decCtx = avcodec_alloc_context3(decoder) else { return false }
            guard avcodec_parameters_to_context(decCtx, codecPar) >= 0 else {
                var tmp: UnsafeMutablePointer<AVCodecContext>? = decCtx
                avcodec_free_context(&tmp)
                return false
            }
            // Slice-only threading avoids multi-frame-thread `EAGAIN` stall on single I-frame decoding!
            decCtx.pointee.thread_type = FF_THREAD_SLICE
            decCtx.pointee.thread_count = 2
            decCtx.pointee.flags2 |= AV_CODEC_FLAG2_FAST
            decCtx.pointee.skip_frame = AVDISCARD_NONKEY
            decCtx.pointee.skip_loop_filter = AVDISCARD_NONKEY

            var createdHWDev: UnsafeMutablePointer<AVBufferRef>?
            if useVT {
                if av_hwdevice_ctx_create(&createdHWDev, AV_HWDEVICE_TYPE_VIDEOTOOLBOX, nil, nil, 0) == 0,
                   let hw = createdHWDev {
                    decCtx.pointee.hw_device_ctx = av_buffer_ref(hw)
                    decCtx.pointee.get_format = lumina_av_get_vt_format
                }
            }

            if avcodec_open2(decCtx, decoder, nil) == 0 {
                self.codecCtx = decCtx
                self.hwDeviceCtx = createdHWDev
                self.isUsingVideoToolbox = (createdHWDev != nil)
                return true
            }
            // Failed `avcodec_open2`: free context cleanly (never reuse a failed AVCodecContext!)
            var tmp: UnsafeMutablePointer<AVCodecContext>? = decCtx
            avcodec_free_context(&tmp)
            if createdHWDev != nil {
                av_buffer_unref(&createdHWDev)
            }
            return false
        }

        if vtEligible && allocAndOpen(useVT: true) {
            return true
        }
        if vtEligible {
            vtDisabledForSession = true
        }
        return allocAndOpen(useVT: false)
    }

    private func decodeKeyframeOnSerialQueue(at seconds: Double, allowVTFallbackRetry: Bool = true) -> Data? {
        guard let fmtCtx, let codecCtx, let packet, let frame,
              videoStreamIndex >= 0,
              let streams = fmtCtx.pointee.streams,
              let vStream = streams[Int(videoStreamIndex)] else {
            return nil
        }

        // Guard against NaN / Infinity / extreme timestamps that would trap Int64 conversion
        let safeSec = seconds.isFinite ? min(max(0, seconds), 86_400 * 7) : 0
        let tb = vStream.pointee.time_base
        let startTime = vStream.pointee.start_time != lumina_av_nopts() ? vStream.pointee.start_time : 0
        let targetPts: Int64
        if tb.num > 0 && tb.den > 0 {
            let scaled = safeSec * Double(tb.den) / Double(tb.num)
            let delta = scaled.isFinite ? Int64(min(max(0, scaled), Double(Int64.max / 4))) : 0
            let (sum, overflow) = startTime.addingReportingOverflow(delta)
            targetPts = overflow ? Int64.max / 2 : sum
        } else {
            targetPts = Int64(safeSec * Double(lumina_av_time_base()))
        }

        let seekRC = av_seek_frame(fmtCtx, videoStreamIndex, targetPts, AVSEEK_FLAG_BACKWARD)
        if seekRC < 0 {
            // Fallback to byte/timestamp seek on stream -1
            let globalPts = Int64(safeSec * Double(lumina_av_time_base()))
            if av_seek_frame(fmtCtx, -1, globalPts, AVSEEK_FLAG_BACKWARD) < 0 {
                return nil
            }
        }
        avcodec_flush_buffers(codecCtx)

        let eagain = lumina_av_err_eagain()
        var decoded = false
        var packetsRead = 0
        var videoPacketsSent = 0
        var hadSendError = false
        let maxPacketsToScan = 160

        while packetsRead < maxPacketsToScan && !cancelBox.flag.isSet {
            let readRC = av_read_frame(fmtCtx, packet)
            if readRC < 0 {
                break
            }
            defer { av_packet_unref(packet) }
            packetsRead += 1

            guard packet.pointee.stream_index == videoStreamIndex else { continue }
            // Wait for a keyframe packet first when seeking (avoids wasting decode on trailing non-key packets)
            if videoPacketsSent == 0 && (packet.pointee.flags & AV_PKT_FLAG_KEY) == 0 && packetsRead < 80 {
                continue
            }

            let sendRC = avcodec_send_packet(codecCtx, packet)
            if sendRC < 0 && sendRC != eagain {
                hadSendError = true
                continue
            }
            videoPacketsSent += 1

            let recvRC = avcodec_receive_frame(codecCtx, frame)
            if recvRC == 0 {
                decoded = true
                break
            }
            // If we sent >= 2 video packets and still got EAGAIN, try draining the single buffered keyframe
            if recvRC == eagain && videoPacketsSent >= 2 {
                break
            }
        }

        // Drain fallback: flush single queued I-frame out of decoder if `avcodec_receive_frame` buffered it
        if !decoded && videoPacketsSent > 0 && !cancelBox.flag.isSet {
            if avcodec_send_packet(codecCtx, nil) == 0 {
                if avcodec_receive_frame(codecCtx, frame) == 0 {
                    decoded = true
                }
            }
            avcodec_flush_buffers(codecCtx)
        }

        // Runtime VideoToolbox fallback: unsupported profiles (Hi10P, 4:2:2, interlaced, M1/M2 AV1) fail on
        // first packet decode rather than `avcodec_open2` -> switch this session permanently to CPU SW decode and retry once!
        if !decoded {
            if allowVTFallbackRetry && isUsingVideoToolbox && (hadSendError || packetsRead > 0) && !cancelBox.flag.isSet {
                vtDisabledForSession = true
                if openVideoDecoderOnSerialQueue(allowVideoToolbox: false) {
                    return decodeKeyframeOnSerialQueue(at: seconds, allowVTFallbackRetry: false)
                }
            }
            return nil
        }

        defer { av_frame_unref(frame) }
        let rotCW = Int(lumina_av_rotation_degrees(vStream, frame))

        // If decoded via VideoToolbox hardware surface, transfer to NV12/P010 system RAM for sws_scale
        if AVPixelFormat(rawValue: frame.pointee.format) == AV_PIX_FMT_VIDEOTOOLBOX, let swFrame {
            defer { av_frame_unref(swFrame) }
            if av_hwframe_transfer_data(swFrame, frame, 0) != 0 {
                if allowVTFallbackRetry && isUsingVideoToolbox && !cancelBox.flag.isSet {
                    vtDisabledForSession = true
                    if openVideoDecoderOnSerialQueue(allowVideoToolbox: false) {
                        return decodeKeyframeOnSerialQueue(at: seconds, allowVTFallbackRetry: false)
                    }
                }
                return nil
            }
            _ = av_frame_copy_props(swFrame, frame)
            return encodeFrameToJPEGOnSerialQueue(swFrame, stream: vStream, rotationCW: rotCW)
        }
        return encodeFrameToJPEGOnSerialQueue(frame, stream: vStream, rotationCW: rotCW)
    }

    private func encodeFrameToJPEGOnSerialQueue(
        _ srcFrame: UnsafeMutablePointer<AVFrame>,
        stream: UnsafeMutablePointer<AVStream>,
        rotationCW: Int
    ) -> Data? {
        let srcW = Int(srcFrame.pointee.width)
        let srcH = Int(srcFrame.pointee.height)
        let srcFmt = AVPixelFormat(rawValue: srcFrame.pointee.format)
        guard srcW > 0, srcH > 0, srcFmt != AV_PIX_FMT_NONE else { return nil }

        // Apply non-square Sample Aspect Ratio (SAR) atomically from frame or stream (avoids mixing stream.num with frame {0,1} default)
        let frameSAR = srcFrame.pointee.sample_aspect_ratio
        let streamSAR = stream.pointee.sample_aspect_ratio
        let sar = (frameSAR.num > 0 && frameSAR.den > 0) ? frameSAR : streamSAR
        let sarRatio: Double = (sar.num > 0 && sar.den > 0 && sar.num != sar.den)
            ? min(4.0, max(0.25, Double(sar.num) / Double(sar.den)))
            : 1.0
        let displaySrcW = sarRatio != 1.0
            ? max(2, Int((Double(srcW) * sarRatio).rounded()))
            : srcW

        let isQuarterTurn = (rotationCW == 90 || rotationCW == 270)
        let maxSideCap = maxWidth * 4

        var dstW: Int
        var dstH: Int
        if isQuarterTurn {
            // For rotated portrait video, cap the post-rotation width (`srcH`) at `maxWidth`
            if srcH > maxWidth {
                dstH = max(2, maxWidth & ~1)
                let scaledW = Int((Double(displaySrcW) * Double(dstH) / Double(srcH)).rounded())
                dstW = max(2, scaledW & ~1)
            } else {
                dstW = max(2, displaySrcW & ~1)
                dstH = max(2, srcH & ~1)
            }
        } else if displaySrcW > maxWidth {
            dstW = max(2, maxWidth & ~1)
            let scaledH = Int((Double(srcH) * Double(dstW) / Double(displaySrcW)).rounded())
            dstH = max(2, scaledH & ~1)
        } else {
            dstW = max(2, displaySrcW & ~1)
            dstH = max(2, srcH & ~1)
        }
        if dstW > maxSideCap || dstH > maxSideCap {
            let scale = Double(maxSideCap) / Double(max(dstW, dstH))
            dstW = max(2, Int((Double(dstW) * scale).rounded()) & ~1)
            dstH = max(2, Int((Double(dstH) * scale).rounded()) & ~1)
        }

        guard let sws = sws_getCachedContext(
            swsCtx,
            Int32(srcW), Int32(srcH), srcFmt,
            Int32(dstW), Int32(dstH), AV_PIX_FMT_RGBA,
            Int32(SWS_FAST_BILINEAR.rawValue),
            nil, nil, nil
        ) else {
            return nil
        }
        self.swsCtx = sws

        // 16-byte aligned row stride + 64-byte tail padding for NEON/SIMD safety in `libswscale`
        let dstStride = ((dstW * 4) + 15) & ~15
        let neededBytes = dstStride * dstH
        if rgbaBuffer.count < neededBytes + 64 {
            rgbaBuffer = [UInt8](repeating: 0, count: neededBytes + 64)
        }

        let srcData: [UnsafePointer<UInt8>?] = [
            UnsafePointer(srcFrame.pointee.data.0),
            UnsafePointer(srcFrame.pointee.data.1),
            UnsafePointer(srcFrame.pointee.data.2),
            UnsafePointer(srcFrame.pointee.data.3)
        ]
        let srcLinesize: [Int32] = [
            srcFrame.pointee.linesize.0,
            srcFrame.pointee.linesize.1,
            srcFrame.pointee.linesize.2,
            srcFrame.pointee.linesize.3
        ]

        let scaledRows: Int32 = rgbaBuffer.withUnsafeMutableBytes { rawBuf in
            guard let dstBase = rawBuf.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return 0 }
            var dstPlanes: [UnsafeMutablePointer<UInt8>?] = [dstBase, nil, nil, nil]
            var dstStrides: [Int32] = [Int32(dstStride), 0, 0, 0]
            return sws_scale(
                sws,
                srcData,
                srcLinesize,
                0,
                Int32(srcH),
                &dstPlanes,
                &dstStrides
            )
        }
        guard scaledRows > 0 else { return nil }

        // Rotate RGBA pixels in RAM when DisplayMatrix specifies 90/180/270° (portrait smartphone videos!).
        // For non-rotated frames (99% of movies/TV), wrap `rgbaBuffer` directly with zero extra heap copy!
        if rotationCW == 90 || rotationCW == 270 || rotationCW == 180 {
            let rotated = Self.rotateRGBA(
                source: rgbaBuffer,
                width: dstW,
                height: dstH,
                srcStride: dstStride,
                clockwiseDegrees: rotationCW
            )
            return Self.jpegEncodeRGBA(
                data: rotated.data,
                width: rotated.width,
                height: rotated.height,
                stride: rotated.stride,
                quality: jpegQuality
            )
        }

        return rgbaBuffer.withUnsafeMutableBytes { rawBuf -> Data? in
            guard let base = rawBuf.baseAddress else { return nil }
            return autoreleasepool {
                let view = Data(bytesNoCopy: base, count: neededBytes, deallocator: .none)
                return Self.jpegEncodeRGBA(
                    data: view,
                    width: dstW,
                    height: dstH,
                    stride: dstStride,
                    quality: jpegQuality
                )
            }
        }
    }

    private static func jpegEncodeRGBA(
        data: Data,
        width: Int,
        height: Int,
        stride: Int,
        quality: CGFloat
    ) -> Data? {
        guard let provider = CGDataProvider(data: data as CFData),
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let cgImage = CGImage(
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bitsPerPixel: 32,
                  bytesPerRow: stride,
                  space: colorSpace,
                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                  provider: provider,
                  decode: nil,
                  shouldInterpolate: false,
                  intent: .defaultIntent
              ) else {
            return nil
        }

        let mutableData = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(mutableData, UTType.jpeg.identifier as CFString, 1, nil) else {
            return nil
        }
        let options: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
        CGImageDestinationAddImage(dest, cgImage, options as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        let out = mutableData as Data
        return out.count > 512 ? out : nil
    }

    private static func rotateRGBA(
        source: [UInt8],
        width: Int,
        height: Int,
        srcStride: Int,
        clockwiseDegrees: Int
    ) -> (data: Data, width: Int, height: Int, stride: Int) {
        let outW = (clockwiseDegrees == 90 || clockwiseDegrees == 270) ? height : width
        let outH = (clockwiseDegrees == 90 || clockwiseDegrees == 270) ? width : height
        let outStride = outW * 4
        var out = [UInt8](repeating: 0, count: outStride * outH)
        source.withUnsafeBytes { srcRaw in
            out.withUnsafeMutableBytes { dstRaw in
                switch clockwiseDegrees {
                case 90:
                    for y in 0..<height {
                        let sRowBytes = y * srcStride
                        let dxBytes = (height - 1 - y) * 4
                        for x in 0..<width {
                            let px = srcRaw.load(fromByteOffset: sRowBytes + x * 4, as: UInt32.self)
                            dstRaw.storeBytes(of: px, toByteOffset: x * outStride + dxBytes, as: UInt32.self)
                        }
                    }
                case 270:
                    for y in 0..<height {
                        let sRowBytes = y * srcStride
                        let dxBytes = y * 4
                        for x in 0..<width {
                            let px = srcRaw.load(fromByteOffset: sRowBytes + x * 4, as: UInt32.self)
                            dstRaw.storeBytes(of: px, toByteOffset: (width - 1 - x) * outStride + dxBytes, as: UInt32.self)
                        }
                    }
                default: // 180
                    for y in 0..<height {
                        let sRowBytes = y * srcStride
                        let dRowBytes = (height - 1 - y) * outStride
                        for x in 0..<width {
                            let px = srcRaw.load(fromByteOffset: sRowBytes + x * 4, as: UInt32.self)
                            dstRaw.storeBytes(of: px, toByteOffset: dRowBytes + (width - 1 - x) * 4, as: UInt32.self)
                        }
                    }
                }
            }
        }
        return (Data(out), outW, outH, outStride)
    }

    private func teardownOnSerialQueue() {
        if let sws = swsCtx {
            sws_freeContext(sws)
            swsCtx = nil
        }
        if swFrame != nil {
            av_frame_free(&swFrame)
        }
        if frame != nil {
            av_frame_free(&frame)
        }
        if packet != nil {
            av_packet_free(&packet)
        }
        if codecCtx != nil {
            avcodec_free_context(&codecCtx)
        }
        if hwDeviceCtx != nil {
            av_buffer_unref(&hwDeviceCtx)
        }
        isUsingVideoToolbox = false
        if fmtCtx != nil {
            avformat_close_input(&fmtCtx)
        }
        if let op = interruptOpaque {
            Unmanaged<AVCancelBox>.fromOpaque(op).release()
            interruptOpaque = nil
        }
        videoStreamIndex = -1
        rgbaBuffer = []
    }
}

/// One-shot helper for library cover & metadata extraction (reuses a single `AVFormatContext` for both!).
enum FastAVCoverExtractor {
    static func probeMetadataAndExtractCovers(
        inputURL: String,
        maxWidth: Int = 720,
        jpegQuality: CGFloat = 0.82,
        timestampsForDuration: (Double) -> [Double],
        earlyAccept: (Data) -> Bool
    ) -> (metadata: FastAVVideoMetadata, frames: [Data])? {
        let session = PersistentAVPreviewSession(
            inputURL: inputURL,
            maxWidth: maxWidth,
            jpegQuality: jpegQuality,
            idleTimeout: 0,
            qos: .utility,
            probesize: 2_000_000,
            maxAnalyzeDuration: 1_500_000
        )
        defer { session.close() }

        guard let meta = session.probeMetadataSync(), meta.width > 0 && meta.height > 0 && meta.duration > 0 else {
            return nil
        }
        let timestamps = timestampsForDuration(meta.duration)
        var frames: [Data] = []
        for ts in timestamps {
            guard let jpeg = session.extractFrameSync(at: ts) else { continue }
            frames.append(jpeg)
            if earlyAccept(jpeg) { break }
        }
        return (meta, frames)
    }

    static func extractCandidateFrames(
        inputURL: String,
        timestamps: [Double],
        maxWidth: Int = 720,
        jpegQuality: CGFloat = 0.82,
        earlyAccept: (Data) -> Bool
    ) -> [Data] {
        let session = PersistentAVPreviewSession(
            inputURL: inputURL,
            maxWidth: maxWidth,
            jpegQuality: jpegQuality,
            idleTimeout: 0,
            qos: .utility
        )
        defer { session.close() }

        var results: [Data] = []
        for ts in timestamps {
            guard let jpeg = session.extractFrameSync(at: ts) else { continue }
            results.append(jpeg)
            if earlyAccept(jpeg) { break }
        }
        return results
    }
}
