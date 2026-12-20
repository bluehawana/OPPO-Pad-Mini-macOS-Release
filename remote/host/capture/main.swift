// SPDX-License-Identifier: BSD-2-Clause-Patent
//
// remoteos-capture: captures one display with ScreenCaptureKit, encodes it as
// low-latency H.264 with VideoToolbox, and writes framed messages to stdout.
// It reads one JSON command per line on stdin (keyframe requests and input).
// remoteos-host starts it and is its only user.
//
// Message on stdout: type(1) flags(1) reserved(2) length(4, BE) pts-usec(8, BE) payload
//   type 1 = video sample, AVCC (4-byte NAL lengths); flags bit 0 = keyframe
//   type 2 = JSON (info or error)
//   type 3 = decoder configuration (avcC)

import ApplicationServices
import CoreGraphics
import CoreMedia
import Foundation
import ScreenCaptureKit
import VideoToolbox

// MARK: output

let outLock = NSLock()
let out = FileHandle.standardOutput

func be<T: FixedWidthInteger>(_ v: T) -> Data {
    var b = v.bigEndian
    return withUnsafeBytes(of: &b) { Data($0) }
}

func emit(type: UInt8, flags: UInt8 = 0, pts: UInt64 = 0, payload: Data) {
    var msg = Data(capacity: 16 + payload.count)
    msg.append(type); msg.append(flags); msg.append(0); msg.append(0)
    msg.append(be(UInt32(payload.count)))
    msg.append(be(pts))
    msg.append(payload)
    outLock.lock()
    defer { outLock.unlock() }
    do { try out.write(contentsOf: msg) } catch { exit(0) } // the host went away
}

func emitJSON(_ obj: [String: Any]) {
    if let d = try? JSONSerialization.data(withJSONObject: obj) { emit(type: 2, payload: d) }
}

func log(_ s: String) { FileHandle.standardError.write((s + "\n").data(using: .utf8)!) }

/// Undoes display changes before the helper exits.
var cleanup: () -> Void = {}

func fail(_ message: String, code: Int32 = 2) -> Never {
    cleanup()
    emitJSON(["type": "error", "message": message])
    log("remoteos-capture: " + message)
    exit(code)
}

// MARK: options

var fps = 30
var bitrate = 8_000_000
var maxWidth = 1920
var displayIndex = 0
var virtualSize: (w: Int, h: Int)?   // logical points; pixels are twice that
var arrange = "mirror"               // mirror: every screen shows the virtual one; extend: it is an extra screen
do {
    let usage = "usage: remoteos-capture [--fps N] [--bitrate BPS] [--max-width PX] [--display INDEX] [--virtual WxH] [--arrange mirror|extend]"
    var it = CommandLine.arguments.dropFirst().makeIterator()
    while let a = it.next() {
        guard let raw = it.next() else { fail(usage) }
        switch a {
        case "--virtual":
            let p = raw.lowercased().split(separator: "x").compactMap { Int($0) }
            guard p.count == 2 else { fail(usage) }
            virtualSize = (min(max(p[0], 480), 3840) / 2 * 2, min(max(p[1], 320), 2400) / 2 * 2)
        case "--arrange":
            guard raw == "mirror" || raw == "extend" else { fail(usage) }
            arrange = raw
        default:
            guard let v = Int(raw) else { fail(usage) }
            switch a {
            case "--fps": fps = min(max(v, 5), 120)
            case "--bitrate": bitrate = min(max(v, 500_000), 80_000_000)
            case "--max-width": maxWidth = min(max(v, 640), 7680)
            case "--display": displayIndex = max(v, 0)
            default: fail("unknown option \(a)")
            }
        }
    }
}

// MARK: virtual display

/// A screen that exists only in software, sized for the device that is watching.
final class VirtualScreen {
    private let display: CGVirtualDisplay
    private var mirrored: [CGDirectDisplayID] = []
    var id: CGDirectDisplayID { display.displayID }

