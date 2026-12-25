import MediaPlayer
import UIKit

/// Lock screen / Control Center / headphone-button controls: title, artist, cover, progress and the transport buttons.
/// (The controls keep working with the screen locked only if the app has the Background Audio capability.)
@MainActor
final class NowPlayingCenter {
    private var configured = false

    func configure(play: @escaping @MainActor () -> Void,
                   pause: @escaping @MainActor () -> Void,
                   toggle: @escaping @MainActor () -> Void,
                   next: @escaping @MainActor () -> Void,
                   previous: @escaping @MainActor () -> Void,
                   seek: @escaping @MainActor (Double) -> Void) {
        guard !configured else { return }
        configured = true
        let center = MPRemoteCommandCenter.shared()

        center.playCommand.isEnabled = true
        center.playCommand.addTarget { _ in Task { @MainActor in play() }; return .success }
        center.pauseCommand.isEnabled = true
        center.pauseCommand.addTarget { _ in Task { @MainActor in pause() }; return .success }
        center.togglePlayPauseCommand.isEnabled = true
        center.togglePlayPauseCommand.addTarget { _ in Task { @MainActor in toggle() }; return .success }
        center.nextTrackCommand.isEnabled = true
        center.nextTrackCommand.addTarget { _ in Task { @MainActor in next() }; return .success }
        center.previousTrackCommand.isEnabled = true
        center.previousTrackCommand.addTarget { _ in Task { @MainActor in previous() }; return .success }
        center.changePlaybackPositionCommand.isEnabled = true
        center.changePlaybackPositionCommand.addTarget { event in
            if let event = event as? MPChangePlaybackPositionCommandEvent {
                let time = event.positionTime
                Task { @MainActor in seek(time) }
            }
            return .success
        }
    }

    func update(track: Track?, artwork: UIImage?, position: Double, duration: Double, isPlaying: Bool) {
        let info = MPNowPlayingInfoCenter.default()
        guard let track else {
            info.nowPlayingInfo = nil
            info.playbackState = .stopped
            return
        }
        var values: [String: Any] = [
            MPMediaItemPropertyTitle: track.title,
            MPMediaItemPropertyArtist: track.artist,
            MPMediaItemPropertyAlbumTitle: track.album,
            MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: position,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? 1.0 : 0.0
        ]
        if let artwork {
            values[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: artwork.size) { _ in artwork }
        }
        info.nowPlayingInfo = values
        info.playbackState = isPlaying ? .playing : .paused
    }
}
