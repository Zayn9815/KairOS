import AVFoundation
import AVKit
import CoreMedia
import CoreVideo
import Foundation
import Observation
import UIKit

/// Crash-proof, window-deferred, app-lifetime `@MainActor` Floating PiP HUD coordinator.
///
/// iOS 26 & LiveContainer Safety Guarantees:
/// - NEVER constructs `UIView`, `AVSampleBufferDisplayLayer`, or `AVPictureInPictureController`
///   inside `KairosApp.init()` before `UIWindowScene` exists!
/// - Initializes lazily inside `attachDisplayLayer(to:)` once a real window-backed `UIView` is mounted.
/// - ZERO private KVC calls (removed `controlsStyle` which can crash on iOS 26).
/// - Enqueues an initial 480×270 frame before starting PiP and strictly verifies
///   `isPictureInPicturePossible` before calling `startPictureInPicture()`.
/// - Holds `AVSampleBufferDisplayLayer`, `AVPictureInPictureController`, and `ContentSource`
///   strongly for the rest of the app lifetime (never nils `contentSource` or destroys layer).
@MainActor
@Observable
public final class PiPHUDCoordinator: NSObject, PiPHUDCoordinating {
    public private(set) var isPiPActive: Bool = false
    public private(set) var isPiPSupported: Bool = false
    public private(set) var isPiPPossible: Bool = false
    public private(set) var statusMessage: String = "PiP Ready"

    private weak var hostView: UIView?
    private var displayLayer: AVSampleBufferDisplayLayer?
    private var pipController: AVPictureInPictureController?
    private var contentSource: AVPictureInPictureController.ContentSource?
    private nonisolated(unsafe) var possibleObservation: NSKeyValueObservation?
    private var pixelBufferPool: CVPixelBufferPool?
    private nonisolated(unsafe) var heartbeatTask: Task<Void, Never>?
    private nonisolated(unsafe) var primeTask: Task<Void, Never>?
    private var currentModel: HUDRenderModel?
    private var currentThermalState: ProcessInfo.ThermalState = ProcessInfo.processInfo.thermalState
    private let audioCoordinator: AudioLifecycleCoordinator
    private var isPipelineCreated = false

    public init(audioCoordinator: AudioLifecycleCoordinator) {
        self.audioCoordinator = audioCoordinator
        super.init()
    }

    deinit {
        primeTask?.cancel()
        heartbeatTask?.cancel()
        possibleObservation?.invalidate()
    }

    public func stop() {
        primeTask?.cancel()
        primeTask = nil
        heartbeatTask?.cancel()
        heartbeatTask = nil
        possibleObservation?.invalidate()
        possibleObservation = nil
        stopPiPWithoutDestroyingLayer()
    }

    /// Called strictly from `UIViewRepresentable.makeUIView` once UIKit mounts the hidden host view.
    /// Does NOT allocate `AVSampleBufferDisplayLayer` or `AVPictureInPictureController` until
    /// the user explicitly taps "Start PiP", keeping Quotex `WKWebView` 100% isolated from AVKit.
    public func attachDisplayLayer(to hostView: UIView) {
        self.hostView = hostView
        if let layer = displayLayer {
            if layer.superlayer !== hostView.layer {
                layer.removeFromSuperlayer()
                hostView.layer.addSublayer(layer)
            }
            if !hostView.bounds.isEmpty {
                layer.frame = hostView.bounds
            }
        }
    }

