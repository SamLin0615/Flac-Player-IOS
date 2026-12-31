#if os(iOS)
import AVFAudio
import Foundation
import os

@MainActor
final class AudioSessionManager {
    static let shared = AudioSessionManager()
    private let work = DispatchQueue(label: "flac.audio-session", qos: .userInitiated)
    private final class SessionState: @unchecked Sendable {
        // Accessed only on work.
        var active = false
    }
    private let state = SessionState()
    private var idleTask: Task<Void, Never>?
    private var revision = 0
    private(set) var actualSampleRate: Double?
    private var requestedRate: Double?
    var diagnosticPosition: () -> Double = { 0 }

    func configure(for sampleRate: Double, activate: Bool) async throws {
        try Task.checkCancellation()
        if activate { cancelIdleDeactivation() }
        revision += 1
        let request = revision
        if requestedRate == sampleRate, actualSampleRate != nil {
            return
        }
        requestedRate = nil
        let position = diagnosticPosition()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            work.async {
                do {
                    let session = AVAudioSession.sharedInstance()
                    if session.category != .playback || session.mode != .default || !session.categoryOptions.isEmpty {
                        defer { Self.logSession("setCategory(.playback)", session: session, position: position) }
                        do { try session.setCategory(.playback, mode: .default, options: []) }
                        catch { throw PlaybackFailure("Could not configure the audio session.", underlying: error) }
                    }
                    if session.preferredSampleRate != sampleRate {
                        defer { Self.logSession("setPreferredSampleRate(\(sampleRate))", session: session, position: position) }
                        do { try session.setPreferredSampleRate(sampleRate) }
                        catch { Self.logFailure("Could not request the file sample rate", error: error) }
                    }
                    if session.preferredIOBufferDuration != 0.05 {
                        do { try session.setPreferredIOBufferDuration(0.05) }
                        catch { Self.logFailure("Could not request a 50 ms I/O buffer", error: error) }
                    }
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
        try Task.checkCancellation()
        guard request == revision else { throw CancellationError() }
        guard activate else { return }
        var attempt = 0
        let delays = [300, 1_000, 2_000]
        while true {
            do {
                let rate = try await activateSession()
                try Task.checkCancellation()
                guard request == revision else { throw CancellationError() }
                actualSampleRate = rate
                requestedRate = sampleRate
                return
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
                guard request == revision else { throw CancellationError() }
                guard attempt < delays.count, Self.isTransientActivationError(error) else {
                    throw PlaybackFailure("Could not activate the audio session.", underlying: error)
                }
                try await Task.sleep(for: .milliseconds(delays[attempt]))
                attempt += 1
                guard request == revision else { throw CancellationError() }
            }
        }
    }

    private func activateSession() async throws -> Double {
        try Task.checkCancellation()
        let position = diagnosticPosition()
        return try await withCheckedThrowingContinuation { continuation in
            work.async { [state] in
                let session = AVAudioSession.sharedInstance()
                do {
                    if !state.active {
                        defer { Self.logSession("setActive(true)", session: session, position: position) }
                        try session.setActive(true)
                        state.active = true
                    }
                    continuation.resume(returning: session.sampleRate)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private nonisolated static func isTransientActivationError(_ error: Error) -> Bool {
        let cause = error as NSError
        guard cause.domain == NSOSStatusErrorDomain else { return false }
        switch cause.code {
        case AVAudioSession.ErrorCode.cannotStartPlaying.rawValue,
             AVAudioSession.ErrorCode.cannotInterruptOthers.rawValue,
             AVAudioSession.ErrorCode.isBusy.rawValue,
             AVAudioSession.ErrorCode.cannotStartRecording.rawValue,
             AVAudioSession.ErrorCode.insufficientPriority.rawValue,
             AVAudioSession.ErrorCode.siriIsRecording.rawValue,
             AVAudioSession.ErrorCode.resourceNotAvailable.rawValue:
            return true
        default:
            return false
        }
    }

    func outputRouteChanged(from previous: AVAudioSessionRouteDescription?) -> Bool {
        guard let previous else { return false }
        func outputs(_ route: AVAudioSessionRouteDescription) -> [String] {
            route.outputs.map { "\($0.portType.rawValue):\($0.uid)" }.sorted()
        }
        return outputs(previous) != outputs(currentRoute(session()))
    }

    var presetRoute: (uid: String, name: String)? {
        let ports = currentRoute(session()).outputs.sorted {
            ($0.portType.rawValue, $0.uid) < ($1.portType.rawValue, $1.uid)
        }
        guard !ports.isEmpty else { return nil }
        return (ports.map { "\($0.portType.rawValue):\($0.uid)" }.joined(separator: "|"),
                ports.map(\.portName).joined(separator: ", "))
    }

    func deactivate() {
        cancelIdleDeactivation()
        revision += 1
        actualSampleRate = nil
        requestedRate = nil
        let position = diagnosticPosition()
        work.async { [state] in
            guard state.active else { return }
            let session = AVAudioSession.sharedInstance()
            defer { Self.logSession("setActive(false)", session: session, position: position) }
            do {
                try session.setActive(false, options: .notifyOthersOnDeactivation)
                state.active = false
            }
            catch {
                let failure = PlaybackFailure("Could not deactivate the audio session.", underlying: error)
                Self.logFailure(failure.reason, error: failure.cause)
            }
        }
    }

    func logNotification(_ name: String, detail: String = "") {
        AudioLog.activity("AVAudioSession notification \(name)")
        Self.logSession("AVAudioSession \(name)", session: session(), position: diagnosticPosition(), detail: detail)
    }

    func logPlaybackRoute(position: Double, event: String = "play-start output route", detail: String = "") -> Double {
        let session = session()
        let ports = currentRoute(session).outputs.map {
            "portType=\($0.portType.rawValue) portName=\($0.portName) channels=\($0.channels?.count ?? 0)"
        }.joined(separator: "; ")
        let latency = AudioLog.api("AVAudioSession.outputLatency") { session.outputLatency }
        let channels = AudioLog.api("AVAudioSession.outputNumberOfChannels") { session.outputNumberOfChannels }
        return Self.logSession(event, session: session, position: position,
                               detail: "outputLatency=\(latency) s outputChannels=\(channels) outputs=[\(ports)] \(detail)")
    }

    @discardableResult
    private nonisolated static func logSession(_ operation: String, session: AVAudioSession, position: Double, detail: String = "") -> Double {
        let rate = AudioLog.api("AVAudioSession.sampleRate") { session.sampleRate }
        let duration = AudioLog.api("AVAudioSession.ioBufferDuration") { session.ioBufferDuration }
        AudioLog.event(operation, position: position, detail: "sampleRate=\(rate) ioBufferDuration=\(duration) \(detail)")
        return duration
    }

    func pause() {
        revision += 1
        guard idleTask == nil else { return }
        idleTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(30)) } catch { return }
            self?.deactivate()
        }
    }

    private func cancelIdleDeactivation() {
        idleTask?.cancel()
        idleTask = nil
    }

    func interrupted() {
        revision += 1
        requestedRate = nil
        actualSampleRate = nil
        work.async { [state] in state.active = false }
    }

    func mediaServicesReset() {
        interrupted()
    }

    var output: (name: String, route: String, rate: Double?, bluetooth: Bool, airPlay: Bool, volumeAltered: Bool) {
        let session = session()
        let ports = currentRoute(session).outputs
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
        let rate = AudioLog.api("AVAudioSession.sampleRate") { session.sampleRate }
        return (names.isEmpty ? "No output" : names.joined(separator: ", "),
                kinds.joined(separator: ", "), actualSampleRate != nil && !ports.isEmpty && rate > 0 ? rate : nil,
                bluetooth, airPlay, AudioLog.api("AVAudioSession.outputVolume") { session.outputVolume } < 1)
    }

    private func session() -> AVAudioSession {
        AudioLog.api("AVAudioSession.sharedInstance") { AVAudioSession.sharedInstance() }
    }

    private func currentRoute(_ session: AVAudioSession) -> AVAudioSessionRouteDescription {
        AudioLog.api("AVAudioSession.currentRoute") { session.currentRoute }
    }

    private nonisolated static func logFailure(_ operation: String, error: Error) {
        let cause = error as NSError
        Logger(subsystem: "sam.flac-player", category: "AudioSession")
            .warning("\(operation, privacy: .public): \(cause.domain, privacy: .public) code \(cause.code, privacy: .public)")
    }
}
#endif
