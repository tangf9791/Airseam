import AppKit
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import Network
import ObjectiveC
import ScreenCaptureKit
import VideoToolbox

// MARK: - Dynamic CGVirtualDisplay Wrapper (Zero Private Linker Symbols)

final class VirtualDisplayController {
    private var displayObject: AnyObject?
    private(set) var displayID: CGDirectDisplayID?

    func create(width: Int, height: Int, refreshRate: Double, hiDPI: Bool = false) -> CGDirectDisplayID? {
        destroy()
        guard let descCls = NSClassFromString("CGVirtualDisplayDescriptor") as? NSObject.Type,
              let modeCls = NSClassFromString("CGVirtualDisplayMode") as? NSObject.Type,
              let settingsCls = NSClassFromString("CGVirtualDisplaySettings") as? NSObject.Type,
              let dispCls = NSClassFromString("CGVirtualDisplay") as? NSObject.Type else {
            return nil
        }

        let desc = descCls.init()
        desc.setValue("Airseam Turbo", forKey: "name")
        desc.setValue(UInt32(max(width, 640)), forKey: "maxPixelsWide")
        desc.setValue(UInt32(max(height, 480)), forKey: "maxPixelsHigh")
        desc.setValue(UInt32(0x1337), forKey: "vendorID")
        desc.setValue(UInt32(0x4001), forKey: "productID")
        desc.setValue(UInt32(0x0001), forKey: "serialNum")
        desc.setValue(DispatchQueue.main, forKey: "queue")

        let sizeSel = NSSelectorFromString("setSizeInMillimeters:")
        if let method = class_getInstanceMethod(descCls, sizeSel) {
            typealias Fn = @convention(c) (AnyObject, Selector, CGSize) -> Void
            let fn = unsafeBitCast(method_getImplementation(method), to: Fn.self)
            fn(desc, sizeSel, CGSize(width: 600, height: 338))
        }

        let modeAlloc = modeCls.perform(NSSelectorFromString("alloc"))?.takeUnretainedValue() as AnyObject?
        guard let modeObj = modeAlloc else { return nil }
        let modeInitSel = NSSelectorFromString("initWithWidth:height:refreshRate:")
        guard let modeMethod = class_getInstanceMethod(modeCls, modeInitSel) else { return nil }
        typealias ModeInitFn = @convention(c) (AnyObject, Selector, UInt32, UInt32, Double) -> AnyObject?
        let modeInit = unsafeBitCast(method_getImplementation(modeMethod), to: ModeInitFn.self)
        guard let mode = modeInit(modeObj, modeInitSel, UInt32(width), UInt32(height), refreshRate) else {
            return nil
        }

        let settings = settingsCls.init()
        settings.setValue(hiDPI ? 1 : 0, forKey: "hiDPI")
        settings.setValue([mode], forKey: "modes")

        let dispAlloc = dispCls.perform(NSSelectorFromString("alloc"))?.takeUnretainedValue() as AnyObject?
        guard let dispRaw = dispAlloc else { return nil }
        let dispInitSel = NSSelectorFromString("initWithDescriptor:")
        guard let dispInitMethod = class_getInstanceMethod(dispCls, dispInitSel) else { return nil }
        typealias DispInitFn = @convention(c) (AnyObject, Selector, AnyObject) -> AnyObject?
        let dispInit = unsafeBitCast(method_getImplementation(dispInitMethod), to: DispInitFn.self)
        guard let disp = dispInit(dispRaw, dispInitSel, desc) else {
            return nil
        }

        let applySel = NSSelectorFromString("applySettings:")
        guard let applyMethod = class_getInstanceMethod(dispCls, applySel) else { return nil }
        typealias ApplyFn = @convention(c) (AnyObject, Selector, AnyObject) -> Bool
        let applyFn = unsafeBitCast(method_getImplementation(applyMethod), to: ApplyFn.self)
        guard applyFn(disp, applySel, settings) else {
            return nil
        }

        let idSel = NSSelectorFromString("displayID")
        guard let idMethod = class_getInstanceMethod(dispCls, idSel) else { return nil }
        typealias IdFn = @convention(c) (AnyObject, Selector) -> CGDirectDisplayID
        let idFn = unsafeBitCast(method_getImplementation(idMethod), to: IdFn.self)
        let id = idFn(disp, idSel)
        guard id != 0 else { return nil }

        displayObject = disp
        displayID = id
        return id
    }

