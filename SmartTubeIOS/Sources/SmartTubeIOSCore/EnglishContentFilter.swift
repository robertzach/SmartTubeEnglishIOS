import Foundation
import NaturalLanguage

public enum EnglishFilterMode: String, Codable, CaseIterable, Sendable {
    case off, prefer, strict
}

public enum EnglishContentFilter {
    public static func record(videoID: String, english: Bool) {
        UserDefaults.standard.set(english ? 1 : -1, forKey: "englishEvidence." + videoID)
    }

    public static func evidence(videoID: String) -> Int {
        UserDefaults.standard.integer(forKey: "englishEvidence." + videoID)
    }

    public static func allowsTitle(_ title: String, mode: EnglishFilterMode) -> Bool {
        guard mode != .off else { return true }
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(title)
        let hypotheses = recognizer.languageHypotheses(withMaximum: 1)
        guard let (language, confidence) = hypotheses.first, confidence >= 0.75 else { return true }
        return language == .english
    }

    public static func allows(_ video: Video, settings: AppSettings) -> Bool {
        if settings.hideShorts && video.isShort { return false }
        if settings.hideGaming {
            let text = (video.title + " " + video.channelTitle).lowercased()
            let markers = ["minecraft", "roblox", "fortnite", "gameplay", "gaming", "let's play", "walkthrough", "gta v", "brawl stars"]
            if markers.contains(where: { text.contains($0) }) { return false }
        }
        let mode = settings.englishFilterMode
        if mode == .off { return true }
        let known = evidence(videoID: video.id)
        if known != 0 { return known > 0 }
        if mode == .strict { return false }
        return allowsTitle(video.title, mode: mode)
    }
}
