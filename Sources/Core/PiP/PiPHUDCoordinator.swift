import AVFoundation
import AVKit
import CoreMedia
import CoreVideo
import Foundation
import Observation
import UIKit

/// App-lifetime `@MainActor` Floating PiP HUD coordinator.
///
/// iOS 26 Stability Invariants:
/// - Holds `AVSampleBufferDisplayLayer`, `AVPictureInPictureController`, and
///   `AVPictureInPictureController.ContentSource` strongly for the entire app lifetime.
/// - NEVER sets `contentSource = nil` or destroys the layer on stop or restore (prevents
///   iOS 26 `SEGV_ACCERR` restore crashes).
/// - Uses an IOSurface-backed `CVPixelBufferPool` at `480 x 270` (strict 16:9).
/// - Pumps at 0 Hz event-driven (+ 20s heartbeat) while idle and 1 Hz only during active countdowns.
/// - Force-stops PiP & audio cleanly when thermal state reaches `.critical`.
@MainActor
@Observable
public final class PiPHUDCoordinator: NSObject, PiPHUDCoordinating {
    public private(set) var isPiPActive: Bool = false
    public private(set) var isPiPSupported: Bool = AVPictureInPictureController.isPictureInPictureSupported()
    public private(set) var statusMessage: String = "PiP Standby"

    public let hostContainerView: UIView
    private let displayLayer: AVSampleBufferDisplayLayer
    private var pipController: AVPictureInPictureController?
    private var contentSource: AVPictureInPictureController.ContentSource?
    private var pixelBufferPool: CVPixelBufferPool?
    private var heartbeatTimer: Timer?
    private var currentModel: HUDRenderModel?
    private var currentThermalState: ProcessInfo.ThermalState = ProcessInfo.processInfo.thermalState
    private let audioCoordinator: AudioLifecycleCoordinator

    public init(audioCoordinator: AudioLifecycleCoordinator) {
        self.audioCoordinator = audioCoordinator
        self.hostContainerView = UIView(frame: CGRect(x: 0, y: 0, width: 48, height: 27))
        self.hostContainerView.isUserInteractionEnabled = false
        self.hostContainerView.alpha = 0.01

        let layer = AVSampleBufferDisplayLayer()
        layer.frame = CGRect(x: 0, y: 0, width: 48, height: 27)
        layer.videoGravity = .resizeAspect
        self.displayLayer = layer
        self.hostContainerView.layer.addSublayer(layer)

        super.init()

        setupPixelBufferPool()
        setupPiPControllerIfSupported()
    }

    public func startPiPIfReady() {
        guard isPiPSupported else {
            statusMessage = "PiP unsupported on this device"
            return
        }
        guard currentThermalState != .critical else {
            statusMessage = "PiP disabled under Critical thermal state"
            return
        }

        audioCoordinator.activateForPiP()
        if let model = currentModel {
            enqueueFrame(for: model)
        }
        if let controller = pipController, !controller.isPictureInPictureActive {
            controller.startPictureInPicture()
        }
        reschedulePumpTimer()
    }

    /// Stops PiP cleanly WITHOUT destroying the display layer or nilling `contentSource`.
    public func stopPiPWithoutDestroyingLayer() {
        if let controller = pipController, controller.isPictureInPictureActive {
            controller.stopPictureInPicture()
        }
        heartbeatTimer?.invalidate()
        heartbeatTimer = nil
        isPiPActive = false
        audioCoordinator.deactivateForForegroundOrPiPOff()
        statusMessage = "PiP Stopped"
    }

    public func updateModel(_ model: HUDRenderModel) {
        self.currentModel = model
        if isPiPActive || (pipController?.isPictureInPictureActive ?? false) {
            enqueueFrame(for: model)
            reschedulePumpTimer()
        }
    }

    public func applyThermalTier(_ state: ProcessInfo.ThermalState) {
        self.currentThermalState = state
        if state == .critical {
            stopPiPWithoutDestroyingLayer()
            statusMessage = "PiP halted (Thermal Critical)"
        } else if isPiPActive {
            reschedulePumpTimer()
        }
    }

    // MARK: - Setup