    func destroy() {
        displayObject = nil
        displayID = nil
    }
}

// MARK: - Length-Prefixed Annex-B Access-Unit Builder (TCP_NODELAY)

enum AnnexBAccessUnitBuilder {
    private static let startCode: [UInt8] = [0x00, 0x00, 0x00, 0x01]

    static func buildFramedAU(sampleBuffer: CMSampleBuffer, isHEVC: Bool) -> Data? {
        var au = Data()
        au.reserveCapacity(65536)

        var isKeyframe = false
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]],
           let first = attachments.first {
            let notSync = (first[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false
            isKeyframe = !notSync
        } else {
            isKeyframe = true
        }

        if isKeyframe, let fmt = CMSampleBufferGetFormatDescription(sampleBuffer) {
            appendParameterSets(from: fmt, isHEVC: isHEVC, into: &au)
        }

        guard let block = CMSampleBufferGetDataBuffer(sampleBuffer) else { return nil }
        var totalLen = 0
        var dataPtr: UnsafeMutablePointer<Int8>?
        let status = CMBlockBufferGetDataPointer(
            block,
            atOffset: 0,
            lengthAtOffsetOut: nil,
            totalLengthOut: &totalLen,
            dataPointerOut: &dataPtr
        )
        guard status == kCMBlockBufferNoErr, let rawPtr = dataPtr, totalLen > 4 else { return nil }

        let bytes = UnsafeRawBufferPointer(start: rawPtr, count: totalLen)
        var offset = 0
        var appended = false
        while offset + 4 <= totalLen {
            let b0 = UInt32(bytes[offset])
            let b1 = UInt32(bytes[offset + 1])
            let b2 = UInt32(bytes[offset + 2])
            let b3 = UInt32(bytes[offset + 3])
            let naluLen = Int((b0 << 24) | (b1 << 16) | (b2 << 8) | b3)
            offset += 4
            guard naluLen > 0, offset + naluLen <= totalLen else { break }
            au.append(contentsOf: startCode)
            au.append(Data(bytes: rawPtr.advanced(by: offset), count: naluLen))
            offset += naluLen
            appended = true
        }

        guard appended, !au.isEmpty else { return nil }

        var framed = Data(capacity: 4 + au.count)
        let len = UInt32(au.count)
        framed.append(UInt8((len >> 24) & 0xFF))
        framed.append(UInt8((len >> 16) & 0xFF))
        framed.append(UInt8((len >> 8) & 0xFF))
        framed.append(UInt8(len & 0xFF))
        framed.append(au)
        return framed
    }

    private static func appendParameterSets(from fmt: CMFormatDescription, isHEVC: Bool, into out: inout Data) {
        var count = 0
        if isHEVC {
            guard CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                fmt, parameterSetIndex: 0, parameterSetPointerOut: nil,
                parameterSetSizeOut: nil, parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil
            ) == noErr else { return }
            for i in 0..<count {
                var ptr: UnsafePointer<UInt8>?
                var size = 0
                if CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                    fmt, parameterSetIndex: i, parameterSetPointerOut: &ptr,
                    parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil
                ) == noErr, let p = ptr, size > 0 {
                    out.append(contentsOf: startCode)
                    out.append(p, count: size)
                }
            }
        } else {
            guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                fmt, parameterSetIndex: 0, parameterSetPointerOut: nil,
                parameterSetSizeOut: nil, parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil
            ) == noErr else { return }
            for i in 0..<count {
                var ptr: UnsafePointer<UInt8>?
                var size = 0
                if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                    fmt, parameterSetIndex: i, parameterSetPointerOut: &ptr,
                    parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil
                ) == noErr, let p = ptr, size > 0 {
                    out.append(contentsOf: startCode)
                    out.append(p, count: size)
                }
            }
        }
    }
}

