import AVFoundation
import SmartTubeIOSCore
import os

private let playerLog = CrashlyticsLogger(category: "Player")

// MARK: - AudioTrackDelegate

@MainActor
protocol AudioTrackDelegate: AnyObject {
    var settings: AppSettings { get set }
    var currentVideoId: String? { get }
    var availableCaptions: [CaptionTrack] { get }
}

// MARK: - AudioTrackManager

/// Owns `availableAudioTracks`, `selectedAudioTrack`, `audioSelectionGroup`,
/// and `audioOptionsByID`. Logic migrated from PlaybackViewModel+AudioTracks.swift.
@MainActor
@Observable
final class AudioTrackManager {

    // MARK: - State

    var availableAudioTracks: [AudioTrack] = []
    var selectedAudioTrack: AudioTrack? = nil

    // AVMediaSelectionGroup is not Sendable — keep nonisolated(unsafe) on MainActor class
    @ObservationIgnored nonisolated(unsafe) var audioSelectionGroup: AVMediaSelectionGroup? = nil
    @ObservationIgnored var audioOptionsByID: [String: AVMediaSelectionOption] = [:]

    /// Called when the user selects a language track via the YT-EXT-AUDIO-CONTENT-ID path
    /// (YouTube HLS with per-language variant streams, not #EXT-X-MEDIA groups).
    /// The closure triggers an AVPlayerItem reload for the selected language.
    /// Reset to nil when loading a new video (reset() is called by PlaybackViewModel).
    @ObservationIgnored var onHLSLanguageChange: ((AudioTrack?) -> Void)?

    // MARK: - Dependencies

    @ObservationIgnored weak var delegate: (any AudioTrackDelegate)?
    let player: AVPlayer

    // MARK: - Init

    init(player: AVPlayer) {
        self.player = player
    }

    // MARK: - Interface

    static func isEnglish(_ code: String?) -> Bool {
        guard let code else { return false }
        return code.lowercased().contains("en")
    }

    private func recordEvidence(_ tracks: [AudioTrack]) {
        guard let id = delegate?.currentVideoId else { return }
        let codes = tracks.map { $0.languageCode.lowercased() }
        if codes.contains(where: { $0 == "en" || $0 == "en*" || $0.hasPrefix("en-") || $0.hasPrefix("en_") || $0 == "english" }) {
            EnglishContentFilter.record(videoID: id, english: true)
        } else if !codes.isEmpty && codes.allSatisfy({ !$0.isEmpty && !["und", "unknown", "original"].contains($0) }) {
            // Do not overwrite an earlier positive finding with a narrowed variant manifest.
            if EnglishContentFilter.evidence(videoID: id) != 1 {
                EnglishContentFilter.record(videoID: id, english: false)
            }
        }
    }

    @ObservationIgnored private var languageTask: Task<Void, Never>?
    private var authorizedLanguage: String?

