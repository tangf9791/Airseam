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

// MARK: - RTP Packetizer (RFC 7798 HEVC & RFC 6184 H.264, PT=96, 90kHz)

final class RTPVideoPacketizer {
    private let maxPayload = 1200
    private let payloadType: UInt8 = 96
    private let ssrc: UInt32 = UInt32.random(in: 1...UInt32.max)
    private var seq: UInt16 = UInt16.random(in: 0...UInt16.max)
    private var startPTS: Double?

    func reset() {
        startPTS = nil
    }

    func packetize(sampleBuffer: CMSampleBuffer, isHEVC: Bool) -> [Data] {
        var nalus: [Data] = []

        var isKeyframe = false
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]],
           let first = attachments.first {
            let notSync = (first[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false
            isKeyframe = !notSync
        } else {
            isKeyframe = true
        }

        if isKeyframe, let fmt = CMSampleBufferGetFormatDescription(sampleBuffer) {
            nalus.append(contentsOf: extractParameterSets(from: fmt, isHEVC: isHEVC))
        }

        guard let block = CMSampleBufferGetDataBuffer(sampleBuffer) else { return [] }
        var totalLen = 0
        var dataPtr: UnsafeMutablePointer<Int8>?
        let status = CMBlockBufferGetDataPointer(
            block,
            atOffset: 0,
            lengthAtOffsetOut: nil,
            totalLengthOut: &totalLen,
            dataPointerOut: &dataPtr
        )
        guard status == kCMBlockBufferNoErr, let rawPtr = dataPtr, totalLen > 4 else { return [] }

        let bytes = UnsafeRawBufferPointer(start: rawPtr, count: totalLen)
        var offset = 0
        while offset + 4 <= totalLen {
            let b0 = UInt32(bytes[offset])
            let b1 = UInt32(bytes[offset + 1])
            let b2 = UInt32(bytes[offset + 2])
            let b3 = UInt32(bytes[offset + 3])
            let naluLen = Int((b0 << 24) | (b1 << 16) | (b2 << 8) | b3)
            offset += 4
            guard naluLen > 0, offset + naluLen <= totalLen else { break }
            let slice = Data(bytes: rawPtr.advanced(by: offset), count: naluLen)
            nalus.append(slice)
            offset += naluLen
        }

        guard !nalus.isEmpty else { return [] }

        let ptsSec = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
        if startPTS == nil || !ptsSec.isFinite {
            startPTS = ptsSec.isFinite ? ptsSec : 0
        }
        let rel = max(0.0, (ptsSec.isFinite ? ptsSec : 0) - (startPTS ?? 0))
        let rtpTimestamp = UInt32(truncatingIfNeeded: UInt64(rel * 90000.0))

        var packets: [Data] = []
        packets.reserveCapacity(nalus.count * 2)

        for (idx, nalu) in nalus.enumerated() {
            let isLastNalu = (idx == nalus.count - 1)
            if nalu.count <= maxPayload {
                packets.append(makeRTPPacket(payload: nalu, timestamp: rtpTimestamp, marker: isLastNalu))
            } else if isHEVC {
                packets.append(contentsOf: fragmentHEVC(nalu: nalu, timestamp: rtpTimestamp, isLastNalu: isLastNalu))
            } else {
                packets.append(contentsOf: fragmentH264(nalu: nalu, timestamp: rtpTimestamp, isLastNalu: isLastNalu))
            }
        }
        return packets
    }

    private func extractParameterSets(from fmt: CMFormatDescription, isHEVC: Bool) -> [Data] {
        var result: [Data] = []
        var count = 0
        if isHEVC {
            guard CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                fmt, parameterSetIndex: 0, parameterSetPointerOut: nil,
                parameterSetSizeOut: nil, parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil
            ) == noErr else { return [] }
            for i in 0..<count {
                var ptr: UnsafePointer<UInt8>?
                var size = 0
                if CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                    fmt, parameterSetIndex: i, parameterSetPointerOut: &ptr,
                    parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil
                ) == noErr, let p = ptr, size > 0 {
                    result.append(Data(bytes: p, count: size))
                }
            }
        } else {
            guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                fmt, parameterSetIndex: 0, parameterSetPointerOut: nil,
                parameterSetSizeOut: nil, parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil
            ) == noErr else { return [] }
            for i in 0..<count {
                var ptr: UnsafePointer<UInt8>?
                var size = 0
                if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                    fmt, parameterSetIndex: i, parameterSetPointerOut: &ptr,
                    parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil
                ) == noErr, let p = ptr, size > 0 {
                    result.append(Data(bytes: p, count: size))
                }
            }
        }
        return result
    }

    private func fragmentHEVC(nalu: Data, timestamp: UInt32, isLastNalu: Bool) -> [Data] {
        guard nalu.count > 2 else { return [] }
        let hdr0 = nalu[nalu.startIndex]
        let hdr1 = nalu[nalu.startIndex + 1]
        let nalType = (hdr0 >> 1) & 0x3F
        // PayloadHdr with type 49 (FU)
        let fuHdr0 = (hdr0 & 0x81) | (49 << 1)
        let fuHdr1 = hdr1
        let chunkMax = maxPayload - 3
        let bodyStart = nalu.startIndex + 2
        let bodyEnd = nalu.endIndex
        var offset = bodyStart
        var out: [Data] = []
        while offset < bodyEnd {
            let end = min(offset + chunkMax, bodyEnd)
            let isFirst = (offset == bodyStart)
            let isLast = (end == bodyEnd)
            var fuHeader = nalType
            if isFirst { fuHeader |= 0x80 }
            if isLast { fuHeader |= 0x40 }
            var payload = Data(capacity: 3 + (end - offset))
            payload.append(fuHdr0)
            payload.append(fuHdr1)
            payload.append(fuHeader)
            payload.append(nalu.subdata(in: offset..<end))
            out.append(makeRTPPacket(payload: payload, timestamp: timestamp, marker: isLastNalu && isLast))
            offset = end
        }
        return out
    }

    private func fragmentH264(nalu: Data, timestamp: UInt32, isLastNalu: Bool) -> [Data] {
        guard nalu.count > 1 else { return [] }
        let origHeader = nalu[nalu.startIndex]
        let nri = origHeader & 0xE0
        let nalType = origHeader & 0x1F
        let fuIndicator = nri | 28 // FU-A
        let chunkMax = maxPayload - 2
        let bodyStart = nalu.startIndex + 1
        let bodyEnd = nalu.endIndex
        var offset = bodyStart
        var out: [Data] = []
        while offset < bodyEnd {
            let end = min(offset + chunkMax, bodyEnd)
            let isFirst = (offset == bodyStart)
            let isLast = (end == bodyEnd)
            var fuHeader = nalType
            if isFirst { fuHeader |= 0x80 }
            if isLast { fuHeader |= 0x40 }
            var payload = Data(capacity: 2 + (end - offset))
            payload.append(fuIndicator)
            payload.append(fuHeader)
            payload.append(nalu.subdata(in: offset..<end))
            out.append(makeRTPPacket(payload: payload, timestamp: timestamp, marker: isLastNalu && isLast))
            offset = end
        }
        return out
    }

    private func makeRTPPacket(payload: Data, timestamp: UInt32, marker: Bool) -> Data {
        let s = seq
        seq = seq &+ 1
        var pkt = Data(capacity: 12 + payload.count)
        pkt.append(0x80) // V=2
        pkt.append((marker ? 0x80 : 0x00) | (payloadType & 0x7F))
        pkt.append(UInt8((s >> 8) & 0xFF))
        pkt.append(UInt8(s & 0xFF))
        pkt.append(UInt8((timestamp >> 24) & 0xFF))
        pkt.append(UInt8((timestamp >> 16) & 0xFF))
        pkt.append(UInt8((timestamp >> 8) & 0xFF))
        pkt.append(UInt8(timestamp & 0xFF))
        pkt.append(UInt8((ssrc >> 24) & 0xFF))
        pkt.append(UInt8((ssrc >> 16) & 0xFF))
        pkt.append(UInt8((ssrc >> 8) & 0xFF))
        pkt.append(UInt8(ssrc & 0xFF))
        pkt.append(payload)
        return pkt
    }
}