// MARK: - TurboStreamer (ScreenCaptureKit + Low-Latency VT + Bounded Annex-B TCP)

final class TurboStreamer: NSObject, SCStreamOutput, SCStreamDelegate {
    struct Config {
        var host: String
        var udpPort: UInt16 // Dedicated Turbo media port (TCP Annex-B AU)
        var codec: String
        var width: Int
        var height: Int
        var fps: Int
        var bitrateMbps: Int
        var useVirtualDisplay: Bool
        var preferredDisplayID: CGDirectDisplayID?
    }

    var onLog: ((String) -> Void)?
    var onStarted: ((String, Int, Int, Int, Bool) -> Void)?
    var onStopped: ((String) -> Void)?
    var onError: ((String, String) -> Void)?

    private let stateLock = NSLock()
    private let captureQueue = DispatchQueue(label: "com.airseam.turbo.capture", qos: .userInteractive)
    private let netQueue = DispatchQueue(label: "com.airseam.turbo.net", qos: .userInteractive)
    private let virtualDisplay = VirtualDisplayController()
    private let maxPendingEncodes = 2
    private let maxInFlightSends = 4

    private var stream: SCStream?
    private var encoder: VTCompressionSession?
    private var tcpConn: NWConnection?
    private var tcpReady: Bool = false
    private var pendingEncodes: Int = 0
    private var inFlightSends: Int = 0
    private var lastPixelBuffer: CVPixelBuffer?
    private var trailingFlushWork: DispatchWorkItem?
    private var activeCodec: String = "h264"
    private var forceKeyFrameFlag: Bool = false
    private(set) var isRunning: Bool = false
    private(set) var activeDisplayID: CGDirectDisplayID?

    func requestKeyFrame() {
        stateLock.lock()
        forceKeyFrameFlag = true
        stateLock.unlock()
    }

    func start(config: Config) {
        if isRunning {
            stop(reason: "restart")
        }

        guard CGPreflightScreenCaptureAccess() else {
            CGRequestScreenCaptureAccess()
            onLog?("turbo: screen recording permission missing")
            onError?("screen_permission", "Screen Recording permission required in System Settings -> Privacy & Security -> Screen Recording")
            return
        }

        Task { [weak self] in
            guard let self = self else { return }
            await self.startAsync(config: config)
        }
    }

    private func startAsync(config: Config) async {
        let reqW = max(640, (config.width / 2) * 2)
        let reqH = max(480, (config.height / 2) * 2)
        let fps = max(24, min(120, config.fps))
        let bitrateMbps = max(4, min(80, config.bitrateMbps))

        var createdVirtual = false
        var chosenVirtualID: CGDirectDisplayID?
        if config.useVirtualDisplay {
            if let vid = await MainActor.run(body: {
                self.virtualDisplay.create(width: reqW, height: reqH, refreshRate: Double(fps), hiDPI: false)
            }) {
                createdVirtual = true
                chosenVirtualID = vid
                onLog?("turbo: created virtual display id=\(vid) \(reqW)x\(reqH)@\(fps)")
                try? await Task.sleep(nanoseconds: 350_000_000)
            } else {
                onLog?("turbo: virtual display unavailable, falling back to physical display")
            }
        }

        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        } catch {
            virtualDisplay.destroy()
            onError?("capture_init", "SCShareableContent failed: \(error.localizedDescription)")
            return
        }

        let display: SCDisplay?
        if let vid = chosenVirtualID, let match = content.displays.first(where: { $0.displayID == vid }) {
            display = match
        } else if let pref = config.preferredDisplayID, let match = content.displays.first(where: { $0.displayID == pref }) {
            display = match
        } else {
            let mainId = CGMainDisplayID()
            display = content.displays.first(where: { $0.displayID == mainId }) ?? content.displays.first
        }

        guard let targetDisplay = display else {
            virtualDisplay.destroy()
            onError?("no_display", "No capturable display found")
            return
        }