    private static func isUnknown(_ code: String) -> Bool {
        ["", "und", "unknown", "original"].contains(code.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }

    private func analyzeUnknown(_ item: AVPlayerItem) {
        #if os(iOS)
        languageTask?.cancel()
        guard let id = delegate?.currentVideoId else { return }
        // Never authorize an unlabelled rendition using a cache entry from another rendition.
        let captionLanguage = OriginalCaptionLanguage.detect(delegate?.availableCaptions ?? [])
        languageTask = Task { [weak self] in
            guard let self else { return }
            // Captions describe the original audio, not an arbitrary alternative.
            // Require one physical audio track AND one unknown selection option.
            // No-group assets still need Ear: they could be a narrowed dubbed variant.
            if let captionLanguage, self.availableAudioTracks.count == 1,
               Self.isUnknown(self.availableAudioTracks[0].languageCode),
               self.availableAudioTracks[0].isOriginal,
               let group = self.audioSelectionGroup, group.options.count == 1,
               let tracks = try? await item.asset.loadTracks(withMediaType: .audio), tracks.count == 1 {
                guard !Task.isCancelled, self.player.currentItem === item,
                      self.delegate?.currentVideoId == id, self.authorizedLanguage == nil else { return }
                if captionLanguage == "en" {
                    EnglishContentFilter.record(videoID: id, english: true)
                    self.player.isMuted = false
                    playerLog.notice("English confirmed by original ASR captions")
                    return
                }
                playerLog.notice("Non-English ASR evidence; checking actual audio with Ear")
            }
            let language = await LocalVideoLanguage.shared.identify(asset: item.asset)
            guard !Task.isCancelled, self.player.currentItem === item,
                  self.delegate?.currentVideoId == id, self.authorizedLanguage == nil else { return }
            if language == "en" {
                EnglishContentFilter.record(videoID: id, english: true)
                self.player.isMuted = false
                playerLog.notice("Ear confirmed English audio")
            } else if let language {
                EnglishContentFilter.record(videoID: id, english: false)
                playerLog.notice("Ear identified non-English audio: \(language)")
            }
        }
        #endif
    }

    func reset() {
        languageTask?.cancel()
        languageTask = nil
        authorizedLanguage = nil
        player.isMuted = true
        delegate?.settings.preferredAudioLanguage = "en"
        availableAudioTracks = []
        selectedAudioTrack = nil
        audioSelectionGroup = nil
        audioOptionsByID = [:]
        onHLSLanguageChange = nil
    }

    /// Switches to `track`, or resets to the HLS default when `nil`.
    /// Persists the language code in `AppSettings`.
    /// For the YT-EXT-AUDIO-CONTENT-ID HLS path (no audioSelectionGroup), fires
    /// onHLSLanguageChange so the caller can reload the AVPlayerItem with the right language.
    func selectAudioTrack(_ track: AudioTrack?, pin: String? = nil) {
        let requested = track ?? availableAudioTracks.first(where: { Self.isEnglish($0.languageCode) })
        guard let requested else { player.isMuted = true; return }
        if !Self.isEnglish(requested.languageCode) {
            guard let pin, let hash = delegate?.settings.settingsPINHash,
                  SettingsPINHasher.hash(pin) == hash else { return }
            authorizedLanguage = requested.languageCode
        } else {
            authorizedLanguage = nil
        }
        let track: AudioTrack? = requested
        selectedAudioTrack = track
        delegate?.settings.preferredAudioLanguage = requested.languageCode
        if let group = audioSelectionGroup {
            guard let item = player.currentItem else { return }
            if let track, let option = audioOptionsByID[track.id] {
                item.select(option, in: group)
                player.isMuted = false
            } else {
                item.selectMediaOptionAutomatically(in: group)
            }
        } else if let onChange = onHLSLanguageChange {
            // YT-EXT-AUDIO-CONTENT-ID path: reload AVPlayerItem filtered for selected language
            player.isMuted = true
            onChange(track)
        }
        playerLog.notice("Audio → \(track?.name ?? "Auto (preference cleared)")")
    }

    /// Populates available audio tracks from YouTube's YT-EXT-AUDIO-CONTENT-ID HLS manifest
    /// format (not #EXT-X-MEDIA groups). Auto-applies the user's saved language preference.
    /// Does NOT set audioSelectionGroup — track switching is handled via onHLSLanguageChange.
    func loadHLSVariantTracks(_ tracks: [AudioTrack]) {
        guard !tracks.isEmpty else { return }
        availableAudioTracks = tracks
        recordEvidence(tracks)
        selectedAudioTrack = tracks.first(where: { $0.languageCode == authorizedLanguage })
            ?? tracks.first(where: { Self.isEnglish($0.languageCode) })
        player.isMuted = true
        playerLog.notice(
            "AudioTrackManager: loaded \(tracks.count) HLS variant track(s) — selected: \(selectedAudioTrack?.name ?? "nil")"
        )
    }

    /// Loads alternate audio renditions from the HLS manifest of `item` and auto-applies
    /// the user's saved language preference.
    func loadAudioTracks(from item: AVPlayerItem) {
        Task { [weak self] in
            guard let self else { return }
            let asset = item.asset
            // Fix #126: HLS variant playlists (loaded when quality changes) expose only
            // one audio rendition. The previous guard `count > 1` silently exited,
            // leaving no audio option selected → silent video after a quality switch.
            // Use `!isEmpty` so a single-track manifest still gets its track applied.
            let group = try? await asset.loadMediaSelectionGroup(for: .audible)
            let groupDesc = group.map { "\($0.options.count) option(s)" } ?? "nil"
            playerLog.notice("AudioTrackManager: loadMediaSelectionGroup=\(groupDesc)")
            guard self.player.currentItem === item else { return }
            guard let group, !group.options.isEmpty else {
                self.player.isMuted = true
                // A missing media selection group is not sufficient proof that
                // the stream is single-language. The decoder verifies track count.
                if self.availableAudioTracks.isEmpty ||
                    (self.availableAudioTracks.count == 1 && Self.isUnknown(self.availableAudioTracks[0].languageCode)) {
                    self.analyzeUnknown(item)
                }
                return
            }
            var tracks: [AudioTrack] = []
            var optionMap: [String: AVMediaSelectionOption] = [:]

            // Pre-compute which options carry isMainProgramContent so we can decide
            // whether Phase 1 is discriminating before iterating.
            let mainContentOptions = group.options.filter {
                $0.hasMediaCharacteristic(.isMainProgramContent)
            }
            // Phase 1 is only useful when it discriminates: some (but not all) options
            // carry the characteristic. YouTube sometimes sets isMainProgramContent on
            // EVERY dubbed track, causing all to appear as "Original". In that case we
            // fall through to Phase 2 (HLS DEFAULT=YES identity check).
            let phase1Discriminates =
                !mainContentOptions.isEmpty
                && mainContentOptions.count < group.options.count

            let defaultLocale =
                group.defaultOption?.locale?.identifier
                ?? group.defaultOption?.extendedLanguageTag
                ?? (group.defaultOption != nil ? "present/no-locale" : "nil")
            // Verify defaultOption identity: it must be one of the options in group.options.
            // If not, the === comparison will always return false and phase-2 will silently fail.
            let defaultFoundInOptions =
                group.defaultOption.map { def in
                    group.options.contains { $0 === def }
                } ?? true  // nil defaultOption is fine (phase-2 simply marks none as original)
            playerLog.notice(
                "AudioTrackManager: \(group.options.count) option(s), phase1Discriminates=\(phase1Discriminates) (mainContent=\(mainContentOptions.count)) defaultOption=\(defaultLocale) defaultInOptions=\(defaultFoundInOptions)"
            )

            for (_, option) in group.options.enumerated() {
                let locale =
                    option.locale?.identifier
                    ?? option.extendedLanguageTag
                    ?? "unknown"
                let displayName =
                    option.locale.flatMap { loc -> String? in
                        let name = Locale.current.localizedString(forLanguageCode: loc.identifier)
                        if let name, !name.isEmpty { return name }
                        // Fall back to English locale when the device locale cannot resolve the code.
                        return Locale(identifier: "en_US").localizedString(forLanguageCode: loc.identifier)
                    } ?? locale
                let isMainContent = option.hasMediaCharacteristic(.isMainProgramContent)
                let isAuxiliary = option.hasMediaCharacteristic(.isAuxiliaryContent)
                // Phase 2: HLS DEFAULT=YES. Use locale/tag equality as fallback to ===
                // because some AVFoundation versions return a different instance for defaultOption.
                let isDefault =
                    group.defaultOption.map { def in
                        def === option
                            || (def.locale != nil && def.locale == option.locale)
                            || (def.extendedLanguageTag != nil && def.extendedLanguageTag == option.extendedLanguageTag)
                    } ?? false
                // Phase 1: use AVFoundation's authoritative "main program content" characteristic,
                // but ONLY when it discriminates (not all tracks carry it).
                // Phase 2: fall back to HLS DEFAULT=YES identity check.
                let isOriginal: Bool = phase1Discriminates ? isMainContent : isDefault
                playerLog.notice(
                    "  AudioOption: locale=\(locale) isMainContent=\(isMainContent) isAuxiliary=\(isAuxiliary) isDefault=\(isDefault) isOriginal=\(isOriginal) displayName=\(displayName)"
                )
                let track = AudioTrack(
                    id: locale, name: displayName,
                    languageCode: locale, isOriginal: isOriginal)
                tracks.append(track)
                optionMap[locale] = option
            }
            var originalCount = tracks.filter(\.isOriginal).count
            playerLog.notice(
                "AudioTrackManager: \(originalCount)/\(tracks.count) track(s) marked isOriginal=true after phase1/2")

            // Phase 3: when phase 1 and 2 both miss (YouTube sometimes omits DEFAULT=YES
            // and doesn't set isMainProgramContent distinctly), fall back to isAuxiliaryContent.
            // Dubbed tracks carry this characteristic; the creator's original does not.
            if originalCount == 0, tracks.count > 1 {
                let nonAuxiliaryLocales = optionMap.filter { _, opt in
                    !opt.hasMediaCharacteristic(.isAuxiliaryContent)
                }.map(\.key)
                playerLog.notice(
                    "AudioTrackManager: Phase 3 — \(nonAuxiliaryLocales.count) non-auxiliary track(s): \(nonAuxiliaryLocales.joined(separator: ", "))"
                )
                if nonAuxiliaryLocales.count == 1, let locale = nonAuxiliaryLocales.first {
                    tracks = tracks.map { t in
                        AudioTrack(
                            id: t.id, name: t.name, languageCode: t.languageCode,
                            isOriginal: t.id == locale)
                    }
                    originalCount = 1
                    playerLog.notice("AudioTrackManager: Phase 3 — marked \(locale) as original")
                }
            }

            // Phase 4: last resort — YouTube consistently appends the creator's original
            // audio LAST in the HLS manifest when other tracks are AI dubs. Confirmed in
            // logs: all 13 tracks had isMainProgramContent=true, defaultOption=nil, and
            // the original English (en-US) was the final option.
            if originalCount == 0, let lastTrack = tracks.last {
                playerLog.notice(
                    "AudioTrackManager: Phase 4 — marking last track (\(lastTrack.id)) as original (YouTube puts creator audio last)"
                )
                tracks = tracks.map { t in
                    AudioTrack(
                        id: t.id, name: t.name, languageCode: t.languageCode,
                        isOriginal: t.id == lastTrack.id)
                }
                originalCount = 1
            }

            playerLog.notice("AudioTrackManager: final \(originalCount)/\(tracks.count) isOriginal=true")
            self.audioSelectionGroup = group
            self.audioOptionsByID = optionMap

            // Fix #124: When a quality switch loads a variant playlist with fewer
            // audio renditions than the original HLS master (e.g., a variant URL that
            // lacks EXT-X-MEDIA entries for alternate languages), preserve the existing
            // track list so the picker button stays visible. Re-apply the current
            // selection to the new item so audio continues correctly.
            if self.availableAudioTracks.isEmpty || tracks.count >= self.availableAudioTracks.count {
                self.availableAudioTracks = tracks
            }
            self.recordEvidence(tracks)
            let autoSelect = tracks.first(where: { $0.languageCode == self.authorizedLanguage })
                ?? tracks.first(where: { Self.isEnglish($0.languageCode) && $0.isOriginal })
                ?? tracks.first(where: { Self.isEnglish($0.languageCode) })
            self.selectedAudioTrack = autoSelect
            if let autoSelect, let option = optionMap[autoSelect.id] {
                item.select(option, in: group)
                self.player.isMuted = false
            } else {
                self.player.isMuted = true
                if tracks.count == 1, Self.isUnknown(tracks[0].languageCode) {
                    self.analyzeUnknown(item)
                }
            }
            playerLog.notice(
                "Audio tracks: \(tracks.map(\.name).joined(separator: ", ")) — auto-selected: \(autoSelect?.name ?? "default")"
            )
        }
    }
}
