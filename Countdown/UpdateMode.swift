// ABOUTME: The user's choice of how app updates are found and installed.
// ABOUTME: Maps the choice to the updater's settings and decides when a downloaded update is installed or offered.

import Foundation

enum UpdateMode: CaseIterable {
    case installAutomatically
    case downloadAndAsk
    case never
}

/// The settings Sparkle stores itself.
@MainActor
protocol UpdaterSettings: AnyObject {
    var automaticallyChecksForUpdates: Bool { get set }
    var automaticallyDownloadsUpdates: Bool { get set }
}

/// Stands in for Sparkle's settings in tests and preview builds, which share
/// the installed app's bundle identifier and so would change its settings.
final class InMemoryUpdaterSettings: UpdaterSettings {
    var automaticallyChecksForUpdates = true
    var automaticallyDownloadsUpdates = false
}

/// Reads and writes the update mode. Sparkle stores whether to check and
/// download; whether to ask before installing is stored alongside.
@MainActor
final class UpdatePreference {
    private let updater: UpdaterSettings
    private let defaults: UserDefaults
    private static let asksKey = "asksBeforeInstallingUpdates"

    init(updater: UpdaterSettings, defaults: UserDefaults = .app) {
        self.updater = updater
        self.defaults = defaults
        // Sparkle can be checking without downloading, which is not one of the
        // modes. Writing the mode back turns the downloads on.
        if mode == .downloadAndAsk { mode = .downloadAndAsk }
    }

    var mode: UpdateMode {
        get {
            guard updater.automaticallyChecksForUpdates else { return .never }
            let installs = updater.automaticallyDownloadsUpdates && !defaults.bool(forKey: Self.asksKey)
            return installs ? .installAutomatically : .downloadAndAsk
        }
        set {
            // Checks go first: Sparkle ignores the download setting while they are off.
            updater.automaticallyChecksForUpdates = newValue != .never
            guard newValue != .never else { return }
            defaults.set(newValue == .downloadAndAsk, forKey: Self.asksKey)
            updater.automaticallyDownloadsUpdates = true
        }
    }
}

/// What to do now with an update that has been downloaded.
enum DownloadedUpdateStep {
    case wait
    case install
    case ask

    /// How long the Mac must have had no input before the app relaunches itself.
    static let idleTimeBeforeInstalling: TimeInterval = 5 * 60

    static func next(mode: UpdateMode, isNearMeeting: Bool, idleTime: TimeInterval, hasAsked: Bool) -> Self {
        guard !isNearMeeting else { return .wait }
        switch mode {
        case .installAutomatically: return idleTime >= idleTimeBeforeInstalling ? .install : .wait
        case .downloadAndAsk: return hasAsked ? .wait : .ask
        case .never: return .wait
        }
    }
}
