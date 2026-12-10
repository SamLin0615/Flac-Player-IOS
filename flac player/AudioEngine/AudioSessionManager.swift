#if os(iOS)
import AVFAudio
import Foundation
import os

class AudioSessionManager {
    static let shared = AudioSessionManager()
    private let session = AVAudioSession.sharedInstance()
    private let logger = Logger(subsystem: "sam.flac-player", category: "AudioSession")
    private var categoryConfigured = false
    private(set) var actualSampleRate: Double?

    func configure(for sampleRate: Double, activate: Bool = true) throws {
        if !categoryConfigured {
            do {
                try session.setCategory(.playback, mode: .default, options: [])
            } catch {
                throw PlaybackFailure("Could not configure the audio session.", underlying: error)
            }
            categoryConfigured = true
        }
        do {
            try session.setPreferredSampleRate(sampleRate)
        } catch {
            let error = error as NSError
            logger.warning("Could not request \(sampleRate, privacy: .public) Hz: \(error.domain, privacy: .public) code \(error.code, privacy: .public) — \(error.localizedDescription, privacy: .public)")
        }
        if activate {
            do {
                try session.setActive(true)
            } catch {
                throw PlaybackFailure("Could not activate the audio session.", underlying: error)
            }
            actualSampleRate = session.sampleRate
        }
    }

    func deactivate() {
        do {
            try session.setActive(false, options: .notifyOthersOnDeactivation)
            actualSampleRate = nil
        } catch {
            let error = error as NSError
            logger.warning("Could not deactivate audio session: \(error.domain, privacy: .public) code \(error.code, privacy: .public) — \(error.localizedDescription, privacy: .public)")
        }
    }

    func mediaServicesReset() {
        categoryConfigured = false
        actualSampleRate = nil
    }
}
#endif
