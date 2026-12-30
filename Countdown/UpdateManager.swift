// ABOUTME: Runs Sparkle's update checks and installs or offers downloaded updates per the chosen mode.
// ABOUTME: Wraps SPUStandardUpdaterController for programmatic use without XIBs.

import AppKit
import Combine
import Sparkle
import SwiftUI

extension SPUUpdater: UpdaterSettings {}

@Observable
@MainActor
final class UpdateManager: NSObject, SPUUpdaterDelegate {
    private(set) var canCheckForUpdates = false
    /// The version of an update that has been downloaded and is waiting to be installed.
    private(set) var downloadedVersion: String?
    var mode: UpdateMode = .downloadAndAsk {
        didSet {
            preference.mode = mode
            handleDownloadedUpdate()
        }
    }

    /// Whether a meeting is counting down or in progress, when neither
    /// relaunching nor asking would be welcome.
    @ObservationIgnored var isNearMeeting: () -> Bool = { false }

    @ObservationIgnored private var controller: SPUStandardUpdaterController?
    @ObservationIgnored private var preference: UpdatePreference!
    @ObservationIgnored private var cancellable: AnyCancellable?
    @ObservationIgnored private var installDownloadedUpdate: (() -> Void)?
    @ObservationIgnored private var hasAsked = false
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private(set) var promptPanel: NSPanel?

    override init() {
        super.init()

        if UserDefaults.usesScratchDomain {
            preference = UpdatePreference(updater: InMemoryUpdaterSettings())
        } else {
            let controller = SPUStandardUpdaterController(
                startingUpdater: false,
                updaterDelegate: self,
                userDriverDelegate: nil
            )
            self.controller = controller
            preference = UpdatePreference(updater: controller.updater)
            cancellable = controller.updater.publisher(for: \.canCheckForUpdates)
                .receive(on: RunLoop.main)
                .sink { [weak self] value in
                    self?.canCheckForUpdates = value
                }
            controller.startUpdater()
        }
        mode = preference.mode
    }

    func checkForUpdates() {
        controller?.checkForUpdates(nil)
    }

    /// Installs the waiting update and relaunches the app.
    func installNow() {
        promptPanel?.close()
        installDownloadedUpdate?()
    }

    // MARK: - Downloaded updates

    /// Sparkle calls this once it has downloaded an update. Returning true makes
    /// this class responsible for choosing when to install it, though Sparkle
    /// still installs it if the app quits first.
    func updater(
        _ updater: SPUUpdater,
        willInstallUpdateOnQuit item: SUAppcastItem,
        immediateInstallationBlock immediateInstallHandler: @escaping () -> Void
    ) -> Bool {
        updateDownloaded(version: item.displayVersionString, install: immediateInstallHandler)
        return true
    }

    func updateDownloaded(version: String, install: @escaping () -> Void) {
        downloadedVersion = version
        installDownloadedUpdate = install
        hasAsked = false

        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.handleDownloadedUpdate() }
        }
        handleDownloadedUpdate()
    }

    private func handleDownloadedUpdate() {
        guard let downloadedVersion else { return }
        let step = DownloadedUpdateStep.next(
            mode: mode,
            isNearMeeting: isNearMeeting(),
            idleTime: Self.idleTime,
            hasAsked: hasAsked
        )
        switch step {
        case .wait:
            break
        case .install:
            installNow()
        case .ask:
            hasAsked = true
            showPrompt(version: downloadedVersion)
        }
    }

    /// Seconds since the last keyboard, mouse or trackpad input anywhere on the Mac.
    private static var idleTime: TimeInterval {
        let anyInput = CGEventType(rawValue: ~0)!
        return CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInput)
    }

    /// Shows the prompt above other windows without taking keyboard focus from
    /// whatever the user is doing.
    private func showPrompt(version: String) {
        let panel = NSPanel(
            contentRect: .zero,
            styleMask: [.titled, .closable, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.title = "Countdown Update"
        let hostingView = NSHostingView(rootView: UpdatePromptView(
            version: version,
            onInstall: { [weak self] in self?.installNow() },
            onLater: { [weak panel] in panel?.close() }
        ))
        panel.contentView = hostingView
        panel.setContentSize(hostingView.fittingSize)
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.center()
        panel.orderFrontRegardless()
        promptPanel = panel
    }
}