// MARK: - TurboStreamer (ScreenCaptureKit + VTCompressionSession + UDP RTP)

final class TurboStreamer: NSObject, SCStreamOutput, SCStreamDelegate {
    struct Config {
        var host: String
        var udpPort: UInt16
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
    private let udpQueue = DispatchQueue(label: "com.airseam.turbo.udp", qos: .userInteractive)
    private let virtualDisplay = VirtualDisplayController()
    private let packetizer = RTPVideoPacketizer()

    private var stream: SCStream?
    private var encoder: VTCompressionSession?
    private var udpConn: NWConnection?
    private var activeCodec: String = "hevc"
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

        // Setup VideoToolbox encoder (HEVC preferred, auto-fallback to H.264)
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
            onError?("bad_port", "Invalid UDP port \(config.udpPort)")
            return
        }

        let conn = NWConnection(host: NWEndpoint.Host(config.host), port: nwPort, using: .udp)
        conn.start(queue: udpQueue)

        let filter = SCContentFilter(display: targetDisplay, excludingWindows: [])
        let scCfg = SCStreamConfiguration()
        scCfg.width = encW
        scCfg.height = encH
        scCfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
        scCfg.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        scCfg.queueDepth = 3
        scCfg.showsCursor = true // Essential: Windows hides local cursor during F4 capture
        scCfg.colorSpaceName = CGColorSpace.sRGB