    init(width: Int, height: Int, arrange: String) {
        guard NSClassFromString("CGVirtualDisplay") != nil else {
            fail("this macOS version has no virtual display support; start the host with --desk-arrange off")
        }
        let desc = CGVirtualDisplayDescriptor()
        desc.queue = DispatchQueue.main
        desc.name = "RemoteOS"
        desc.maxPixelsWide = UInt(width * 2)
        desc.maxPixelsHigh = UInt(height * 2)
        // About 220 pixels per inch, so macOS treats it as a Retina screen of that size.
        desc.sizeInMillimeters = CGSize(width: Double(width * 2) / 220 * 25.4, height: Double(height * 2) / 220 * 25.4)
        desc.vendorID = 0x524F   // "RO"
        desc.productID = 0x0001
        desc.serialNum = 1
        guard let d = CGVirtualDisplay(descriptor: desc) else { fail("macOS refused to create a virtual display") }
        let settings = CGVirtualDisplaySettings()
        settings.hiDPI = 1
        settings.modes = [CGVirtualDisplayMode(width: UInt(width), height: UInt(height), refreshRate: 60)]
        guard d.apply(settings) else { fail("macOS refused the virtual display size \(width)x\(height)") }
        display = d

        // Pick the Retina variant of the mode.
        let opts = [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary
        if let modes = CGDisplayCopyAllDisplayModes(d.displayID, opts) as? [CGDisplayMode],
           let hi = modes.first(where: { $0.width == width && $0.height == height && $0.pixelWidth == width * 2 }) {
            CGDisplaySetDisplayMode(d.displayID, hi, nil)
        }

        if arrange == "mirror" {
            var count: UInt32 = 0
            var ids = [CGDirectDisplayID](repeating: 0, count: 16)
            CGGetOnlineDisplayList(16, &ids, &count)
            var cfg: CGDisplayConfigRef?
            if CGBeginDisplayConfiguration(&cfg) == .success {
                for other in ids.prefix(Int(count)) where other != d.displayID {
                    if CGConfigureDisplayMirrorOfDisplay(cfg, other, d.displayID) == .success { mirrored.append(other) }
                }
                // For this session only: it is undone when the helper exits, even if it crashes.
                CGCompleteDisplayConfiguration(cfg, .forSession)
            }
        }
    }

    func restore() {
        guard !mirrored.isEmpty else { return }
        var cfg: CGDisplayConfigRef?
        if CGBeginDisplayConfiguration(&cfg) == .success {
            for other in mirrored { CGConfigureDisplayMirrorOfDisplay(cfg, other, kCGNullDirectDisplay) }
            CGCompleteDisplayConfiguration(cfg, .forSession)
        }
        mirrored = []
    }
}
var virtualScreen: VirtualScreen?

// MARK: encoder

final class Encoder {
    private var session: VTCompressionSession?
    private var forceKey = true
    private var lastConfig = Data()

    init(width: Int, height: Int) {
        let spec = [kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true] as CFDictionary
        let st = VTCompressionSessionCreate(
            allocator: nil, width: Int32(width), height: Int32(height), codecType: kCMVideoCodecType_H264,
            encoderSpecification: spec, imageBufferAttributes: nil, compressedDataAllocator: nil,
            outputCallback: nil, refcon: nil, compressionSessionOut: &session)
        guard st == noErr, let s = session else { fail("could not create the video encoder (\(st))") }
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_High_AutoLevel)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AverageBitRate, value: bitrate as CFNumber)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: fps as CFNumber)
        // Keyframes are sent on request, not on a timer.
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: 36000 as CFNumber)
        VTCompressionSessionPrepareToEncodeFrames(s)
    }

    func requestKeyframe() { forceKey = true }

    func encode(_ pb: CVPixelBuffer, pts: CMTime) {
        guard let s = session else { return }
        var props: CFDictionary?
        if forceKey {
            props = [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary
            forceKey = false
        }
        VTCompressionSessionEncodeFrame(
            s, imageBuffer: pb, presentationTimeStamp: pts, duration: .invalid,
            frameProperties: props, infoFlagsOut: nil
        ) { [weak self] status, _, sbuf in
            guard status == noErr, let sbuf, CMSampleBufferDataIsReady(sbuf) else { return }
            self?.deliver(sbuf)
        }
    }

    private func deliver(_ sbuf: CMSampleBuffer) {
        var isKey = true
        if let arr = CMSampleBufferGetSampleAttachmentsArray(sbuf, createIfNecessary: false) as? [[CFString: Any]],
           let notSync = arr.first?[kCMSampleAttachmentKey_NotSync] as? Bool {
            isKey = !notSync
        }
        if isKey, let fmt = CMSampleBufferGetFormatDescription(sbuf),
           let atoms = CMFormatDescriptionGetExtension(fmt, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) as? [String: Any],
           let avcC = atoms["avcC"] as? Data, avcC != lastConfig {
            lastConfig = avcC
            emit(type: 3, payload: avcC)
        }
        guard let bb = CMSampleBufferGetDataBuffer(sbuf) else { return }
        let len = CMBlockBufferGetDataLength(bb)
        var data = Data(count: len)
        let st = data.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(bb, atOffset: 0, dataLength: len, destination: $0.baseAddress!) }
        guard st == noErr else { return }
        let t = CMSampleBufferGetPresentationTimeStamp(sbuf)
        let usec = UInt64(max(0, CMTimeGetSeconds(t)) * 1_000_000)
        emit(type: 1, flags: isKey ? 1 : 0, pts: usec, payload: data)
    }
}

