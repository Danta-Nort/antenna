// SPDX-License-Identifier: AGPL-3.0-only
// The choices Settings keeps on this iPhone (not in the core): theme, language, text size, photo quality, error reports
// and what a notification shows. The root view applies them with `.appPreferences()`.

import SwiftUI

enum ThemeChoice: String, CaseIterable { case system, light, dark }

/// What a notification shows. The raw value is what the notification service extension reads from the app group's
/// defaults under `notificationPreview` (apps/antenna_desktop/ios/Runner/AntennaShared.swift): 0 name and message
/// (default), 1 name only, 2 nothing.
enum NotificationPreview: Int, CaseIterable { case content = 0, name = 1, nothing = 2 }

@MainActor @Observable
final class AppPreferences {
    static let shared = AppPreferences()
    static let previewKey = "notificationPreview"

    /// The seven text sizes (iOS's own Body steps, as the Flutter app offers), Extra Small to Extra Extra Extra Large.
    static let textSizes: [DynamicTypeSize] = [.xSmall, .small, .medium, .large, .xLarge, .xxLarge, .xxxLarge]
    static let textSizePercents = [82, 88, 94, 100, 112, 124, 135]

    /// The app's text until the person picks a size: one step larger than the system's (the owner, 10.12.2026: the
    /// text a little larger), so the phone's default Large (Body 17 pt) reads as Extra Large (19 pt). The sizes from
    /// Extra Extra Extra Large up, the accessibility ones included, are already large and stay as the system has them.
    static func defaultSize(forSystem system: DynamicTypeSize) -> DynamicTypeSize {
        switch system {
        case .xSmall: .small
        case .small: .medium
        case .medium: .large
        case .large: .xLarge
        case .xLarge: .xxLarge
        case .xxLarge: .xxxLarge
        default: system
        }
    }

    /// The slider's step for a size the app shows now (the largest step for an accessibility size).
    static func step(for size: DynamicTypeSize) -> Int {
        textSizes.firstIndex(of: size) ?? (size > .xxxLarge ? textSizes.count - 1 : 3)
    }

    private let defaults = UserDefaults.standard

    var theme: ThemeChoice { didSet { defaults.set(theme.rawValue, forKey: "theme") } }

    /// Index into `textSizes`; nil follows the system's setting.
    var textStep: Int? {
        didSet {
            if let textStep { defaults.set(textStep, forKey: "textStep") } else { defaults.removeObject(forKey: "textStep") }
        }
    }

    var language: String? {
        didSet { AppLanguage.choose(language) }
    }

    /// Photos and videos go as the camera made them (default) or as lighter copies; the photo screens read it
    /// (`MediaSender.originalByDefault`) under this key.
    static let mediaOriginalKey = "antenna.media.original"
    var sendMediaOriginal: Bool { didSet { defaults.set(sendMediaOriginal, forKey: Self.mediaOriginalKey) } }
    var sendErrorReports: Bool { didSet { defaults.set(sendErrorReports, forKey: "sendErrorReports") } }

    var notificationPreview: NotificationPreview {
        didSet {
            defaults.set(notificationPreview.rawValue, forKey: Self.previewKey)
            Self.sharedDefaults?.set(notificationPreview.rawValue, forKey: Self.previewKey)
        }
    }

    /// The app group's defaults the extension reads; nil in a build without the group (`AntennaAppGroup` in Info.plist).
    static var sharedDefaults: UserDefaults? {
        guard let g = Bundle.main.object(forInfoDictionaryKey: "AntennaAppGroup") as? String, !g.isEmpty else { return nil }
        return UserDefaults(suiteName: g)
    }

    /// What this file keeps on the phone (the UI tests start from none of it: `-resetSettings YES`).
    static let keys = ["theme", "textStep", "sendErrorReports", previewKey, mediaOriginalKey, AppLanguage.defaultsKey]

    private init() {
        let d = UserDefaults.standard
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-resetSettings") {
            for k in Self.keys { d.removeObject(forKey: k) }
            Self.sharedDefaults?.removeObject(forKey: Self.previewKey)
            AppLanguage.choose(nil)
        }
        #endif
        theme = ThemeChoice(rawValue: d.string(forKey: "theme") ?? "") ?? .system
        textStep = d.object(forKey: "textStep") as? Int
        language = AppLanguage.chosen
        sendMediaOriginal = d.object(forKey: Self.mediaOriginalKey) as? Bool ?? true
        sendErrorReports = d.object(forKey: "sendErrorReports") as? Bool ?? true
        let stored = Self.sharedDefaults?.object(forKey: Self.previewKey) as? Int ?? d.object(forKey: Self.previewKey) as? Int
        notificationPreview = NotificationPreview(rawValue: stored ?? 0) ?? .content
    }
}

private struct AppPreferencesModifier: ViewModifier {
    var prefs = AppPreferences.shared
    /// The system's text size (Settings → Display & Text Size, Control Center), as it reaches the root.
    @Environment(\.dynamicTypeSize) private var system

    /// The size the person chose; otherwise the system's, one step larger (`defaultSize(forSystem:)`).
    private var textSize: DynamicTypeSize {
        prefs.textStep.map { AppPreferences.textSizes[$0] } ?? AppPreferences.defaultSize(forSystem: system)
    }

    func body(content: Content) -> some View {
        content
            .preferredColorScheme(prefs.theme == .system ? nil : (prefs.theme == .dark ? .dark : .light))
            .dynamicTypeSize(textSize)
            .environment(\.locale, AppLanguage.current.locale)
            // A new language rebuilds the screens so every `tr` is asked again
            .id(prefs.language ?? "system")
    }
}

extension View {
    /// Apply the person's theme, text size and language. Put it once on the root view.
    func appPreferences() -> some View { modifier(AppPreferencesModifier()) }
}