    private func ensurePiPPipelineAttachedOnWindow() -> Bool {
        guard let hostView else {
            statusMessage = "PiP host view not mounted yet"
            return false
        }
        guard hostView.window != nil else {
            statusMessage = "PiP waiting for active window"
            return false
        }
        if !isPipelineCreated {
            isPiPSupported = AVPictureInPictureController.isPictureInPictureSupported()
            guard isPiPSupported else {
                CrashAndErrorLogger.shared.log(.warning, category: "PiP", "AVPictureInPictureController.isPictureInPictureSupported() == false")
                return false
            }

            let layer = AVSampleBufferDisplayLayer()
            layer.frame = hostView.bounds.isEmpty ? CGRect(x: 0, y: 0, width: 48, height: 27) : hostView.bounds
            layer.videoGravity = .resizeAspect
            hostView.layer.addSublayer(layer)
            self.displayLayer = layer

            setupPixelBufferPool()
            setupPiPControllerIfSupported(layer: layer)

            guard self.displayLayer != nil, self.pixelBufferPool != nil, self.pipController != nil else {
                layer.removeFromSuperlayer()
                self.displayLayer = nil
                self.pixelBufferPool = nil
                self.contentSource = nil
                self.pipController = nil
                CrashAndErrorLogger.shared.log(.warning, category: "PiP", "PiP pipeline creation incomplete; will retry on next request")
                return false
            }

            isPipelineCreated = true
            let initialModel = currentModel ?? Self.defaultStandbyModel()
            enqueueFrame(for: initialModel)
            CrashAndErrorLogger.shared.log(.info, category: "PiP", "PiP pipeline initialized cleanly on live UIWindow")
        }
        return isPiPSupported && pipController != nil
    }