    private func setupPixelBufferPool() {
        let poolAttrs: [String: Any] = [
            kCVPixelBufferPoolMinimumBufferCountKey as String: 3,
        ]
        let pixelAttrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: HUDGraphicsRenderer.width,
            kCVPixelBufferHeightKey as String: HUDGraphicsRenderer.height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
        ]
        var pool: CVPixelBufferPool?
        CVPixelBufferPoolCreate(kCFAllocatorDefault, poolAttrs as CFDictionary, pixelAttrs as CFDictionary, &pool)
        self.pixelBufferPool = pool
    }

    private func setupPiPControllerIfSupported() {
        guard AVPictureInPictureController.isPictureInPictureSupported() else { return }
        let source = AVPictureInPictureController.ContentSource(
            sampleBufferDisplayLayer: displayLayer,
            playbackDelegate: self
        )
        let controller = AVPictureInPictureController(contentSource: source)
        controller.delegate = self
        controller.canStartPictureInPictureAutomaticallyFromInline = true

        // Guarded KVC hides play/pause chrome for a clean telemetry HUD window
        let selector = NSSelectorFromString("setControlsStyle:")
        if controller.responds(to: selector) {
            controller.setValue(1, forKey: "controlsStyle")
        }

        // Hold both strongly forever to prevent iOS 26 restore crashes
        self.contentSource = source
        self.pipController = controller
    }

    private func reschedulePumpTimer() {
        heartbeatTimer?.invalidate()
        heartbeatTimer = nil
        guard isPiPActive else { return }

        let hasActiveCountdown: Bool = {
            guard let model = currentModel else { return false }
            if case .arming = model.armingState { return true }
            if case .confirmed = model.armingState { return true }
            return false
        }()

        // Thermal .serious forces 0 Hz event-only; otherwise 1 Hz during countdown, 20s heartbeat idle
        let interval: TimeInterval
        if currentThermalState == .serious {
            interval = 20.0
        } else {
            interval = hasActiveCountdown ? 1.0 : 20.0
        }

        heartbeatTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let model = self.currentModel else { return }
                self.enqueueFrame(for: model)
            }
        }
    }

    private func enqueueFrame(for model: HUDRenderModel) {
        guard let pool = pixelBufferPool else { return }
        var pixelBufferOut: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pixelBufferOut) == kCVReturnSuccess,
              let pixelBuffer = pixelBufferOut
        else {
            return
        }

        HUDGraphicsRenderer.render(model: model, into: pixelBuffer)

        var formatDesc: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescriptionOut: &formatDesc
        ) == noErr, let format = formatDesc else {
            return
        }

        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 1),
            presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
            decodeTimeStamp: .invalid
        )

        var sampleBufferOut: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescription: format,
            sampleTiming: &timing,
            sampleBufferOut: &sampleBufferOut
        ) == noErr, let sampleBuffer = sampleBufferOut else {
            return
        }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: true) as? [NSMutableDictionary],
           let first = attachments.first
        {
            first[kCMSampleAttachmentKey_DisplayImmediately as String] = true
        }

        if displayLayer.sampleBufferRenderer.status == .failed {
            displayLayer.sampleBufferRenderer.flush()
        }
        displayLayer.sampleBufferRenderer.enqueue(sampleBuffer)
    }
}

// MARK: - AVPictureInPictureControllerDelegate & SampleBufferPlaybackDelegate

extension PiPHUDCoordinator: AVPictureInPictureControllerDelegate, AVPictureInPictureSampleBufferPlaybackDelegate {
    public nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        setPlaying playing: Bool
    ) {}

    public nonisolated func pictureInPictureControllerTimeRangeForPlayback(
        _ pictureInPictureController: AVPictureInPictureController
    ) -> CMTimeRange {
        CMTimeRange(start: .negativeInfinity, duration: .positiveInfinity)
    }

    public nonisolated func pictureInPictureControllerIsPlaybackPaused(
        _ pictureInPictureController: AVPictureInPictureController
    ) -> Bool {
        false
    }

    public nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        didTransitionToRenderSize newRenderSize: CMVideoDimensions
    ) {}

    public nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        skipByInterval skipInterval: CMTime,
        completion completionHandler: @escaping () -> Void
    ) {
        completionHandler()
    }

    public nonisolated func pictureInPictureControllerDidStartPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        Task { @MainActor [weak self] in
            self?.isPiPActive = true
            self?.statusMessage = "PiP Active"
            if let model = self?.currentModel {
                self?.enqueueFrame(for: model)
            }
            self?.reschedulePumpTimer()
        }
    }

    public nonisolated func pictureInPictureControllerDidStopPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        Task { @MainActor [weak self] in
            self?.isPiPActive = false
            self?.heartbeatTimer?.invalidate()
            self?.heartbeatTimer = nil
            self?.audioCoordinator.deactivateForForegroundOrPiPOff()
            self?.statusMessage = "PiP Standby"
        }
    }
}
