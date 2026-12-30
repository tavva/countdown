// ABOUTME: Tests for the three update modes and when a downloaded update is installed or offered.
// ABOUTME: Covers mapping modes to the updater's settings, existing users' settings, and timing.

import Testing
import Foundation
@testable import Countdown

@Suite("UpdateMode", .serialized) @MainActor
struct UpdateModeTests {
    private let _snapshot = DefaultsSnapshot(keys: ["asksBeforeInstallingUpdates"])

    private func settings(checks: Bool, downloads: Bool) -> InMemoryUpdaterSettings {
        let settings = InMemoryUpdaterSettings()
        settings.automaticallyChecksForUpdates = checks
        settings.automaticallyDownloadsUpdates = downloads
        return settings
    }

    // MARK: - Existing settings

    @Test func checkingWithoutDownloadingBecomesDownloadAndAsk() {
        let updater = settings(checks: true, downloads: false)
        let preference = UpdatePreference(updater: updater)
        #expect(preference.mode == .downloadAndAsk)
        #expect(updater.automaticallyDownloadsUpdates == true)
        // The downloads it has just turned on must not read as automatic later.
        #expect(UpdatePreference(updater: updater).mode == .downloadAndAsk)
    }

    @Test func existingAutomaticDownloadsBecomeInstallAutomatically() {
        let updater = settings(checks: true, downloads: true)
        #expect(UpdatePreference(updater: updater).mode == .installAutomatically)
    }

    @Test func checksTurnedOffStayOff() {
        let updater = settings(checks: false, downloads: false)
        #expect(UpdatePreference(updater: updater).mode == .never)
        #expect(updater.automaticallyChecksForUpdates == false)
        #expect(updater.automaticallyDownloadsUpdates == false)
    }

    // MARK: - Choosing a mode

    @Test(arguments: UpdateMode.allCases, UpdateMode.allCases)
    func chosenModeIsKept(from first: UpdateMode, to second: UpdateMode) {
        let updater = settings(checks: true, downloads: false)
        let preference = UpdatePreference(updater: updater)
        preference.mode = first
        preference.mode = second
        #expect(preference.mode == second)
        #expect(UpdatePreference(updater: updater).mode == second)
        #expect(updater.automaticallyChecksForUpdates == (second != .never))
        if second != .never { #expect(updater.automaticallyDownloadsUpdates == true) }
    }

    // MARK: - What to do with a downloaded update

    private func step(
        _ mode: UpdateMode, nearMeeting: Bool = false, idle: TimeInterval = 0, hasAsked: Bool = false
    ) -> DownloadedUpdateStep {
        .next(mode: mode, isNearMeeting: nearMeeting, idleTime: idle, hasAsked: hasAsked)
    }

    @Test func automaticInstallWaitsUntilTheMacIsIdle() {
        #expect(step(.installAutomatically, idle: 299) == .wait)
        #expect(step(.installAutomatically, idle: 300) == .install)
    }

    @Test func automaticInstallWaitsForMeetings() {
        #expect(step(.installAutomatically, nearMeeting: true, idle: 3600) == .wait)
    }

    @Test func askingWaitsForMeetingsButNotForIdle() {
        #expect(step(.downloadAndAsk) == .ask)
        #expect(step(.downloadAndAsk, nearMeeting: true) == .wait)
    }

    @Test func askingHappensOnceAndNeverInstallsByItself() {
        #expect(step(.downloadAndAsk, idle: 3600, hasAsked: true) == .wait)
    }

    @Test func updatesAreLeftAloneWhenChecksAreOff() {
        #expect(step(.never, idle: 3600) == .wait)
    }
}