    public func startPiPIfReady() {
        guard currentThermalState != .critical else {
            statusMessage = "PiP paused (Thermal Critical)"
            return
        }

        primeTask?.cancel()
        primeTask = nil
        audioCoordinator.activateForPiP()

        guard ensurePiPPipelineAttachedOnWindow() else {
            if !isPiPSupported {
                statusMessage = "PiP unsupported in LiveContainer — use Split-Deck"
            }
            audioCoordinator.deactivateForForegroundOrPiPOff()
            return
        }

        enqueueFrame(for: currentModel ?? Self.defaultStandbyModel())

        guard let controller = pipController else {
            statusMessage = "PiP controller unavailable"
            audioCoordinator.deactivateForForegroundOrPiPOff()
            return
        }

        if controller.isPictureInPictureActive {
            isPiPActive = true
            statusMessage = "PiP Active"
            return
        }

        // Wait briefly if isPictureInPicturePossible hasn't flipped true immediately after priming
        if controller.isPictureInPicturePossible {
            controller.startPictureInPicture()
            statusMessage = "Starting PiP..."
            CrashAndErrorLogger.shared.log(.info, category: "PiP", "startPictureInPicture() invoked")
        } else {
            statusMessage = "Priming PiP stream..."
            primeTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 450_000_000)
                guard !Task.isCancelled, let self, let ctrl = self.pipController else { return }
                self.enqueueFrame(for: self.currentModel ?? Self.defaultStandbyModel())
                if ctrl.isPictureInPicturePossible && !ctrl.isPictureInPictureActive {
                    ctrl.startPictureInPicture()
                    self.statusMessage = "Starting PiP..."
                    CrashAndErrorLogger.shared.log(.info, category: "PiP", "startPictureInPicture() invoked after prime")
                } else {
                    self.statusMessage = "PiP blocked by LiveContainer/iOS — use Split-Deck"
                    self.audioCoordinator.deactivateForForegroundOrPiPOff()
                    CrashAndErrorLogger.shared.log(.warning, category: "PiP", "isPictureInPicturePossible remained false; PiP requires LiveContainer PiP entitlement or active background audio")
                }
            }
        }
    }

    public func stopPiPWithoutDestroyingLayer() {
        primeTask?.cancel()
        primeTask = nil
        if let controller = pipController, controller.isPictureInPictureActive {
            controller.stopPictureInPicture()
        }
        heartbeatTask?.cancel()
        heartbeatTask = nil
        isPiPActive = false
        audioCoordinator.deactivateForForegroundOrPiPOff()
        statusMessage = "PiP Standby"
    }

    public func updateModel(_ model: HUDRenderModel) {
        self.currentModel = model
        if isPiPActive || (pipController?.isPictureInPictureActive ?? false) {
            enqueueFrame(for: model)
            reschedulePumpTask()
        }
    }

    public func applyThermalTier(_ state: ProcessInfo.ThermalState) {
        self.currentThermalState = state
        if state == .critical {
            stopPiPWithoutDestroyingLayer()
            statusMessage = "PiP halted (Thermal Critical)"
        } else if isPiPActive {
            reschedulePumpTask()
        }
    }

    // MARK: - Internal Setup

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

    private func setupPiPControllerIfSupported(layer: AVSampleBufferDisplayLayer) {
        guard AVPictureInPictureController.isPictureInPictureSupported() else { return }
        let source = AVPictureInPictureController.ContentSource(
            sampleBufferDisplayLayer: layer,
            playbackDelegate: self
        )
        let controller = AVPictureInPictureController(contentSource: source)
        controller.delegate = self
        controller.canStartPictureInPictureAutomaticallyFromInline = false

        self.possibleObservation = controller.observe(\.isPictureInPicturePossible, options: [.initial, .new]) { [weak self] _, change in
            let possible = change.newValue ?? false
            Task { @MainActor [weak self] in
                self?.isPiPPossible = possible
            }
        }

        // Hold strongly for the full app lifetime (prevents iOS 26 restore crashes)
        self.contentSource = source
        self.pipController = controller
    }

    private func reschedulePumpTask() {
        heartbeatTask?.cancel()
        heartbeatTask = nil
        guard isPiPActive else { return }

        let hasActiveCountdown: Bool = {
            guard let model = currentModel else { return false }
            switch model.armingState {
            case .arming, .confirmed, .lockedSignal:
                return true
            default:
                return false
            }
        }()

        let intervalSec: TimeInterval = (currentThermalState == .serious) ? 20.0 : (hasActiveCountdown ? 1.0 : 20.0)
        let intervalNs = UInt64(intervalSec * 1_000_000_000)
        heartbeatTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: intervalNs)
                guard !Task.isCancelled, let self, self.isPiPActive else { break }
                if let model = self.currentModel {
                    self.enqueueFrame(for: model)
                }
            }
        }
    }

    private func enqueueFrame(for model: HUDRenderModel) {
        guard let layer = displayLayer, let pool = pixelBufferPool else { return }
        var pixelBufferOut: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pixelBufferOut) == kCVReturnSuccess,
              let pixelBuffer = pixelBufferOut
        else {
            return
        }

        let palette = KairOSThemeManager.shared.currentPalette
        HUDGraphicsRenderer.render(model: model, palette: palette, into: pixelBuffer)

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

        if layer.sampleBufferRenderer.status == .failed {
            layer.sampleBufferRenderer.flush()
        }
        layer.sampleBufferRenderer.enqueue(sampleBuffer)
    }

    private static func defaultStandbyModel() -> HUDRenderModel {
        HUDRenderModel(
            accountIsDemo: true,
            connectionIsLive: false,
            healthState: .healthy,
            scanMode: .focus,
            scanningSummaryLabel: "Now scanning: Active Chart",
            activeSymbol: "—",
            activeTickSource: .sniffer,
            armingState: .scanning,
            riskState: .active(recommendedStakeFraction: 0),
            countdownSeconds: nil,
            expiryMismatchWarning: false
        )
    }
}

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
            CrashAndErrorLogger.shared.log(.info, category: "PiP", "PiP started successfully")
            if let model = self?.currentModel {
                self?.enqueueFrame(for: model)
            }
            self?.reschedulePumpTask()
        }
    }

    public nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        failedToStartPictureInPictureWithError error: Error
    ) {
        let msg = error.localizedDescription
        Task { @MainActor [weak self] in
            self?.primeTask?.cancel()
            self?.primeTask = nil
            self?.isPiPActive = false
            self?.statusMessage = "PiP failed: \(msg)"
            self?.audioCoordinator.deactivateForForegroundOrPiPOff()
            CrashAndErrorLogger.shared.log(.error, category: "PiP", "failedToStartPictureInPicture: \(msg)")
        }
    }

    public nonisolated func pictureInPictureControllerDidStopPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        Task { @MainActor [weak self] in
            self?.primeTask?.cancel()
            self?.primeTask = nil
            self?.isPiPActive = false
            self?.heartbeatTask?.cancel()
            self?.heartbeatTask = nil
            self?.audioCoordinator.deactivateForForegroundOrPiPOff()
            self?.statusMessage = "PiP Standby"
            CrashAndErrorLogger.shared.log(.info, category: "PiP", "PiP stopped cleanly")
        }
    }
}