        var encW = reqW
        var encH = reqH
        if !createdVirtual {
            let scale = CGDisplayPixelsWide(targetDisplay.displayID) > 0
                ? Double(CGDisplayPixelsWide(targetDisplay.displayID)) / max(1.0, Double(targetDisplay.width))
                : 1.0
            let dispPxW = Int(Double(targetDisplay.width) * max(1.0, scale))
            let dispPxH = Int(Double(targetDisplay.height) * max(1.0, scale))
            if dispPxW > 0 && dispPxH > 0 {
                let ratio = min(1.0, Double(reqW) / Double(dispPxW), Double(reqH) / Double(dispPxH))
                encW = max(640, (Int(Double(dispPxW) * ratio) / 2) * 2)
                encH = max(480, (Int(Double(dispPxH) * ratio) / 2) * 2)
            }
        }

        var actualCodec = config.codec.lowercased() == "h264" ? "h264" : "hevc"
        var session = createEncoder(width: encW, height: encH, fps: fps, bitrateMbps: bitrateMbps, codec: actualCodec)
        if session == nil && actualCodec == "hevc" {
            onLog?("turbo: HEVC encoder unavailable, falling back to H.264")
            actualCodec = "h264"
            session = createEncoder(width: encW, height: encH, fps: fps, bitrateMbps: bitrateMbps, codec: actualCodec)
        }
        guard let vtSession = session else {
            virtualDisplay.destroy()
            onError?("encoder_init", "VTCompressionSession creation failed")
            return
        }

        guard let nwPort = NWEndpoint.Port(rawValue: config.udpPort) else {
            VTCompressionSessionInvalidate(vtSession)
            virtualDisplay.destroy()
            onError?("bad_port", "Invalid Turbo port \(config.udpPort)")
            return
        }

