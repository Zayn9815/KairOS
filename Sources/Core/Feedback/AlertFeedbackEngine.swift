import AudioToolbox
import AVFoundation
import CoreHaptics
import Foundation
import Observation

/// Distinct CoreHaptics (`CHHapticEngine`) + `AVSpeechSynthesizer` alert feedback engine.
///
/// Tactile Signatures:
/// - **CALL**: Ascending double tap (0.7/0.6 -> 1.0/0.95 at +0.12s)
/// - **PUT**: Descending heavy double thud (1.0/0.35 -> 0.6/0.20 at +0.14s)
/// - **TOXIC / Crowd / Health Warning**: 0.25s continuous buzz (0.5 / 0.8)
/// - **ARMING**: Soft single tap (0.4 / 0.3)
/// Gracefully falls back to `AudioServicesPlaySystemSound` when hardware haptics are unavailable.
@MainActor
@Observable
public final class AlertFeedbackEngine {
    public var hapticsEnabled: Bool = true
    public var voiceReadoutsEnabled: Bool = false
    public var isMutedByRiskLockout: Bool = false

    private var hapticEngine: CHHapticEngine?
    private let speechSynthesizer = AVSpeechSynthesizer()

    public init() {
        prepareHapticsIfSupported()
    }

    public func prepareHapticsIfSupported() {
        guard CHHapticEngine.capabilitiesForHardware().supportsHaptics else { return }
        do {
            let engine = try CHHapticEngine()
            engine.isAutoShutdownEnabled = true
            engine.resetHandler = { [weak self] in
                Task { @MainActor [weak self] in
                    try? self?.hapticEngine?.start()
                }
            }
            try engine.start()
            self.hapticEngine = engine
        } catch {
            self.hapticEngine = nil
        }
    }

    public func triggerArming(symbol: String, direction: TradeDirection) {
        guard !isMutedByRiskLockout else { return }
        if hapticsEnabled {
            playHapticEvents([
                CHHapticEvent(
                    eventType: .hapticTransient,
                    parameters: [
                        CHHapticEventParameter(parameterID: .hapticIntensity, value: 0.4),
                        CHHapticEventParameter(parameterID: .hapticSharpness, value: 0.3),
                    ],
                    relativeTime: 0.0
                ),
            ], fallbackSound: 1519)
        }
        if voiceReadoutsEnabled {
            speak("Arming \(direction.rawValue) on \(symbol)")
        }
    }

    public func triggerConfirmed(signal: SignalCandidate) {
        guard !isMutedByRiskLockout else { return }
        if hapticsEnabled {
            switch signal.direction {
            case .call:
                playHapticEvents([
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
                ], fallbackSound: 1520)
            case .put:
                playHapticEvents([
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
                        relativeTime: 0.14
                    ),
                ], fallbackSound: 1521)
            }
        }
        if voiceReadoutsEnabled {
            let dirWord = signal.direction == .call ? "Call" : "Put"
            speak("\(dirWord) \(signal.displayName), \(signal.bucket.expiryHorizon.displayLabel)")
        }
    }

    public func triggerToxicOrHealthWarning(reason: String) {
        if hapticsEnabled {
            playHapticEvents([
                CHHapticEvent(
                    eventType: .hapticContinuous,
                    parameters: [
                        CHHapticEventParameter(parameterID: .hapticIntensity, value: 0.5),
                        CHHapticEventParameter(parameterID: .hapticSharpness, value: 0.8),
                    ],
                    relativeTime: 0.0,
                    duration: 0.25
                ),
            ], fallbackSound: 1521)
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
            playHapticEvents([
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
            ], fallbackSound: 1520)
        case "put":
            playHapticEvents([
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
                    relativeTime: 0.14
                ),
            ], fallbackSound: 1521)
        default:
            triggerToxicOrHealthWarning(reason: "Toxic pair warning")
        }
    }

    private func playHapticEvents(_ events: [CHHapticEvent], fallbackSound: SystemSoundID) {
        guard let engine = hapticEngine else {
            AudioServicesPlaySystemSound(fallbackSound)
            return
        }
        do {
            try engine.start()
            let pattern = try CHHapticPattern(events: events, parameters: [])
            let player = try engine.makePlayer(withPattern: pattern)
            try player.start(atTime: CHHapticTimeImmediate)
        } catch {
            AudioServicesPlaySystemSound(fallbackSound)
        }
    }

    private func speak(_ text: String) {
        if speechSynthesizer.isSpeaking {
            speechSynthesizer.stopSpeaking(at: .immediate)
        }
        let utterance = AVSpeechUtterance(string: text)
        utterance.rate = 0.54
        utterance.volume = 0.85
        speechSynthesizer.speak(utterance)
    }
}
