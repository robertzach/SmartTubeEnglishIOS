import AVFoundation
import SmartTubeIOSCore

// MARK: - Audio Track Selection (thin wrapper — logic lives in AudioTrackManager)

extension PlaybackViewModel {

    public func selectAudioTrack(_ track: AudioTrack?, pin: String? = nil) {
        audioManager.selectAudioTrack(track, pin: pin)
    }
}
