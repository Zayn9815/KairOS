import AVFoundation
import CoreHaptics
import Foundation
import Observation
import UIKit

/// Distinct CoreHaptics (`CHHapticEngine`, `playsHapticsOnly = true`) + `SynthesizedAudioEngine`
/// + `AVSpeechSynthesizer` alert feedback engine.
///
/// Zero `AudioServicesPlaySystemSound` usage (LiveContainer/iOS silent-switch & route-drop safe).
@MainActor
@Observable
public final class AlertFeedbackEngine {
    public var hapticsEnabled: Bool = true
    public var audioEnabled: Bool = true {
        didSet {
            synthesizedAudioEngine?.audioEnabled = audioEnabled
        }
    }
    public var voiceReadoutsEnabled: Bool = false
    public var isMutedByRiskLockout: Bool = false

    private weak var audioCoordinator: AudioLifecycleCoordinator?
    private var synthesizedAudioEngine: SynthesizedAudioEngine?
    private nonisolated(unsafe) var hapticEngine: CHHapticEngine?
    private nonisolated(unsafe) var speechSynthesizer: AVSpeechSynthesizer?
    private nonisolated(unsafe) var delayedHapticTask: Task<Void, Never>?
    private var didAttemptHapticsInit = false

    public init(
        audioCoordinator: AudioLifecycleCoordinator? = nil,
        synthesizedAudioEngine: SynthesizedAudioEngine? = nil
    ) {
        self.audioCoordinator = audioCoordinator
        self.synthesizedAudioEngine = synthesizedAudioEngine
        self.synthesizedAudioEngine?.audioEnabled = audioEnabled
    }

    deinit {
        delayedHapticTask?.cancel()
        hapticEngine?.stop(completionHandler: nil)
        if speechSynthesizer?.isSpeaking == true {
            speechSynthesizer?.stopSpeaking(at: .immediate)
        }
    }

    public func attachAudioPipeline(
        coordinator: AudioLifecycleCoordinator,
        synthEngine: SynthesizedAudioEngine
    ) {
        self.audioCoordinator = coordinator
        self.synthesizedAudioEngine = synthEngine
        synthEngine.audioEnabled = audioEnabled
    }

    public func stop() {
        delayedHapticTask?.cancel()
        delayedHapticTask = nil
        synthesizedAudioEngine?.stop()
        hapticEngine?.stop(completionHandler: nil)
        if speechSynthesizer?.isSpeaking == true {
            speechSynthesizer?.stopSpeaking(at: .immediate)
        }
    }

    public func prepareHapticsIfSupported() {
        guard !didAttemptHapticsInit else { return }
        didAttemptHapticsInit = true
        guard CHHapticEngine.capabilitiesForHardware().supportsHaptics else { return }
        do {
            let engine = try CHHapticEngine()
            engine.playsHapticsOnly = true
            engine.isAutoShutdownEnabled = true
            engine.stoppedHandler = { [weak self] reason in
                let rawReason = reason.rawValue
                Task { @MainActor [weak self] in
                    CrashAndErrorLogger.shared.log(.info, category: "Haptics", "CHHapticEngine stopped (reason=\(rawReason))")
                    self?.hapticEngine = nil
                    self?.didAttemptHapticsInit = false
                }
            }
            engine.resetHandler = { [weak self] in
                Task { @MainActor [weak self] in
                    do {
                        try self?.hapticEngine?.start()
                    } catch {
                        self?.hapticEngine = nil
                        self?.didAttemptHapticsInit = false
                    }
                }
            }
            try engine.start()
            self.hapticEngine = engine
        } catch {
            self.hapticEngine = nil
            CrashAndErrorLogger.shared.log(.warning, category: "Haptics", "CHHapticEngine init skipped: \(error.localizedDescription)")
        }
    }

    // MARK: - v2 Signal & Scanner Cues

    public func triggerScanStarted() {
        guard !isMutedByRiskLockout else { return }
        if hapticsEnabled {
            let gen = UIImpactFeedbackGenerator(style: .rigid)
            gen.impactOccurred()
        }
        if audioEnabled {
            synthesizedAudioEngine?.startScannerLoop()
        }
    }

    public func triggerScanStopped() {
        synthesizedAudioEngine?.stopScannerLoop()
    }

