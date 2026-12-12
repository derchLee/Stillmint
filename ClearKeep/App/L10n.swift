import Foundation

/// Presentation only. App language comes from Bundle; region controls formatting, not translation.
enum L10n {
    static func text(_ key: String, bundle: Bundle = .main) -> String {
        let value = bundle.localizedString(forKey: key, value: nil, table: "Localizable")
        if value != key { return value }
        guard let path = bundle.path(forResource: "en", ofType: "lproj"), let english = Bundle(path: path) else { return key }
        return english.localizedString(forKey: key, value: key, table: "Localizable")
    }

    static func format(_ key: String, _ arguments: CVarArg..., locale: Locale = .current, bundle: Bundle = .main) -> String {
        String(format: text(key, bundle: bundle), locale: locale, arguments: arguments)
    }

    static func count(_ key: String, _ count: Int, bundle: Bundle = .main) -> String {
        String(format: text(key, bundle: bundle), locale: pluralLocale(for: bundle), arguments: [Int64(count)])
    }

    static func countAndSize(_ key: String, count: Int, size: String, bundle: Bundle = .main) -> String {
        String(format: text(key, bundle: bundle), locale: pluralLocale(for: bundle), arguments: [Int64(count), size])
    }

    private static func pluralLocale(for bundle: Bundle) -> Locale {
        // An injected .lproj bundle can report the process's development language.
        // Its resource directory is the explicit language identity; the main bundle
        // instead uses Apple's preferred localization resolution. Foundation still
        // chooses the native stringsdict plural category, never a hand-written rule.
        let resourceLanguage = bundle.bundleURL.pathExtension == "lproj"
            ? bundle.bundleURL.deletingPathExtension().lastPathComponent
            : bundle.preferredLocalizations.first ?? bundle.developmentLocalization ?? "en"
        return Locale(identifier: resourceLanguage)
    }

    /// Exact resource lookup only: never parse or migrate historical free-form messages.
    static func legacyMessage(_ source: String, bundle: Bundle = .main) -> String { text(source, bundle: bundle) }
}

extension MediaCategory {
    var displayTitle: String { self == .exactDuplicates ? L10n.text("Exact duplicate photos") : L10n.text(rawValue) }
}

extension ActivityKind {
    var displayTitle: String { L10n.text(self == .deletion ? "Cleanup" : "Compression") }
}

extension ActivityStatus {
    var displayTitle: String {
        switch self {
        case .success: L10n.text("success")
        case .partial: L10n.text("partial")
        case .cancelled: L10n.text("cancelled")
        case .failed: L10n.text("failed")
        case .pendingVerification: L10n.text("pendingVerification")
        }
    }
}

extension CompressionOperationState {
    var displayTitle: String {
        switch self {
        case .preflight: L10n.text("Preparing video")
        case .exporting: L10n.text("Exporting")
        case .validating: L10n.text("Validating")
        case .readyToSave: L10n.text("Ready to save")
        case .saving: L10n.text("Saving")
        case .pendingVerification: L10n.text("Pending verification")
        case .verified: L10n.text("Verified")
        case .completed: L10n.text("Completed")
        case .cancelled: L10n.text("Cancelled")
        case .failed: L10n.text("Failed")
        case .interrupted: L10n.text("Interrupted")
        }
    }
}