        let scStream = SCStream(filter: filter, configuration: scCfg, delegate: self)
        do {
            try scStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: captureQueue)
            try await scStream.startCapture()
        } catch {
            conn.cancel()
            VTCompressionSessionInvalidate(vtSession)
            virtualDisplay.destroy()
            onError?("capture_start", "SCStream startCapture failed: \(error.localizedDescription)")
            return
        }

        stateLock.lock()
        packetizer.reset()
        stream = scStream
        encoder = vtSession
        udpConn = conn
        activeCodec = actualCodec
        activeDisplayID = targetDisplay.displayID
        forceKeyFrameFlag = true
        isRunning = true
        stateLock.unlock()

        onLog?("turbo: streaming \(actualCodec.uppercased()) \(encW)x\(encH)@\(fps) \(bitrateMbps)Mbps -> \(config.host):\(config.udpPort) virtual=\(createdVirtual)")
        onStarted?(actualCodec, encW, encH, fps, createdVirtual)
    }

    private func createEncoder(width: Int, height: Int, fps: Int, bitrateMbps: Int, codec: String) -> VTCompressionSession? {
        let isHEVC = (codec == "hevc")
        let codecType: CMVideoCodecType = isHEVC ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264
        let encoderSpec: [CFString: Any] = [
            kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: kCFBooleanTrue as Any,
        ]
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
        guard status == noErr, let vt = session else {
            return nil
        }

        let avgBits = bitrateMbps * 1_000_000
        let maxBytesPerSec = Double(bitrateMbps) * 125_000.0 * 1.35 // ~1.35x burst ceiling (bytes/sec)
        let dataRateLimits: [NSNumber] = [NSNumber(value: Int(maxBytesPerSec)), NSNumber(value: 1)]

        VTSessionSetProperty(vt, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(vt, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(
            vt,
            key: kVTCompressionPropertyKey_ProfileLevel,
            value: isHEVC ? kVTProfileLevel_HEVC_Main_AutoLevel : kVTProfileLevel_H264_High_AutoLevel
        )
        VTSessionSetProperty(vt, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: avgBits))
        VTSessionSetProperty(vt, key: kVTCompressionPropertyKey_DataRateLimits, value: dataRateLimits as CFArray)
        VTSessionSetProperty(vt, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: NSNumber(value: fps * 2))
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

        stateLock.lock()
        let vt = encoder
        let conn = udpConn
        let isHEVC = (activeCodec == "hevc")
        let forceIDR = forceKeyFrameFlag
        if forceIDR { forceKeyFrameFlag = false }
        stateLock.unlock()

        guard let vtSession = vt, let nwConn = conn else { return }

        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let dur = CMSampleBufferGetDuration(sampleBuffer)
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
            guard status == noErr, let self = self, let sbuf = encodedSample else { return }
            let packets = self.packetizer.packetize(sampleBuffer: sbuf, isHEVC: isHEVC)
            guard !packets.isEmpty else { return }
            self.udpQueue.async {
                nwConn.batch {
                    for pkt in packets {
                        nwConn.send(content: pkt, completion: .idempotent)
                    }
                }
            }
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        onLog?("turbo: SCStream stopped with error: \(error.localizedDescription)")
        stop(reason: "stream_error: \(error.localizedDescription)")
    }

    func stop(reason: String = "stopped") {
        stateLock.lock()
        let wasRunning = isRunning
        let sc = stream
        let vt = encoder
        let conn = udpConn
        stream = nil
        encoder = nil
        udpConn = nil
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