    public func triggerLockedSignal(_ signal: LockedSignal) {
        synthesizedAudioEngine?.stopScannerLoop()
        guard !isMutedByRiskLockout else { return }
        switch signal.direction {
        case .call:
            if hapticsEnabled {
                let gen = UINotificationFeedbackGenerator()
                gen.notificationOccurred(.success)
                playCoreHapticsIfAvailable([
                    CHHapticEvent(
                        eventType: .hapticTransient,
                        parameters: [
                            CHHapticEventParameter(parameterID: .hapticIntensity, value: 0.7),
                            CHHapticEventParameter(parameterID: .hapticSharpness, value: 0.6),
                        ],
                        relativeTime: 0.0
                    ),
                    CHHapticEvent(
                        eventType: .hapticTransient,
                        parameters: [
                            CHHapticEventParameter(parameterID: .hapticIntensity, value: 1.0),
                            CHHapticEventParameter(parameterID: .hapticSharpness, value: 0.95),
                        ],
                        relativeTime: 0.12
                    ),
                ])
            }
            if audioEnabled {
                synthesizedAudioEngine?.play(.buyLock)
            }
        case .put:
            if hapticsEnabled {
                triggerDoubleMediumImpact()
                playCoreHapticsIfAvailable([
                    CHHapticEvent(
                        eventType: .hapticTransient,
                        parameters: [
                            CHHapticEventParameter(parameterID: .hapticIntensity, value: 0.85),
                            CHHapticEventParameter(parameterID: .hapticSharpness, value: 0.35),
                        ],
                        relativeTime: 0.0
                    ),
                    CHHapticEvent(
                        eventType: .hapticTransient,
                        parameters: [
                            CHHapticEventParameter(parameterID: .hapticIntensity, value: 0.75),
                            CHHapticEventParameter(parameterID: .hapticSharpness, value: 0.25),
                        ],
                        relativeTime: 0.115
                    ),
                ])
            }
            if audioEnabled {
                synthesizedAudioEngine?.play(.sellLock)
            }
        }
        if voiceReadoutsEnabled {
            let dirWord = signal.direction == .call ? "Call" : "Put"
            speak("\(dirWord) \(signal.displayName), \(signal.expiryHorizon.displayLabel)")
        }
    }

    public func triggerNoSignalFound() {
        synthesizedAudioEngine?.stopScannerLoop()
        guard !isMutedByRiskLockout else { return }
        if hapticsEnabled {
            let gen = UIImpactFeedbackGenerator(style: .light)
            gen.impactOccurred()
        }
        if audioEnabled {
            synthesizedAudioEngine?.play(.noSignal)
        }
    }

    @discardableResult
    public func triggerSafeMarginReached(signalID: String) -> Bool {
        guard !isMutedByRiskLockout else { return false }
        let didFireAudio = synthesizedAudioEngine?.playSafeMarginIfEligible(signalID: signalID) ?? false
        if didFireAudio && hapticsEnabled {
            let gen = UIImpactFeedbackGenerator(style: .soft)
            gen.impactOccurred()
        } else if synthesizedAudioEngine == nil && hapticsEnabled {
            let gen = UIImpactFeedbackGenerator(style: .soft)
            gen.impactOccurred()
        }
        return didFireAudio
    }

    public func previewAudioCue(_ cue: AudioCue) {
        if hapticsEnabled {
            switch cue {
            case .scannerLoop:
                UIImpactFeedbackGenerator(style: .rigid).impactOccurred()
            case .buyLock:
                UINotificationFeedbackGenerator().notificationOccurred(.success)
            case .sellLock:
                triggerDoubleMediumImpact()
            case .noSignal:
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
            case .safeMarginReached:
                UIImpactFeedbackGenerator(style: .soft).impactOccurred()
            }
        }
        synthesizedAudioEngine?.play(cue, forcePreview: true)
    }

    // MARK: - Legacy Compatibility Triggers (Zero AudioServicesPlaySystemSound)

    public func triggerArming(symbol: String, direction: TradeDirection) {
        guard !isMutedByRiskLockout else { return }
        if hapticsEnabled {
            playCoreHapticsIfAvailable([
                CHHapticEvent(
                    eventType: .hapticTransient,
                    parameters: [
                        CHHapticEventParameter(parameterID: .hapticIntensity, value: 0.4),
                        CHHapticEventParameter(parameterID: .hapticSharpness, value: 0.3),
                    ],
                    relativeTime: 0.0
                ),
            ])
        }
        if voiceReadoutsEnabled {
            speak("Arming \(direction.rawValue) on \(symbol)")
        }
    }