// MARK: capture

final class Capturer: NSObject, SCStreamOutput, SCStreamDelegate {
    let queue = DispatchQueue(label: "remoteos.capture")
    private var stream: SCStream?
    private var encoder: Encoder?
    private var last: CVPixelBuffer?

    func start(display: SCDisplay, width: Int, height: Int) async throws {
        encoder = Encoder(width: width, height: height)
        let cfg = SCStreamConfiguration()
        cfg.width = width
        cfg.height = height
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
        cfg.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        cfg.showsCursor = true
        cfg.queueDepth = 4
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let s = SCStream(filter: filter, configuration: cfg, delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try await s.startCapture()
        stream = s
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sb.isValid, let pb = sb.imageBuffer else { return }
        if let arr = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
           let raw = arr.first?[.status] as? Int, let status = SCFrameStatus(rawValue: raw), status != .complete {
            return
        }
        last = pb
        encoder?.encode(pb, pts: sb.presentationTimeStamp)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        fail("screen capture stopped: \(error.localizedDescription)", code: 3)
    }

    /// A still screen produces no frames, so a new viewer gets the last one again as a keyframe.
    func keyframe() {
        queue.async {
            self.encoder?.requestKeyframe()
            if let pb = self.last {
                self.encoder?.encode(pb, pts: CMClockGetTime(CMClockGetHostTimeClock()))
            }
        }
    }
}

// MARK: input

final class Input {
    private let bounds: CGRect
    private let src = CGEventSource(stateID: .combinedSessionState)
    private var pos: CGPoint
    private var down: Set<Int> = []
    private var clickCount = 0
    private var lastClick = Date.distantPast
    private var lastClickPos = CGPoint.zero
    private var lastButton = -1

    init(bounds: CGRect) {
        self.bounds = bounds
        pos = CGPoint(x: bounds.midX, y: bounds.midY)
        if let e = CGEvent(source: nil), bounds.contains(e.location) { pos = e.location }
    }

    private func flags(_ m: Int) -> CGEventFlags {
        var f = CGEventFlags()
        if m & 1 != 0 { f.insert(.maskShift) }
        if m & 2 != 0 { f.insert(.maskControl) }
        if m & 4 != 0 { f.insert(.maskAlternate) }
        if m & 8 != 0 { f.insert(.maskCommand) }
        return f
    }

    private func clamp() {
        pos.x = min(max(pos.x, bounds.minX), bounds.maxX - 1)
        pos.y = min(max(pos.y, bounds.minY), bounds.maxY - 1)
    }

    private func postMove(_ m: Int) {
        clamp()
        let (type, button): (CGEventType, CGMouseButton) =
            down.contains(0) ? (.leftMouseDragged, .left) :
            down.contains(1) ? (.rightMouseDragged, .right) :
            down.contains(2) ? (.otherMouseDragged, .center) : (.mouseMoved, .left)
        guard let e = CGEvent(mouseEventSource: src, mouseType: type, mouseCursorPosition: pos, mouseButton: button) else { return }
        e.flags = flags(m)
        e.post(tap: .cghidEventTap)
    }

    func moveAbs(x: Double, y: Double, mods: Int) {
        pos = CGPoint(x: bounds.minX + CGFloat(min(max(x, 0), 1)) * bounds.width,
                      y: bounds.minY + CGFloat(min(max(y, 0), 1)) * bounds.height)
        postMove(mods)
    }

    func moveRel(dx: Double, dy: Double, mods: Int) {
        pos.x += CGFloat(dx); pos.y += CGFloat(dy)
        postMove(mods)
    }

    func button(_ b: Int, isDown: Bool, mods: Int) {
        guard (0...2).contains(b) else { return }
        clamp()
        if isDown {
            let now = Date()
            let near = abs(pos.x - lastClickPos.x) < 6 && abs(pos.y - lastClickPos.y) < 6
            clickCount = (b == lastButton && near && now.timeIntervalSince(lastClick) < 0.45) ? clickCount + 1 : 1
            lastClick = now; lastClickPos = pos; lastButton = b
            down.insert(b)
        } else {
            guard down.remove(b) != nil else { return }
        }
        let type: CGEventType = [isDown ? .leftMouseDown : .leftMouseUp, isDown ? .rightMouseDown : .rightMouseUp, isDown ? .otherMouseDown : .otherMouseUp][b]
        let mb: CGMouseButton = [.left, .right, .center][b]
        guard let e = CGEvent(mouseEventSource: src, mouseType: type, mouseCursorPosition: pos, mouseButton: mb) else { return }
        e.setIntegerValueField(.mouseEventClickState, value: Int64(max(clickCount, 1)))
        e.flags = flags(mods)
        e.post(tap: .cghidEventTap)
    }

