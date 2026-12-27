import Foundation
import os

public enum CoreL10n {
    private static let preferredLanguageLock = OSAllocatedUnfairLock<VoiceLanguage>(initialState: .englishUS)

    /// Tracks the active user language so `LocalizedError.errorDescription`
    /// renders in the selected language whenever surfaced through `localizedDescription`.
    public static var preferredLanguage: VoiceLanguage {
        get { preferredLanguageLock.withLock { $0 } }
        set { preferredLanguageLock.withLock { $0 = newValue } }
    }

    private static func localizedBundle(for language: VoiceLanguage) -> Bundle {
        let code = language == .estonian ? "et" : "en"
        if let path = Bundle.module.path(forResource: code, ofType: "lproj"),
           let localized = Bundle(path: path) {
            return localized
        }
        return Bundle.module
    }

    public static func string(_ key: String.LocalizationValue, language: VoiceLanguage? = nil) -> String {
        let lang = language ?? preferredLanguage
        return String(localized: key, bundle: localizedBundle(for: lang), locale: Locale(identifier: lang.rawValue))
    }
}