    public func triggerConfirmed(signal: SignalCandidate) {
        synthesizedAudioEngine?.stopScannerLoop()
        guard !isMutedByRiskLockout else { return }
        if hapticsEnabled {
            switch signal.direction {
            case .call:
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                playCoreHapticsIfAvailable([
                    CHHapticEvent(
                        eventType: .hapticTransient,
                        parameters: [
                            CHHapticEventParameter(parameterID: .hapticIntensity, value: 0.7),
                            CHHapticEventParameter(parameterID: .hapticSharpness, value: 0.6),
                        ],
                        relativeTime: 0.0
                    ),
                    CHHapticEvent(
                        eventType: .hapticTransient,
                        parameters: [
                            CHHapticEventParameter(parameterID: .hapticIntensity, value: 1.0),
                            CHHapticEventParameter(parameterID: .hapticSharpness, value: 0.95),
                        ],
                        relativeTime: 0.12
                    ),
                ])
            case .put:
                triggerDoubleMediumImpact()
                playCoreHapticsIfAvailable([
                    CHHapticEvent(
                        eventType: .hapticTransient,
                        parameters: [
                            CHHapticEventParameter(parameterID: .hapticIntensity, value: 1.0),
                            CHHapticEventParameter(parameterID: .hapticSharpness, value: 0.35),
                        ],
                        relativeTime: 0.0
                    ),
                    CHHapticEvent(
                        eventType: .hapticTransient,
                        parameters: [
                            CHHapticEventParameter(parameterID: .hapticIntensity, value: 0.6),
                            CHHapticEventParameter(parameterID: .hapticSharpness, value: 0.20),
                        ],
                        relativeTime: 0.115
                    ),
                ])
            }
        }
        if audioEnabled {
            synthesizedAudioEngine?.play(signal.direction == .call ? .buyLock : .sellLock)
        }
        if voiceReadoutsEnabled {
            let dirWord = signal.direction == .call ? "Call" : "Put"
            speak("\(dirWord) \(signal.displayName), \(signal.bucket.expiryHorizon.displayLabel)")
        }
    }

    public func triggerToxicOrHealthWarning(reason: String) {
        if hapticsEnabled {
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
            playCoreHapticsIfAvailable([
                CHHapticEvent(
                    eventType: .hapticContinuous,
                    parameters: [
                        CHHapticEventParameter(parameterID: .hapticIntensity, value: 0.5),
                        CHHapticEventParameter(parameterID: .hapticSharpness, value: 0.8),
                    ],
                    relativeTime: 0.0,
                    duration: 0.25
                ),
            ])
        }
        if voiceReadoutsEnabled && !isMutedByRiskLockout {
            speak("Warning: \(reason)")
        }
    }

    public func testSignature(_ kind: String) {
        let wasMuted = isMutedByRiskLockout
        isMutedByRiskLockout = false
        defer { isMutedByRiskLockout = wasMuted }

        switch kind {
        case "call":
            previewAudioCue(.buyLock)
        case "put":
            previewAudioCue(.sellLock)
        case "scanner":
            previewAudioCue(.scannerLoop)
        case "nosignal":
            previewAudioCue(.noSignal)
        case "safemargin":
            previewAudioCue(.safeMarginReached)
        default:
            triggerToxicOrHealthWarning(reason: "Toxic pair warning")
        }
    }

    // MARK: - Internal Helpers

    private func triggerDoubleMediumImpact() {
        let gen = UIImpactFeedbackGenerator(style: .medium)
        gen.prepare()
        gen.impactOccurred()
        delayedHapticTask?.cancel()
        delayedHapticTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 115_000_000)
            guard !Task.isCancelled else { return }
            let second = UIImpactFeedbackGenerator(style: .medium)
            second.impactOccurred()
        }
    }

    private func playCoreHapticsIfAvailable(_ events: [CHHapticEvent]) {
        if hapticEngine == nil && !didAttemptHapticsInit {
            prepareHapticsIfSupported()
        }
        guard let engine = hapticEngine else { return }
        do {
            try engine.start()
            let pattern = try CHHapticPattern(events: events, parameters: [])
            let player = try engine.makePlayer(with: pattern)
            try player.start(atTime: CHHapticTimeImmediate)
        } catch {
            CrashAndErrorLogger.shared.log(.warning, category: "Haptics", "CoreHaptics play skipped: \(error.localizedDescription)")
        }
    }

    private func speak(_ text: String) {
        guard audioCoordinator?.isSpeakerMutedForRouteDrop != true else { return }
        let synth: AVSpeechSynthesizer
        if let existing = speechSynthesizer {
            synth = existing
        } else {
            let created = AVSpeechSynthesizer()
            speechSynthesizer = created
            synth = created
        }
        if synth.isSpeaking {
            synth.stopSpeaking(at: .immediate)
        }
        let utterance = AVSpeechUtterance(string: text)
        utterance.rate = 0.54
        utterance.volume = 0.85
        synth.speak(utterance)
    }
}