        let tcpOpts = NWProtocolTCP.Options()
        tcpOpts.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcpOpts)
        let conn = NWConnection(host: NWEndpoint.Host(config.host), port: nwPort, using: params)
        conn.stateUpdateHandler = { [weak self, weak conn] state in
            guard let self = self, let conn = conn else { return }
            self.stateLock.lock()
            let isCurrent = (self.tcpConn === conn)
            self.stateLock.unlock()
            guard isCurrent else { return }
            switch state {
            case .ready:
                self.stateLock.lock()
                self.tcpReady = true
                self.pendingEncodes = 0
                self.inFlightSends = 0
                self.forceKeyFrameFlag = true
                self.stateLock.unlock()
                self.onLog?("turbo: TCP media link ready -> \(config.host):\(config.udpPort)")
            case .failed(let err):
                self.onLog?("turbo: TCP media link failed: \(err)")
                self.stop(reason: "tcp_disconnected")
            case .cancelled:
                self.stateLock.lock()
                self.tcpReady = false
                self.stateLock.unlock()
            default:
                break
            }
        }

        stateLock.lock()
        tcpConn = conn
        tcpReady = false
        pendingEncodes = 0
        inFlightSends = 0
        stateLock.unlock()
        conn.start(queue: netQueue)

        let filter = SCContentFilter(display: targetDisplay, excludingWindows: [])
        let scCfg = SCStreamConfiguration()
        scCfg.width = encW
        scCfg.height = encH
        scCfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
        scCfg.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        scCfg.queueDepth = 4
        scCfg.capturesAudio = false
        scCfg.showsCursor = true // Essential: Windows hides local cursor during F4 capture
        scCfg.colorSpaceName = CGColorSpace.sRGB

        let scStream = SCStream(filter: filter, configuration: scCfg, delegate: self)
        do {
            try scStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: captureQueue)
            try await scStream.startCapture()
        } catch {
            stateLock.lock()
            if tcpConn === conn { tcpConn = nil; tcpReady = false }
            stateLock.unlock()
            conn.cancel()
            VTCompressionSessionInvalidate(vtSession)
            virtualDisplay.destroy()
            onError?("capture_start", "SCStream startCapture failed: \(error.localizedDescription)")
            return
        }

        stateLock.lock()
        stream = scStream
        encoder = vtSession
        activeCodec = actualCodec
        activeDisplayID = targetDisplay.displayID
        forceKeyFrameFlag = true
        isRunning = true
        stateLock.unlock()

        onLog?("turbo: streaming TCP Annex-B \(actualCodec.uppercased()) \(encW)x\(encH)@\(fps) \(bitrateMbps)Mbps -> \(config.host):\(config.udpPort) virtual=\(createdVirtual)")
        onStarted?(actualCodec, encW, encH, fps, createdVirtual)
    }

    private func createEncoder(width: Int, height: Int, fps: Int, bitrateMbps: Int, codec: String) -> VTCompressionSession? {
        let isHEVC = (codec == "hevc")
        let codecType: CMVideoCodecType = isHEVC ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264

        func makeSession(lowLatencySpec: Bool) -> VTCompressionSession? {
            var encoderSpec: [CFString: Any] = [
                kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: kCFBooleanTrue as Any,
            ]
            if lowLatencySpec {
                encoderSpec[kVTVideoEncoderSpecification_EnableLowLatencyRateControl] = kCFBooleanTrue as Any
            }
            var session: VTCompressionSession?
            let status = VTCompressionSessionCreate(
                allocator: kCFAllocatorDefault,
                width: Int32(width),
                height: Int32(height),
                codecType: codecType,
                encoderSpecification: encoderSpec as CFDictionary,
                imageBufferAttributes: nil,
                compressedDataAllocator: nil,
                outputCallback: nil,
                refcon: nil,
                compressionSessionOut: &session
            )
            return status == noErr ? session : nil
        }

        guard let vt = makeSession(lowLatencySpec: true) ?? makeSession(lowLatencySpec: false) else {
            return nil
        }

        let avgBits = bitrateMbps * 1_000_000
        let maxBytesPerSec = Double(bitrateMbps) * 125_000.0 * 1.5 // ~1.5x burst ceiling (bytes/sec)
        let dataRateLimits: [NSNumber] = [NSNumber(value: Int(maxBytesPerSec)), NSNumber(value: 1)]

        VTSessionSetProperty(vt, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(vt, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(vt, key: kVTCompressionPropertyKey_MaxFrameDelayCount, value: NSNumber(value: 1))
        VTSessionSetProperty(
            vt,
            key: kVTCompressionPropertyKey_ProfileLevel,
            value: isHEVC ? kVTProfileLevel_HEVC_Main_AutoLevel : kVTProfileLevel_H264_Baseline_AutoLevel
        )
        VTSessionSetProperty(vt, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: avgBits))
        VTSessionSetProperty(vt, key: kVTCompressionPropertyKey_DataRateLimits, value: dataRateLimits as CFArray)
        VTSessionSetProperty(vt, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: NSNumber(value: fps * 5))
        VTSessionSetProperty(vt, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: fps))
        VTSessionSetProperty(vt, key: kVTCompressionPropertyKey_ColorPrimaries, value: kCVImageBufferColorPrimaries_ITU_R_709_2)
        VTSessionSetProperty(vt, key: kVTCompressionPropertyKey_TransferFunction, value: kCVImageBufferTransferFunction_ITU_R_709_2)
        VTSessionSetProperty(vt, key: kVTCompressionPropertyKey_YCbCrMatrix, value: kCVImageBufferYCbCrMatrix_ITU_R_709_2)

        VTCompressionSessionPrepareToEncodeFrames(vt)
        return vt
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid else { return }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
           let first = attachments.first,
           let rawStatus = first[.status] as? Int,
           let status = SCFrameStatus(rawValue: rawStatus),
           status != .complete {
            return
        }
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let dur = CMSampleBufferGetDuration(sampleBuffer)
        encodeAndSend(pixelBuffer: pixelBuffer, pts: pts, dur: dur, isFlush: false)
    }

    private func encodeAndSend(pixelBuffer: CVPixelBuffer, pts: CMTime, dur: CMTime, isFlush: Bool) {
        stateLock.lock()
        let vt = encoder
        let conn = tcpConn
        let ready = tcpReady
        let pEnc = pendingEncodes
        let iSend = inFlightSends
        let isHEVC = (activeCodec == "hevc")
        let forceIDR = forceKeyFrameFlag && !isFlush
        let encCap = isFlush ? 1 : maxPendingEncodes
        let sendCap = isFlush ? 2 : maxInFlightSends
        // Bounded backpressure: skip BEFORE encoding so reference chain stays 100% intact
        // and the TCP send buffer never builds latency!
        guard ready, pEnc < encCap, iSend < sendCap, let vtSession = vt, let nwConn = conn else {
            stateLock.unlock()
            return
        }
        if forceIDR { forceKeyFrameFlag = false }
        pendingEncodes += 1
        if !isFlush {
            lastPixelBuffer = pixelBuffer
        }
        stateLock.unlock()

        if !isFlush {
            trailingFlushWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self = self else { return }
                self.stateLock.lock()
                let buf = self.lastPixelBuffer
                let canFlush = self.isRunning && self.tcpReady && self.pendingEncodes == 0 && self.inFlightSends < 2
                self.stateLock.unlock()
                if canFlush, let pb = buf {
                    let nowPts = CMTime(seconds: CFAbsoluteTimeGetCurrent(), preferredTimescale: 90000)
                    self.encodeAndSend(pixelBuffer: pb, pts: nowPts, dur: .invalid, isFlush: true)
                }
            }
            trailingFlushWork = work
            captureQueue.asyncAfter(deadline: .now() + 0.010, execute: work)
        }

        let frameProps: CFDictionary? = forceIDR
            ? ([kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue as Any] as CFDictionary)
            : nil

        VTCompressionSessionEncodeFrame(
            vtSession,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: pts,
            duration: dur,
            frameProperties: frameProps,
            infoFlagsOut: nil
        ) { [weak self] status, _, encodedSample in
            guard let self = self else { return }
            self.stateLock.lock()
            if self.pendingEncodes > 0 { self.pendingEncodes -= 1 }
            self.stateLock.unlock()
            guard status == noErr, let sbuf = encodedSample else { return }
            guard let framePacket = AnnexBAccessUnitBuilder.buildFramedAU(sampleBuffer: sbuf, isHEVC: isHEVC) else {
                return
            }
            self.stateLock.lock()
            guard self.tcpConn === nwConn, self.tcpReady else {
                self.stateLock.unlock()
                return
            }
            self.inFlightSends += 1
            self.stateLock.unlock()

            self.netQueue.async {
                nwConn.send(content: framePacket, completion: .contentProcessed { [weak self] error in
                    guard let self = self else { return }
                    self.stateLock.lock()
                    if self.tcpConn === nwConn && self.inFlightSends > 0 {
                        self.inFlightSends -= 1
                    }
                    self.stateLock.unlock()
                    if let error = error {
                        self.onLog?("turbo: TCP send error: \(error.localizedDescription)")
                    }
                })
            }
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        onLog?("turbo: SCStream stopped with error: \(error.localizedDescription)")
        stop(reason: "stream_error: \(error.localizedDescription)")
    }

    func stop(reason: String = "stopped") {
        trailingFlushWork?.cancel()
        trailingFlushWork = nil
        stateLock.lock()
        let wasRunning = isRunning
        let sc = stream
        let vt = encoder
        let conn = tcpConn
        stream = nil
        encoder = nil
        tcpConn = nil
        tcpReady = false
        pendingEncodes = 0
        inFlightSends = 0
        lastPixelBuffer = nil
        activeDisplayID = nil
        isRunning = false
        stateLock.unlock()

        if let sc = sc {
            Task {
                try? await sc.stopCapture()
            }
        }
        if let vt = vt {
            VTCompressionSessionCompleteFrames(vt, untilPresentationTimeStamp: .invalid)
            VTCompressionSessionInvalidate(vt)
        }
        conn?.cancel()
        virtualDisplay.destroy()

        if wasRunning {
            onLog?("turbo: stopped (\(reason))")
            onStopped?(reason)
        }
    }
}
