import Foundation
import ScreenCaptureKit
import CoreImage
import CoreMedia
import ImageIO

/// Captures one display with ScreenCaptureKit and turns frames into JPEG, skipping work when the viewer is backed up.
final class RemoteScreenCapture: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private var stream: SCStream?
    private let queue = DispatchQueue(label: "mm.remote.capture", qos: .userInitiated)
    private let ci = CIContext(options: [.cacheIntermediates: false])
    private let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
    private let lock = NSLock()
    private var _quality = 0.6
    private var interval = 0.1

    var canSend: (@Sendable () -> Bool)?
    var onFrame: (@Sendable (Data) -> Void)?
    var onStopped: (@Sendable (String?) -> Void)?

    private var quality: Double { lock.lock(); defer { lock.unlock() }; return _quality }

    /// Adjust JPEG quality from how long the last send took: slow sends mean the link is the bottleneck.
    func noteSend(seconds: Double, bytes: Int) {
        lock.lock(); defer { lock.unlock() }
        if seconds > interval * 2 { _quality = max(0.3, _quality - 0.08) }
        else if seconds < interval * 0.5 { _quality = min(0.8, _quality + 0.02) }
    }

    /// `scale` is relative to the display's size in points (1.0 = one pixel per point).
    func start(displayID: CGDirectDisplayID, fps: Int, scale: Double, excludeWindowNumbers: [CGWindowID]) async throws {
        await stop()
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first(where: { $0.displayID == displayID }) ?? content.displays.first else {
            throw NSError(domain: "RemoteScreen", code: 1, userInfo: [NSLocalizedDescriptionKey: "No display to capture."])
        }
        let excluded = content.windows.filter { excludeWindowNumbers.contains($0.windowID) }
        let filter = SCContentFilter(display: display, excludingWindows: excluded)
        let cfg = SCStreamConfiguration()
        cfg.width = max(160, Int(Double(display.width) * scale) & ~1)
        cfg.height = max(90, Int(Double(display.height) * scale) & ~1)
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(1, fps)))
        cfg.queueDepth = 3
        cfg.pixelFormat = kCVPixelFormatType_32BGRA
        cfg.showsCursor = true
        reset(fps: fps)
        let s = SCStream(filter: filter, configuration: cfg, delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try await s.startCapture()
        stream = s
    }

    private func reset(fps: Int) {
        lock.lock(); defer { lock.unlock() }
        interval = 1.0 / Double(max(1, fps)); _quality = 0.6
    }

    func stop() async {
        guard let s = stream else { return }
        stream = nil
        try? await s.stopCapture()
    }

    // MARK: SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sb.isValid, canSend?() == true else { return }
        // Only fully rendered frames (not idle / blank markers).
        if let arr = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
           let raw = arr.first?[.status] as? Int, SCFrameStatus(rawValue: raw) != .complete { return }
        guard let px = CMSampleBufferGetImageBuffer(sb) else { return }
        let image = CIImage(cvPixelBuffer: px)
        let opts: [CIImageRepresentationOption: Any] = [
            CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): quality,
        ]
        guard let data = ci.jpegRepresentation(of: image, colorSpace: srgb, options: opts) else { return }
        onFrame?(data)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        self.stream = nil
        onStopped?(error.localizedDescription)
    }
}
