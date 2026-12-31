import CoreGraphics
import MediaPlayer
#if os(macOS)
import AppKit
#else
import UIKit
#endif

@MainActor
final class NowPlayingManager {
    static let shared = NowPlayingManager()
    private let infoCenter = AudioLog.api("MPNowPlayingInfoCenter.default") { MPNowPlayingInfoCenter.default() }
    private let remote = AudioLog.api("MPRemoteCommandCenter.shared") { MPRemoteCommandCenter.shared() }

    private var nowPlayingInfo: [String: Any]? {
        get { AudioLog.api("MPNowPlayingInfoCenter.nowPlayingInfo.get") { infoCenter.nowPlayingInfo } }
        set { AudioLog.api("MPNowPlayingInfoCenter.nowPlayingInfo.set") { infoCenter.nowPlayingInfo = newValue } }
    }

    private init() {
        configureRemoteCommands()
    }

    func setNowPlaying(song: Song, elapsed: TimeInterval, isPlaying: Bool, queueIndex: Int, queueCount: Int) {
        #if os(iOS) && DEBUG
        guard !AudioABTest.nowPlayingUpdates.disabled else { return }
        #endif
        let info: [String: Any] = [
            MPMediaItemPropertyTitle: song.title,
            MPMediaItemPropertyArtist: song.artist,
            MPMediaItemPropertyAlbumTitle: song.album,
            MPMediaItemPropertyPlaybackDuration: song.duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: elapsed,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? 1.0 : 0.0,
            MPNowPlayingInfoPropertyPlaybackQueueIndex: queueIndex,
            MPNowPlayingInfoPropertyPlaybackQueueCount: queueCount
        ]
        nowPlayingInfo = info
        #if os(macOS)
        infoCenter.playbackState = isPlaying ? .playing : .paused
        #endif
    }

    func setArtwork(_ artwork: CGImage) {
        #if os(iOS) && DEBUG
        guard !AudioABTest.nowPlayingUpdates.disabled else { return }
        #endif
        guard var info = nowPlayingInfo else { return }
        let size = CGSize(width: artwork.width, height: artwork.height)
        #if os(macOS)
        let image = NSImage(cgImage: artwork, size: size)
        #else
        let image = UIImage(cgImage: artwork)
        #endif
        info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: size) { _ in image }
        nowPlayingInfo = info
    }

    func update(elapsed: TimeInterval, isPlaying: Bool) {
        #if os(iOS) && DEBUG
        guard !AudioABTest.nowPlayingUpdates.disabled else { return }
        #endif
        guard var info = nowPlayingInfo else { return }
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = elapsed
        info[MPNowPlayingInfoPropertyPlaybackRate] = isPlaying ? 1.0 : 0.0
        nowPlayingInfo = info
        #if os(macOS)
        infoCenter.playbackState = isPlaying ? .playing : .paused
        #endif
    }

    func updateQueue(index: Int, count: Int) {
        #if os(iOS) && DEBUG
        guard !AudioABTest.nowPlayingUpdates.disabled else { return }
        #endif
        guard var info = nowPlayingInfo else { return }
        info[MPNowPlayingInfoPropertyPlaybackQueueIndex] = index
        info[MPNowPlayingInfoPropertyPlaybackQueueCount] = count
        nowPlayingInfo = info
    }
    
    func clear() {
        #if os(iOS) && DEBUG
        guard !AudioABTest.nowPlayingUpdates.disabled else { return }
        #endif
        nowPlayingInfo = nil
        #if os(macOS)
        infoCenter.playbackState = .stopped
        #endif
    }

    private func configureRemoteCommands() {
        AudioLog.api("MPRemoteCommandCenter.skipForwardCommand.isEnabled") { remote.skipForwardCommand.isEnabled = false }
        AudioLog.api("MPRemoteCommandCenter.skipBackwardCommand.isEnabled") { remote.skipBackwardCommand.isEnabled = false }
        AudioLog.api("MPRemoteCommandCenter.changeRepeatModeCommand.isEnabled") { remote.changeRepeatModeCommand.isEnabled = true }
        AudioLog.api("MPRemoteCommandCenter.changeShuffleModeCommand.isEnabled") { remote.changeShuffleModeCommand.isEnabled = true }
        addTarget("changeRepeatModeCommand", { remote.changeRepeatModeCommand }) { event in
            guard let event = event as? MPChangeRepeatModeCommandEvent else { return .commandFailed }
            NotificationCenter.default.post(name: .remoteRepeat, object: event.repeatType.rawValue)
            return .success
        }
        addTarget("changeShuffleModeCommand", { remote.changeShuffleModeCommand }) { event in
            guard let event = event as? MPChangeShuffleModeCommandEvent else { return .commandFailed }
            NotificationCenter.default.post(name: .remoteShuffle, object: event.shuffleType.rawValue)
            return .success
        }
        addTarget("playCommand", { remote.playCommand }) { _ in
            NotificationCenter.default.post(name: .remotePlay, object: nil)
            return .success
        }
        addTarget("pauseCommand", { remote.pauseCommand }) { _ in
            NotificationCenter.default.post(name: .remotePause, object: nil)
            return .success
        }
        addTarget("togglePlayPauseCommand", { remote.togglePlayPauseCommand }) { _ in
            NotificationCenter.default.post(name: .remoteTogglePlayPause, object: nil)
            return .success
        }
        addTarget("nextTrackCommand", { remote.nextTrackCommand }) { _ in
            NotificationCenter.default.post(name: .remoteNext, object: nil)
            return .success
        }
        addTarget("previousTrackCommand", { remote.previousTrackCommand }) { _ in
            NotificationCenter.default.post(name: .remotePrevious, object: nil)
            return .success
        }
        addTarget("changePlaybackPositionCommand", { remote.changePlaybackPositionCommand }) { event in
            guard let seekEvent = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            NotificationCenter.default.post(name: .remoteSeek, object: seekEvent.positionTime)
            return .success
        }
    }

    private func addTarget(_ name: String, _ command: () -> MPRemoteCommand,
                           handler: @escaping (MPRemoteCommandEvent) -> MPRemoteCommandHandlerStatus) {
        _ = AudioLog.api("MPRemoteCommandCenter.\(name).addTarget") { command().addTarget(handler: handler) }
    }
}

extension Notification.Name {
    static let remotePlay = Notification.Name("remotePlay")
    static let remotePause = Notification.Name("remotePause")
    static let remoteTogglePlayPause = Notification.Name("remoteTogglePlayPause")
    static let remoteNext = Notification.Name("remoteNext")
    static let remotePrevious = Notification.Name("remotePrevious")
    static let remoteSeek = Notification.Name("remoteSeek")
    static let remoteRepeat = Notification.Name("remoteRepeat")
    static let remoteShuffle = Notification.Name("remoteShuffle")
}
