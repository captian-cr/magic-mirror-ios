import Foundation
import AVFoundation
import CoreVideo
import CoreImage
import Metal
import MetalKit
import VideoToolbox
import LiveBeautySDK

/// iOS 原生美颜管线（对齐 Android v1.7.9 路线 A）：
/// AVFoundation 前置 → FLTLiveBeautyMetalEngine（与 Android 同一套 C++17 内核/模型/LUT）
/// → MTKView 原生预览 + VideoToolbox H.264(AVCC) → MMH264Hub → WKWebView 引擎外部视频轨。
/// 本地预览与上行共用同一份美颜后帧；预览层常驻在 WebView 下层，不做 Surface 硬切换。
final class NativeBeautyPipeline: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, MTKViewDelegate {
    private let hub: MMH264Hub
    private let previewView: MTKView
    private let targetW: Int
    private let targetH: Int
    private let fps: Int = 30
    private let captureQueue = DispatchQueue(label: "mm.camera", qos: .userInitiated)
    private let encodeQueue = DispatchQueue(label: "mm.encode", qos: .userInitiated)
    private let stateLock = NSLock()

    private var session: AVCaptureSession?
    private var compression: VTCompressionSession?
    private var beauty: FLTLiveBeautyMetalEngine?
    private var ciContext: CIContext?
    private var pixelBufferPool: CVPixelBufferPool?
    private var lastOutBuffer: CVPixelBuffer?
    private var lastCsd: Data?
    private var csdKey: String = ""
    private var config: [String: Any] = [:]

    private var _processorReady = false
    private var _cameraOpened = false
    private var _frames = 0
    private var _procMs: Double = 0
    private var _err = ""
    private var _running = false

    static let lutNames = ["none", "natural_studio", "clear_white", "korean_glow", "peach_milk"]

    init(hub: MMH264Hub, previewView: MTKView, width: Int, height: Int) {
        self.hub = hub
        self.previewView = previewView
        self.targetW = width
        self.targetH = height
        super.init()
        previewView.device = MTLCreateSystemDefaultDevice()
        previewView.delegate = self
        previewView.framebufferOnly = false
        previewView.isPaused = false
        previewView.preferredFramesPerSecond = fps
        if let device = previewView.device {
            ciContext = CIContext(mtlDevice: device)
        }
    }

    func statusJSON() -> String {
        stateLock.lock(); defer { stateLock.unlock() }
        let obj: [String: Any] = [
            "encoder": compression == nil ? "none" : "ok",
            "processorReady": _processorReady,
            "cameraOpened": _cameraOpened,
            "fps": fps,
            "procMs": _procMs,
            "frames": _frames,
            "err": _err,
            "stretch": "1.0000",
            "w": targetW,
            "h": targetH,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: obj),
              let s = String(data: data, encoding: .utf8) else {
            return "{\"encoder\":\"none\",\"processorReady\":false,\"err\":\"json\"}"
        }
        return s
    }

