#if os(iOS)
import AVFAudio
import Foundation
import os

@MainActor
final class AudioSessionManager {
    static let shared = AudioSessionManager()
    private let work = DispatchQueue(label: "flac.audio-session", qos: .userInitiated)
    private var revision = 0
    private(set) var actualSampleRate: Double?

    func configure(for sampleRate: Double, activate: Bool) async throws {
        try Task.checkCancellation()
        revision += 1
        let request = revision
        let rate: Double? = try await withCheckedThrowingContinuation { continuation in
            work.async {
                do {
                    let session = AVAudioSession.sharedInstance()
                    if session.category != .playback || session.mode != .default || !session.categoryOptions.isEmpty {
                        do { try session.setCategory(.playback, mode: .default, options: []) }
                        catch { throw PlaybackFailure("Could not configure the audio session.", underlying: error) }
                    }
                    do { try session.setPreferredSampleRate(sampleRate) }
                    catch { Self.logFailure("Could not request the file sample rate", error: error) }
                    if activate {
                        do { try session.setActive(true) }
                        catch { throw PlaybackFailure("Could not activate the audio session.", underlying: error) }
                    }
                    continuation.resume(returning: activate ? session.sampleRate : nil)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
        try Task.checkCancellation()
        if request == revision, let rate { actualSampleRate = rate }
    }

    func deactivate() {
        revision += 1
        actualSampleRate = nil
        work.async {
            do { try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation) }
            catch {
                let failure = PlaybackFailure("Could not deactivate the audio session.", underlying: error)
                Self.logFailure(failure.reason, error: failure.cause)
            }
        }
    }

    func mediaServicesReset() {
        revision += 1
        actualSampleRate = nil
    }

    var output: (name: String, route: String, rate: Double?, bluetooth: Bool, airPlay: Bool, volumeAltered: Bool) {
        let session = AVAudioSession.sharedInstance()
        let ports = session.currentRoute.outputs
        let names = ports.map(\.portName)
        let kinds = ports.map { port -> String in
            switch port.portType {
            case .bluetoothA2DP: return "Bluetooth A2DP"
            case .bluetoothLE: return "Bluetooth LE"
            case .bluetoothHFP: return "Bluetooth Hands-Free"
            case .airPlay: return "AirPlay"
            case .usbAudio: return "USB audio"
            case .headphones: return "Wired headphones"
            case .builtInSpeaker: return "Built-in speaker"
            case .builtInReceiver: return "Built-in receiver"
            default: return port.portType.rawValue
            }
        }
        let bluetooth = ports.contains { [.bluetoothA2DP, .bluetoothLE, .bluetoothHFP].contains($0.portType) }
        let airPlay = ports.contains { $0.portType == .airPlay }
        let rate = session.sampleRate
        return (names.isEmpty ? "No output" : names.joined(separator: ", "),
                kinds.joined(separator: ", "), actualSampleRate != nil && !ports.isEmpty && rate > 0 ? rate : nil,
                bluetooth, airPlay, session.outputVolume < 1)
    }

    private nonisolated static func logFailure(_ operation: String, error: Error) {
        let cause = error as NSError
        Logger(subsystem: "sam.flac-player", category: "AudioSession")
            .warning("\(operation, privacy: .public): \(cause.domain, privacy: .public) code \(cause.code, privacy: .public)")
    }
}
#endif