    func scroll(dx: Double, dy: Double, mods: Int) {
        guard let e = CGEvent(scrollWheelEvent2Source: src, units: .pixel, wheelCount: 2,
                              wheel1: Int32(max(-2000, min(2000, dy))), wheel2: Int32(max(-2000, min(2000, dx))), wheel3: 0) else { return }
        e.flags = flags(mods)
        e.post(tap: .cghidEventTap)
    }

    func key(_ code: Int, isDown: Bool, mods: Int) {
        guard (0...127).contains(code), let e = CGEvent(keyboardEventSource: src, virtualKey: CGKeyCode(code), keyDown: isDown) else { return }
        e.flags = flags(mods)
        e.post(tap: .cghidEventTap)
    }

    func text(_ s: String) {
        for ch in s.prefix(2000) {
            let units = Array(String(ch).utf16)
            for isDown in [true, false] {
                guard let e = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: isDown) else { continue }
                e.flags = []
                e.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
                e.post(tap: .cghidEventTap)
            }
        }
    }

    /// Lets go of anything still held, so a dropped connection does not leave a button stuck.
    func releaseAll() {
        for b in down { button(b, isDown: false, mods: 0) }
    }
}

// MARK: main

signal(SIGPIPE, SIG_IGN)
let capturer = Capturer()

func num(_ v: Any?) -> Double { (v as? NSNumber)?.doubleValue ?? 0 }

Task {
    let screenOK = CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess()
    let inputOK = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)

    if let v = virtualSize {
        let vs = VirtualScreen(width: v.w, height: v.h, arrange: arrange)
        virtualScreen = vs
        cleanup = { vs.restore() }
    }

    var content: SCShareableContent?
    var picked: SCDisplay?
    // A new virtual display takes a moment to show up in the capture list.
    for _ in 0..<30 {
        do {
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        } catch {
            fail("macOS refused screen capture. Allow it in System Settings > Privacy & Security > Screen & System Audio Recording for the app that runs remoteos-host, then start again. (\(error.localizedDescription))")
        }
        guard let vs = virtualScreen else { break }
        picked = content?.displays.first(where: { $0.displayID == vs.id })
        if picked != nil { break }
        try? await Task.sleep(nanoseconds: 200_000_000)
    }
    guard let content, !content.displays.isEmpty else { fail("no display found") }
    if virtualScreen != nil, picked == nil { fail("the virtual display did not become available for capture") }
    let display = picked ?? content.displays[min(displayIndex, content.displays.count - 1)]
    let bounds = CGDisplayBounds(display.displayID)
    var pxW = display.width, pxH = display.height
    if let mode = CGDisplayCopyDisplayMode(display.displayID) { pxW = mode.pixelWidth; pxH = mode.pixelHeight }
    var w = min(pxW, maxWidth)
    var h = Int((Double(w) * Double(pxH) / Double(pxW)).rounded())
    w -= w % 2; h -= h % 2

    do {
        try await capturer.start(display: display, width: w, height: h)
    } catch {
        fail("could not start screen capture: \(error.localizedDescription)")
    }
    emitJSON(["type": "info", "width": w, "height": h, "pointsWidth": Int(bounds.width), "pointsHeight": Int(bounds.height),
              "fps": fps, "bitrate": bitrate, "screenAccess": screenOK, "inputAccess": inputOK,
              "displays": content.displays.count, "virtual": virtualScreen != nil, "arrange": virtualScreen != nil ? arrange : "physical"])

    let input = Input(bounds: bounds)
    let inputQueue = DispatchQueue(label: "remoteos.input")
    Thread.detachNewThread {
        while let line = readLine(strippingNewline: true) {
            guard let d = line.data(using: .utf8), let m = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                  let t = m["t"] as? String else { continue }
            if t == "keyframe" { capturer.keyframe(); continue }
            guard inputOK || AXIsProcessTrusted() else { continue }
            let mods = Int(num(m["m"]))
            inputQueue.async {
                switch t {
                case "abs": input.moveAbs(x: num(m["x"]), y: num(m["y"]), mods: mods)
                case "rel": input.moveRel(dx: num(m["dx"]), dy: num(m["dy"]), mods: mods)
                case "btn": input.button(Int(num(m["b"])), isDown: num(m["d"]) != 0, mods: mods)
                case "scroll": input.scroll(dx: num(m["dx"]), dy: num(m["dy"]), mods: mods)
                case "key": input.key(Int(num(m["c"])), isDown: num(m["d"]) != 0, mods: mods)
                case "text": input.text(m["s"] as? String ?? "")
                case "release": input.releaseAll()
                default: break
                }
            }
        }
        inputQueue.sync { input.releaseAll() }
        cleanup()
        exit(0) // stdin closed: the host stopped us
    }
}

dispatchMain()