    /// 20 项 0~100 + LUT 下标；参数映射与 Android v1.7.9 MainActivity.buildNativeBeautyConfig 逐项一致
    func updateBeauty(vals: [Int], lutIndex: Int) {
        let f = { (i: Int) -> Double in i < vals.count ? Double(max(0, min(100, vals[i]))) / 100.0 : 0 }
        let lut = lutIndex >= 0 && lutIndex < NativeBeautyPipeline.lutNames.count ? NativeBeautyPipeline.lutNames[lutIndex] : "none"
        // FLTLiveBeautyMetalEngine 仅识别 asset://luts/<name>.png（Pod 内 LiveBeautyModels.bundle）
        // 或 https:// 远端 LUT；直接传本地文件路径会被忽略。
        let lutUrl = lut == "none" ? "" : "asset://luts/\(lut).png"
        let c: [String: Any] = [
            "enabled": true, "skinOnly": true, "performanceTier": "ultra",
            "smoothing": min(0.85, f(0) * 0.72 + f(1) * 0.18),
            "skinTexture": 0.45 + f(1) * 0.50,
            "oilControl": f(1) * 0.25,
            "whiten": f(2) * 0.80,
            "brightness": f(3) * 0.35,
            "rosy": f(4),
            "teethWhiten": 0,
            "brightEyes": f(5), "catchlight": f(5) * 0.35,
            "sharpness": f(6),
            "lipstick": 0, "blush": f(7), "blushStyle": "apple", "blushColor": "rose",
            "eyeshadow": 0, "eyebrow": f(8), "eyeliner": 0, "aegyoSal": 0,
            "contour": f(9), "highlight": f(10),
            "contactLens": f(11), "contactLensStyle": "hazel",
            "faceSlim": f(12), "eyeEnlarge": f(13), "noseSlim": f(14), "vFace": f(15),
            "faceSmall": 0, "cheekboneSlim": f(16), "chinShape": 0,
            "foreheadShape": f(17), "eyeDistance": f(18), "mouthSize": f(19), "mouthSmile": 0,
            "darkCircles": f(0) * 0.20,
            "filter": "none", "lutUrl": lutUrl, "lutIntensity": lut == "none" ? 0 : 0.38,
        ]
        stateLock.lock(); config = c; stateLock.unlock()
        beauty?.setConfiguration(c)
    }

