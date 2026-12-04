import Foundation

/// The app's language: macOS's, or one chosen for this app alone.
enum AppLanguage: String, CaseIterable, Identifiable {
    case system, english = "en", korean = "ko"
    var id: String { rawValue }
    /// Languages are named in themselves, so they can be found again from a language one can't read.
    var title: String {
        switch self {
        case .system: L("Same as macOS")
        case .english: "English"
        case .korean: "한국어"  // ko-data
        }
    }
}

/// Which translation the app uses. The choice is kept where macOS keeps it for its own per-app setting
/// (System Settings > General > Language & Region > Applications): `AppleLanguages` in the app's defaults. So the
/// two always agree, and text that macOS draws for the app follows at the next launch.
enum Localization {
    private static let key = "AppleLanguages"

    static var chosen: AppLanguage {
        get {
            let own = Bundle.main.bundleIdentifier.flatMap { UserDefaults.standard.persistentDomain(forName: $0) }
            guard let first = (own?[key] as? [String])?.first else { return .system }
            return AppLanguage.allCases.first { first.hasPrefix($0.rawValue) } ?? .system
        }
        set {
            if newValue == .system { UserDefaults.standard.removeObject(forKey: key) }
            else { UserDefaults.standard.set([newValue.rawValue], forKey: key) }
            bundle = resolve(newValue)
        }
    }

    /// The strings of the language in use. Looked up explicitly because `Bundle.main` keeps the one from launch.
    nonisolated(unsafe) private(set) static var bundle = resolve(chosen)

    private static func resolve(_ language: AppLanguage) -> Bundle {
        // `-AppleLanguages "(en)"` on the command line (test and documentation tools) wins.
        let argument = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)[key] as? [String]
        let macOS = UserDefaults.standard.persistentDomain(forName: UserDefaults.globalDomain)?[key] as? [String]
        let wanted = argument ?? (language == .system ? macOS : [language.rawValue]) ?? []
        let available = Bundle.main.localizations.filter { $0 != "Base" }
        let code = Bundle.preferredLocalizations(from: available, forPreferences: wanted).first ?? "en"
        return Bundle.main.path(forResource: code, ofType: "lproj").flatMap(Bundle.init(path:)) ?? .main
    }
}

/// Localized UI text. Keys are the English source strings; `ko.lproj/Localizable.strings` has the
/// Korean translations (generated from Tools/strings.py). English is the development language, so a
/// Mac set to any other language gets English. Text with values uses format specifiers ("%ld items", "%@").
func L(_ key: String) -> String {
    Localization.bundle.localizedString(forKey: key, value: nil, table: nil)
}

func L(_ key: String, _ args: CVarArg...) -> String {
    String(format: L(key), locale: Locale.current, arguments: args)
}