    func start() {
        guard !_running else { return }
        _running = true
        AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
            guard let self = self else { return }
            DispatchQueue.main.async {
                if granted { self.open() }
                else { self.setErr("摄像头权限未授权") }
            }
        }
    }

    private func setErr(_ s: String) {
        stateLock.lock(); _err = s; stateLock.unlock()
    }

    private func open() {
        // 1. Metal 美颜引擎
        let engine = FLTLiveBeautyMetalEngine()
        stateLock.lock(); let cfg = config; stateLock.unlock()
        engine.setConfiguration(cfg)
        beauty = engine
        stateLock.lock(); _processorReady = true; stateLock.unlock()

        // 2. VideoToolbox H.264（AVCC 输出，与 engine-tail.js 的 VideoDecoder 对齐）
        guard setupEncoder() else { return }

        // 3. AVFoundation 前置摄像头
        let cap = AVCaptureSession()
        cap.sessionPreset = .high
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front),
              let input = try? AVCaptureDeviceInput(device: device),
              cap.canAddInput(input) else { setErr("找不到前置摄像头"); return }
        cap.addInput(input)
        let out = AVCaptureVideoDataOutput()
        out.alwaysDiscardsLateVideoFrames = true
        out.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        out.setSampleBufferDelegate(self, queue: captureQueue)
        guard cap.canAddOutput(out) else { setErr("无法添加采集输出"); return }
        cap.addOutput(out)
        if let conn = out.connection(with: .video) {
            conn.videoOrientation = .portrait
            conn.isVideoMirrored = false // 与 Android v1.7.2 后一致：不镜像
        }
        // 选接近 9:16 的原生传感器尺寸，避免硬拉
        let desired = Double(targetW) / Double(targetH)
        let aspectOf: (AVCaptureDevice.Format) -> Double = { f in
            let d = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
            return Double(min(d.width, d.height)) / Double(max(d.width, d.height))
        }
        let bestFormat = device.formats
            .filter { let d = CMVideoFormatDescriptionGetDimensions($0.formatDescription); return d.width <= 1920 && d.height <= 1920 }
            .min { a, b in
                let ea = abs(aspectOf(a) - desired), eb = abs(aspectOf(b) - desired)
                if abs(ea - eb) > 0.001 { return ea < eb }
                let da = CMVideoFormatDescriptionGetDimensions(a.formatDescription)
                let db = CMVideoFormatDescriptionGetDimensions(b.formatDescription)
                return Int64(da.width) * Int64(da.height) > Int64(db.width) * Int64(db.height)
            }
        do {
            try device.lockForConfiguration()
            if let f = bestFormat { device.activeFormat = f }
            device.unlockForConfiguration()
        } catch { setErr("相机配置失败：\(error.localizedDescription)") }
        session = cap
        captureQueue.async { cap.startRunning() }
        stateLock.lock(); _cameraOpened = true; stateLock.unlock()
    }

    private func setupEncoder() -> Bool {
        var s: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: nil,
            width: Int32(targetW), height: Int32(targetH),
            codecType: kCMVideoCodecType_H264,
            encoderSpecification: nil, imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil, refcon: nil,
            compressionSessionOut: &s
        )
        guard status == noErr, let enc = s else { setErr("H.264 编码器创建失败 \(status)"); return false }
        VTSessionSetProperty(enc, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(enc, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_Baseline_AutoLevel)
        VTSessionSetProperty(enc, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: fps as NSNumber)
        VTSessionSetProperty(enc, key: kVTCompressionPropertyKey_AverageBitRate, value: 3_200_000 as NSNumber)
        VTSessionSetProperty(enc, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: fps as NSNumber)
        VTSessionSetProperty(enc, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        // targetW × targetH 的 BGRA 复用池，减少每帧分配
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: targetW,
            kCVPixelBufferHeightKey as String: targetH,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:],
        ]
        CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &pixelBufferPool)
        compression = enc
        return true
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard _running, let beauty = beauty, let compression = compression else { return }
        guard let src = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let t0 = CACurrentMediaTime()
        let ptsUs = UInt64(CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sampleBuffer)) * 1_000_000)
        let tsMs = Int64(ptsUs / 1000)
        beauty.submitVisionPixelBuffer(src, frameTimestampMs: tsMs)
        guard let out = beauty.copyProcessedPixelBuffer(src, frameTimestampMs: tsMs, nowMs: tsMs) else { return }
        defer { CVPixelBufferRelease(out) }

        let ms = (CACurrentMediaTime() - t0) * 1000.0
        stateLock.lock()
        _procMs = _procMs * 0.85 + ms * 0.15
        _frames += 1
        stateLock.unlock()

        // 原生预览层常驻：缓存最近一帧供 MTKView 绘制
        CVPixelBufferRetain(out)
        stateLock.lock()
        if let prev = lastOutBuffer { CVPixelBufferRelease(prev) }
        lastOutBuffer = out
        stateLock.unlock()

        let pts = CMTime(value: Int64(ptsUs), timescale: 1_000_000)
        let dur = CMTime(value: 1, timescale: Int32(fps))
        VTCompressionSessionEncodeFrame(compression, imageBuffer: out, presentationTimeStamp: pts,
                                        duration: dur, frameProperties: nil, infoFlagsOut: nil) {
            [weak self] status, _, sb in
            guard status == noErr, let self = self, let sb = sb else { return }
            self.emit(sampleBuffer: sb)
        }
    }

    /// 从 AVCC CMSampleBuffer 提取 SPS/PPS 与 NALU，按 17 字节头推给引擎
    private func emit(sampleBuffer: CMSampleBuffer) {
        guard let desc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let dataBuf = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }
        // SPS/PPS（格式变化时推 type 0）
        var sps: UnsafePointer<UInt8>? = nil, spsLen: Int = 0
        var pps: UnsafePointer<UInt8>? = nil, ppsLen: Int = 0
        var count: Int = 0
        let psStatus = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(desc, parameterSetIndex: 0,
            parameterSetPointerOut: &sps, parameterSetSizeOut: &spsLen, parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
        if psStatus == noErr && count >= 2 {
            CMVideoFormatDescriptionGetH264ParameterSetAtIndex(desc, parameterSetIndex: 1,
                parameterSetPointerOut: &pps, parameterSetSizeOut: &ppsLen, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
        }
        var csd = Data()
        if psStatus == noErr, let s = sps, let p = pps {
            var lenBE = UInt32(spsLen).bigEndian
            csd.append(contentsOf: withUnsafeBytes(of: &lenBE) { Array($0) })
            csd.append(s, count: spsLen)
            lenBE = UInt32(ppsLen).bigEndian
            csd.append(contentsOf: withUnsafeBytes(of: &lenBE) { Array($0) })
            csd.append(p, count: ppsLen)
            let key = csd.map { String(format: "%02x", $0) }.joined()
            if key != csdKey {
                csdKey = key
                lastCsd = csd
                let ptsUs = UInt64(CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sampleBuffer)) * 1_000_000)
                hub.publish(MMEncodedPacket(type: MMMsgType.csd.rawValue, width: UInt16(targetW), height: UInt16(targetH), ptsUs: ptsUs, payload: csd))
            }
        }
        var length = 0, offset = 0
        var ptr: UnsafeMutablePointer<CChar>? = nil
        guard CMBlockBufferGetDataPointer(dataBuf, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length, dataPointerOut: &ptr) == noErr,
              let base = ptr, length >= 4 else { return }
        // 逐 NALU 扫描判断是否含 IDR(type 5)
        var isKey = false
        while offset + 4 <= length {
            var naluLen: UInt32 = 0
            withUnsafeMutableBytes(of: &naluLen) { dst in
                dst.copyMemory(from: UnsafeRawBufferPointer(start: base.advanced(by: offset), count: 4))
            }
            let n = Int(naluLen.bigEndian)
            if n <= 0 || offset + 4 + n > length { break }
            let naluType = UInt8(base[offset + 4]) & 0x1F
            if naluType == 5 { isKey = true }
            offset += 4 + n
        }
        let payload = Data(bytes: base, count: length)
        let ptsUs = UInt64(CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sampleBuffer)) * 1_000_000)
        hub.publish(MMEncodedPacket(type: isKey ? MMMsgType.key.rawValue : MMMsgType.delta.rawValue,
                                    width: UInt16(targetW), height: UInt16(targetH), ptsUs: ptsUs, payload: payload))
    }

    // MARK: - MTKViewDelegate：常驻显示美颜后帧（与上行同一帧）
    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        guard let drawable = view.currentDrawable,
              let device = view.device,
              let ctx = ciContext else { return }
        stateLock.lock(); let buf = lastOutBuffer; stateLock.unlock()
        guard let b = buf else { return }
        let ci = CIImage(cvPixelBuffer: b)
        // cover 裁剪到 drawable 宽高比，不镜像（与 Android v1.7.2 后一致）
        let targetAspect = view.drawableSize.width / max(1, view.drawableSize.height)
        var bounds = ci.extent
        let srcAspect = bounds.width / max(1, bounds.height)
        if srcAspect > targetAspect {
            let w = bounds.height * targetAspect
            bounds = bounds.insetBy(dx: (bounds.width - w) / 2, dy: 0)
        } else {
            let h = bounds.width / targetAspect
            bounds = bounds.insetBy(dx: 0, dy: (bounds.height - h) / 2)
        }
        guard let cmd = device.makeCommandBuffer() else { return }
        ctx.render(ci, to: drawable.texture, commandBuffer: cmd, bounds: bounds, colorSpace: CGColorSpaceCreateDeviceRGB())
        cmd.present(drawable)
        cmd.commit()
    }

    func stop() {
        _running = false
        if let s = session { s.stopRunning(); session = nil }
        if let enc = compression {
            VTCompressionSessionCompleteFrames(enc, untilPresentationTimeStamp: .positiveInfinity)
            VTCompressionSessionInvalidate(enc)
            compression = nil
        }
        beauty = nil
        stateLock.lock()
        if let prev = lastOutBuffer { CVPixelBufferRelease(prev) }
        lastOutBuffer = nil
        _cameraOpened = false
        _processorReady = false
        stateLock.unlock()
        hub.closeAll()
    }
}
