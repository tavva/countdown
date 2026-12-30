// ABOUTME: Manages app activation policy, overlay panel, and calendar polling lifecycle.
// ABOUTME: Owns the CalendarManager so polling starts at launch, not on first popover open.

import AppKit
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let calendarManager: CalendarManager = {
        let mgr = CalendarManager()
        mgr.config = Config.load()
        return mgr
    }()
    let updateManager = UpdateManager()

    var overlayPanel: OverlayPanel?
    private var settingsPanel: NSPanel?
    private var hideUntilPanel: NSPanel?
    private var panelPlacement = OverlayFramePlacement(initialFrame: .zero, restoredOrigin: nil)
    private var measurementCache = OverlayMeasurementCache()
    private var transitionState = OverlayTransitionState()
    private var lastAutoReposition: Bool = false
    private var lastRepositionCorner: ScreenCorner = .topLeft

    func applicationWillFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.prohibited)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        #if DEBUG
        if CommandLine.arguments.contains("--preview-settings") {
            setupSettingsPreview()
            return
        }
        #endif

        #if DEBUG
        let isOverlayPreview = CommandLine.arguments.contains("--preview-overlay")
        #endif

        NSApp.setActivationPolicy(.accessory)
        updateManager.isNearMeeting = { [weak self] in self?.calendarManager.model.isNearMeeting ?? false }

        let circleContent = OverlayContent(manager: calendarManager, onContentHeight: { [weak self] state, height in
            guard let self else { return }
            let shouldRefresh = OverlayMeasurementRouter.handle(
                value: height,
                state: state,
                axis: .height,
                cache: &self.measurementCache,
                transitionState: &self.transitionState
            )
            guard shouldRefresh else { return }
            DispatchQueue.main.async { [weak self] in
                self?.updatePanel()
            }
        }, onContentWidth: { [weak self] state, width in
            guard let self else { return }
            let shouldRefresh = OverlayMeasurementRouter.handle(
                value: width,
                state: state,
                axis: .width,
                cache: &self.measurementCache,
                transitionState: &self.transitionState
            )
            guard shouldRefresh else { return }
            DispatchQueue.main.async { [weak self] in
                self?.updatePanel()
            }
        })
        let panel = OverlayPanel(content: circleContent)
        panel.onTap = { [weak self] in
            guard let model = self?.calendarManager.model else { return }
            if model.isFlashing {
                model.acknowledgeFlash()
            } else {
                model.toggleEventDetails()
            }
        }
        panel.onSettings = { [weak self] in
            self?.showSettingsPanel()
        }
        panel.onToggleCompact = { [weak self] in
            self?.calendarManager.model.toggleCompactMode()
        }
        panel.onHideUntilNextMeeting = { [weak self] in
            self?.calendarManager.model.hideUntilNextMeeting()
        }
        panel.onHideUntilFourAM = { [weak self] in
            self?.calendarManager.model.hide(until: CountdownModel.nextFourAM(after: Date()))
        }
        panel.onChooseHideTime = { [weak self] in
            self?.showHideUntilPanel()
        }
        panel.onPositionChange = { [weak self] in
            guard let self, let panel = self.overlayPanel else { return }
            self.panelPlacement.record(frame: panel.frame)
        }
        self.overlayPanel = panel
        panel.ensureOnScreen()
        let restoredOrigin = OverlayPosition.restore() != nil ? panel.frame.origin : nil
        panelPlacement = OverlayFramePlacement(initialFrame: panel.frame, restoredOrigin: restoredOrigin)

        // Apply the effective compact mode based on current display configuration.
        // This may update `compactMode`, which the observer will pick up on the next tick.
        calendarManager.model.applyEffectiveMode(
            hasExternalDisplay: DisplayDetection.hasExternalDisplay()
        )

        // Initialise change-tracking state for the observation handler.
        lastAutoReposition = calendarManager.model.autoReposition
        lastRepositionCorner = calendarManager.model.repositionCorner

        // If auto-reposition is on, corner placement takes precedence over any
        // saved manual position. Snap the panel and re-anchor the placement so
        // subsequent content-size changes pin to the correct corner.
        if calendarManager.model.autoReposition {
            panel.positionInCorner(calendarManager.model.repositionCorner)
            panelPlacement.setAnchor(
                calendarManager.model.repositionCorner,
                currentFrame: panel.frame
            )
        }

        NotificationCenter.default.addObserver(
            self, selector: #selector(screenDidChange),
            name: NSApplication.didChangeScreenParametersNotification, object: nil
        )

        #if DEBUG
        if isOverlayPreview {
            setupOverlayPreview()
            updatePanel()
            observeOverlayState()
            return
        }
        #endif

        if calendarManager.isSignedIn {
            calendarManager.startPolling()
        }

        updatePanel()
        observeOverlayState()
    }

    @objc private func screenDidChange(_ notification: Notification) {
        guard let panel = overlayPanel else { return }
        let model = calendarManager.model

        // Auto mode may need to switch based on new display configuration.
        model.applyEffectiveMode(hasExternalDisplay: DisplayDetection.hasExternalDisplay())

        if model.autoReposition {
            panel.positionInCorner(model.repositionCorner)
            panelPlacement.setAnchor(model.repositionCorner, currentFrame: panel.frame)
        } else {
            panel.ensureOnScreen()
            panelPlacement.record(frame: panel.frame)
        }
    }

    private func observeOverlayState() {
        withObservationTracking {
            _ = calendarManager.isSignedIn
            _ = calendarManager.model.shouldShowOverlay
            _ = calendarManager.model.showingEventDetails
            _ = calendarManager.model.isIdle
            _ = calendarManager.model.isLoading
            _ = calendarManager.model.compactMode
            _ = calendarManager.model.isShowingMeetingProgress
            _ = calendarManager.model.sizeMode
            _ = calendarManager.model.autoReposition
            _ = calendarManager.model.repositionCorner
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.handleModelChange()
                self?.observeOverlayState()
            }
        }
    }

    @MainActor
    private func handleModelChange() {
        let model = calendarManager.model
        guard let panel = overlayPanel else {
            updatePanel()
            return
        }

        // Keep effective compactMode in sync with sizeMode + display state.
        model.applyEffectiveMode(hasExternalDisplay: DisplayDetection.hasExternalDisplay())

        let autoRepositionChanged = model.autoReposition != lastAutoReposition
        let cornerChanged = model.repositionCorner != lastRepositionCorner

        if autoRepositionChanged || (model.autoReposition && cornerChanged) {
            if model.autoReposition {
                panel.positionInCorner(model.repositionCorner)
                panelPlacement.setAnchor(model.repositionCorner, currentFrame: panel.frame)
            } else {
                // Auto-reposition just turned off — return to default top-left anchoring
                // using wherever the panel currently is as the reference point.
                panelPlacement.setAnchor(.topLeft, currentFrame: panel.frame)
            }
        }

        lastAutoReposition = model.autoReposition
        lastRepositionCorner = model.repositionCorner

        updatePanel()
    }

    #if DEBUG
    /// Drives the overlay with a fixed pair of events instead of Google Calendar, so
    /// the countdown circle and meeting bar can be inspected without signing in.
    /// `PREVIEW_MODE=compact` switches size; `PREVIEW_BAR=off` hides the meeting bar.
    private func setupOverlayPreview() {
        calendarManager.isSignedIn = true

        let model = calendarManager.model
        // A hide left behind by an earlier preview would leave nothing to inspect.
        model.showNow()
        model.sizeMode = ProcessInfo.processInfo.environment["PREVIEW_MODE"] == "compact"
            ? .compact : .standard
        model.showingEventDetails = true
        model.showMeetingProgress = ProcessInfo.processInfo.environment["PREVIEW_BAR"] != "off"

        // A meeting a quarter of the way through, and the next one 12 minutes out.
        // `PREVIEW_NEXT=none` drops the upcoming meeting, leaving the idle grey dot
        // beside a bar for the meeting still under way.
        let currentStart = Date().addingTimeInterval(-15 * 60)
        var events = [
            CalendarEvent(
                id: "current",
                summary: "Sprint planning",
                startTime: currentStart,
                endTime: currentStart.addingTimeInterval(60 * 60),
                hasOtherAttendees: true
            )
        ]
        if ProcessInfo.processInfo.environment["PREVIEW_NEXT"] != "none" {
            events.append(
                CalendarEvent(
                    id: "next",
                    summary: "Design review",
                    startTime: Date().addingTimeInterval(12 * 60),
                    endTime: Date().addingTimeInterval(42 * 60),
                    hasOtherAttendees: true
                )
            )
        }
        model.setEvents(events)
        model.updateState()

        Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.calendarManager.model.updateState() }
        }

        // Ignore any saved position so the whole panel is visible for inspection.
        overlayPanel?.positionInCorner(.topLeft)
        if let panel = overlayPanel {
            panelPlacement.setAnchor(.topLeft, currentFrame: panel.frame)
        }

        // Give the panel a moment to measure its content, then report where it
        // landed in the screencapture coordinate system.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self, let panel = self.overlayPanel else { return }
            Self.logPreviewRect("PREVIEW_RECT", frame: panel.frame)

            // `PREVIEW_PICKER=on` also opens the "Hide until…" window.
            if ProcessInfo.processInfo.environment["PREVIEW_PICKER"] == "on" {
                self.showHideUntilPanel()
                if let picker = self.hideUntilPanel {
                    Self.logPreviewRect("PICKER_RECT", frame: picker.frame)
                }
            }

            // `PREVIEW_MENU=on` also opens the right-click menu over the circle.
            if ProcessInfo.processInfo.environment["PREVIEW_MENU"] == "on" {
                let centre = NSPoint(x: panel.frame.width / 2, y: panel.frame.height / 2)
                panel.contextMenu().popUp(positioning: nil, at: centre, in: panel.contentView)
            }
        }
    }

    private static func logPreviewRect(_ label: String, frame: CGRect) {
        // The screencapture origin is the top-left of the whole desktop, which
        // is the top of whichever screen reaches highest.
        let desktopMaxY = NSScreen.screens.map(\.frame.maxY).max() ?? 0
        let topY = desktopMaxY - frame.maxY
        FileHandle.standardError.write(
            "\(label) \(Int(frame.minX)) \(Int(topY)) \(Int(frame.width)) \(Int(frame.height))\n"
                .data(using: .utf8)!
        )
    }

    private var settingsPreviewWindow: NSWindow?

    private static let previewCalendars: [CalendarInfo] = [
        CalendarInfo(id: "1", summary: "Work", backgroundColor: "#4285F4"),
        CalendarInfo(id: "2", summary: "Personal", backgroundColor: "#34A853"),
        CalendarInfo(id: "3", summary: "Side projects", backgroundColor: "#FBBC04"),
        CalendarInfo(id: "4", summary: "Travel", backgroundColor: "#EA4335"),
        CalendarInfo(id: "5", summary: "Family", backgroundColor: "#A142F4"),
        CalendarInfo(id: "6", summary: "Football fixtures", backgroundColor: "#16A765"),
        CalendarInfo(id: "7", summary: "Birthdays", backgroundColor: "#F09300"),
        CalendarInfo(id: "8", summary: "UK Holidays", backgroundColor: "#7BD148"),
        CalendarInfo(id: "9", summary: "Reading group", backgroundColor: "#B99AFF"),
        CalendarInfo(id: "10", summary: "Gym", backgroundColor: "#FA573C"),
        CalendarInfo(id: "11", summary: "Travel — Mum", backgroundColor: "#FF7537"),
        CalendarInfo(id: "12", summary: "Volunteering", backgroundColor: "#42D692"),
    ]

    private func setupSettingsPreview() {
        NSApp.setActivationPolicy(.regular)

        let state = ProcessInfo.processInfo.environment["PREVIEW_STATE"] ?? "empty"
        calendarManager.model.showNow()

        calendarManager.config = Config(clientID: "preview", clientSecret: "preview")

        switch state {
        case "signed-out":
            calendarManager.isSignedIn = false
            calendarManager.setPreviewCalendars([])
        case "with-event":
            calendarManager.isSignedIn = true
            calendarManager.setPreviewCalendars(Self.previewCalendars)
            calendarManager.model.nextEvent = CalendarEvent(
                id: "preview-event",
                summary: "Sprint planning",
                startTime: Date().addingTimeInterval(8 * 60),
                endTime: Date().addingTimeInterval(38 * 60),
                hasOtherAttendees: true
            )
        case "hidden":
            calendarManager.isSignedIn = true
            calendarManager.setPreviewCalendars(Self.previewCalendars)
            calendarManager.model.hide(until: CountdownModel.nextFourAM(after: Date()))
        case "hidden-next-meeting":
            calendarManager.isSignedIn = true
            calendarManager.setPreviewCalendars(Self.previewCalendars)
            calendarManager.model.hideUntilNextMeeting()
        case "update-ready":
            calendarManager.isSignedIn = true
            calendarManager.setPreviewCalendars(Self.previewCalendars)
            updateManager.updateDownloaded(version: "9.9.9", install: {})
            if let prompt = updateManager.promptPanel {
                Self.logPreviewRect("PROMPT_RECT", frame: prompt.frame)
            }
        case "no-config":
            calendarManager.config = nil
            calendarManager.isSignedIn = false
            calendarManager.setPreviewCalendars([])
        default: // "empty"
            calendarManager.isSignedIn = true
            calendarManager.setPreviewCalendars(Self.previewCalendars)
        }

        if let tab = ProcessInfo.processInfo.environment["PREVIEW_TAB"].flatMap(SettingsTab.init(rawValue:)) {
            tab.save()
        }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 340, height: 500),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "Settings Preview · \(state)"
        let hostingView = NSHostingView(
            rootView: SettingsView(manager: calendarManager, updateManager: updateManager)
        )
        window.contentView = hostingView
        window.setContentSize(hostingView.fittingSize)

        if let screen = NSScreen.main {
            let visible = screen.visibleFrame
            let size = window.frame.size
            let origin = NSPoint(
                x: visible.minX + 60,
                y: visible.maxY - size.height - 60
            )
            window.setFrameOrigin(origin)
        }

        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        // Log the actual rect using top-left origin in the global display coordinate
        // system so a screencapture -R command can target it directly.
        if let screen = NSScreen.main {
            let frame = window.frame
            let topY = screen.frame.maxY - frame.maxY
            FileHandle.standardError.write(
                "PREVIEW_RECT \(Int(frame.minX)) \(Int(topY)) \(Int(frame.width)) \(Int(frame.height))\n".data(using: .utf8)!
            )
        }

        settingsPreviewWindow = window
    }
    #endif

    private func showSettingsPanel() {
        if let existing = settingsPanel, existing.isVisible {
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 280, height: 400),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        panel.title = "Countdown Settings"
        panel.contentView = NSHostingView(rootView: SettingsView(manager: calendarManager, updateManager: updateManager))
        panel.center()
        panel.isReleasedWhenClosed = false
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        settingsPanel = panel
    }

    private func showHideUntilPanel() {
        if let existing = hideUntilPanel, existing.isVisible {
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 280, height: 320),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        panel.title = "Hide Countdown"
        let picker = HideUntilPickerView(
            initialDate: CountdownModel.nextFourAM(after: Date()),
            onHide: { [weak self, weak panel] date in
                self?.calendarManager.model.hide(until: date)
                panel?.close()
            },
            onCancel: { [weak panel] in
                panel?.close()
            }
        )
        let hostingView = NSHostingView(rootView: picker)
        panel.contentView = hostingView
        panel.setContentSize(hostingView.fittingSize)
        panel.center()
        panel.isReleasedWhenClosed = false
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        hideUntilPanel = panel
    }

    private func updatePanel() {
        guard let panel = overlayPanel else { return }

        if calendarManager.model.shouldShowOverlay {
            let layoutState = OverlayLayoutState(model: calendarManager.model)
            transitionState.prepare(for: layoutState)
            panel.isCompact = layoutState.mode == .compact
            panel.alphaValue = 1

            if OverlayPresentationDecision.shouldHoldCurrentFrame(
                transitionState: transitionState,
                cache: measurementCache,
                targetState: layoutState
            ) {
                panel.ignoresMouseEvents = false
                panel.orderFront(nil)
                return
            }

            let size = measurementCache.size(for: layoutState)
            panel.setFrame(panelPlacement.frame(for: size), display: true)
            panel.ensureOnScreen()
            panelPlacement.record(frame: panel.frame)

            panel.ignoresMouseEvents = false
            panel.orderFront(nil)
        } else {
            panel.ignoresMouseEvents = true
            panel.orderOut(nil)
        }
    }
}

enum OverlayLayout {
    static let standardWidth: CGFloat = 200
    static let standardFallbackHeight: CGFloat = 200
    static let standardMinimumMeasuredHeight: CGFloat = 110
    static let compactFallbackWidth: CGFloat = 400
    static let compactFallbackHeight: CGFloat = 36
    static let compactMinimumMeasuredWidth: CGFloat = 44
    static let compactMinimumMeasuredHeight: CGFloat = 36

    static func normalizedSize(_ measured: CGFloat) -> CGFloat {
        measured.rounded(.up)
    }

    static func shouldApplyMeasuredSize(current: CGFloat, measured: CGFloat) -> Bool {
        let normalized = normalizedSize(measured)
        guard normalized > 0 else { return false }
        return normalized != current
    }
}

enum OverlayDisplayMode: Equatable {
    case standard
    case compact
}

struct OverlayLayoutState: Hashable, Equatable {
    let mode: OverlayDisplayMode
    let showsEventDetails: Bool
    let showsCompactMinutes: Bool
    let showsEmptyMessage: Bool
    let showsMeetingProgress: Bool

    init(
        mode: OverlayDisplayMode,
        showsEventDetails: Bool,
        showsCompactMinutes: Bool,
        showsEmptyMessage: Bool = false,
        showsMeetingProgress: Bool = false
    ) {
        self.mode = mode
        self.showsEventDetails = showsEventDetails
        self.showsCompactMinutes = showsCompactMinutes
        self.showsEmptyMessage = showsEmptyMessage
        self.showsMeetingProgress = showsMeetingProgress
    }

    init(model: CountdownModel) {
        let mode: OverlayDisplayMode = model.compactMode ? .compact : .standard
        self.mode = mode
        self.showsEventDetails = model.showingEventDetails && model.displayedEvent != nil
        self.showsCompactMinutes = mode == .compact && !model.isLoading && !model.isIdle
        self.showsEmptyMessage = model.shouldShowEmptyMessage
        self.showsMeetingProgress = model.isShowingMeetingProgress
    }

    static func defaultState(for mode: OverlayDisplayMode) -> OverlayLayoutState {
        OverlayLayoutState(mode: mode, showsEventDetails: false, showsCompactMinutes: false, showsEmptyMessage: false)
    }
}

enum OverlayMeasurementAxis {
    case height
    case width
}

enum OverlayMeasurementValidation {
    static func isValid(_ measured: CGFloat, for state: OverlayLayoutState, axis: OverlayMeasurementAxis) -> Bool {
        isValid(measured, for: state.mode, axis: axis)
    }

    static func isValid(_ measured: CGFloat, for mode: OverlayDisplayMode, axis: OverlayMeasurementAxis) -> Bool {
        let normalized = OverlayLayout.normalizedSize(measured)
        guard normalized > 0 else { return false }

        let minimum: CGFloat
        switch (mode, axis) {
        case (.standard, .height):
            minimum = OverlayLayout.standardMinimumMeasuredHeight
        case (.standard, .width):
            minimum = OverlayLayout.standardWidth
        case (.compact, .height):
            minimum = OverlayLayout.compactMinimumMeasuredHeight
        case (.compact, .width):
            minimum = OverlayLayout.compactMinimumMeasuredWidth
        }

        return normalized >= minimum
    }
}

struct OverlayMeasurementCache {
    private var heights: [OverlayLayoutState: CGFloat] = [:]
    private var widths: [OverlayLayoutState: CGFloat] = [:]

    mutating func applyHeight(_ measured: CGFloat, for state: OverlayLayoutState) -> Bool {
        guard OverlayMeasurementValidation.isValid(measured, for: state, axis: .height) else { return false }
        let current = heights[state] ?? 0
        guard OverlayLayout.shouldApplyMeasuredSize(current: current, measured: measured) else { return false }

        heights[state] = OverlayLayout.normalizedSize(measured)
        return true
    }

    mutating func applyHeight(_ measured: CGFloat, for mode: OverlayDisplayMode) -> Bool {
        applyHeight(measured, for: .defaultState(for: mode))
    }

    mutating func applyWidth(_ measured: CGFloat, for state: OverlayLayoutState) -> Bool {
        guard state.mode == .compact else { return false }
        guard OverlayMeasurementValidation.isValid(measured, for: state, axis: .width) else { return false }
        let current = widths[state] ?? 0
        guard OverlayLayout.shouldApplyMeasuredSize(current: current, measured: measured) else { return false }

        widths[state] = OverlayLayout.normalizedSize(measured)
        return true
    }

    mutating func applyWidth(_ measured: CGFloat, for mode: OverlayDisplayMode) -> Bool {
        applyWidth(measured, for: .defaultState(for: mode))
    }

    func hasMeasuredSize(for state: OverlayLayoutState) -> Bool {
        switch state.mode {
        case .standard:
            (heights[state] ?? 0) > 0
        case .compact:
            (heights[state] ?? 0) > 0 && (widths[state] ?? 0) > 0
        }
    }

    func hasMeasuredSize(for mode: OverlayDisplayMode) -> Bool {
        hasMeasuredSize(for: .defaultState(for: mode))
    }

    func size(for state: OverlayLayoutState) -> CGSize {
        switch state.mode {
        case .standard:
            let height = (heights[state] ?? 0) > 0 ? heights[state]! : OverlayLayout.standardFallbackHeight
            return CGSize(width: OverlayLayout.standardWidth, height: height)
        case .compact:
            let width = (widths[state] ?? 0) > 0 ? widths[state]! : OverlayLayout.compactFallbackWidth
            let height = (heights[state] ?? 0) > 0 ? heights[state]! : OverlayLayout.compactFallbackHeight
            return CGSize(width: width, height: height)
        }
    }

    func size(for mode: OverlayDisplayMode) -> CGSize {
        size(for: .defaultState(for: mode))
    }
}

struct OverlayTransitionState {
    private(set) var presentedState: OverlayLayoutState
    private(set) var pendingState: OverlayLayoutState?
    private var pendingHeightSeen = false
    private var pendingWidthSeen = false

    init() {
        self.init(initialState: .defaultState(for: .standard))
    }

    init(initialState: OverlayLayoutState) {
        self.presentedState = initialState
    }

    init(initialMode: OverlayDisplayMode) {
        self.init(initialState: .defaultState(for: initialMode))
    }

    mutating func prepare(for targetState: OverlayLayoutState) {
        if targetState == presentedState {
            pendingState = nil
            pendingHeightSeen = false
            pendingWidthSeen = false
            return
        }

        guard pendingState != targetState else { return }
        pendingState = targetState
        pendingHeightSeen = false
        pendingWidthSeen = false
    }

    mutating func prepare(for targetMode: OverlayDisplayMode) {
        prepare(for: .defaultState(for: targetMode))
    }

    mutating func registerMeasurement(for state: OverlayLayoutState, axis: OverlayMeasurementAxis) -> Bool {
        guard pendingState == state else { return false }

        switch axis {
        case .height:
            pendingHeightSeen = true
        case .width:
            pendingWidthSeen = true
        }

        let transitionReady: Bool
        switch state.mode {
        case .standard:
            transitionReady = pendingHeightSeen
        case .compact:
            transitionReady = pendingHeightSeen && pendingWidthSeen
        }

        guard transitionReady else { return false }
        presentedState = state
        pendingState = nil
        pendingHeightSeen = false
        pendingWidthSeen = false
        return true
    }

    mutating func registerMeasurement(for mode: OverlayDisplayMode, axis: OverlayMeasurementAxis) -> Bool {
        registerMeasurement(for: .defaultState(for: mode), axis: axis)
    }

    var presentedMode: OverlayDisplayMode {
        presentedState.mode
    }

    var pendingMode: OverlayDisplayMode? {
        pendingState?.mode
    }

    var isAwaitingMeasurement: Bool {
        pendingState != nil
    }
}

enum OverlayMeasurementRouter {
    static func handle(
        value: CGFloat,
        state: OverlayLayoutState,
        axis: OverlayMeasurementAxis,
        cache: inout OverlayMeasurementCache,
        transitionState: inout OverlayTransitionState
    ) -> Bool {
        guard OverlayMeasurementValidation.isValid(value, for: state, axis: axis) else { return false }

        let sizeChanged: Bool
        switch axis {
        case .height:
            sizeChanged = cache.applyHeight(value, for: state)
        case .width:
            sizeChanged = cache.applyWidth(value, for: state)
        }

        let transitionCompleted = transitionState.registerMeasurement(for: state, axis: axis)
        return transitionCompleted
            || (sizeChanged && !transitionState.isAwaitingMeasurement && transitionState.presentedState == state)
    }

    static func handle(
        value: CGFloat,
        mode: OverlayDisplayMode,
        axis: OverlayMeasurementAxis,
        cache: inout OverlayMeasurementCache,
        transitionState: inout OverlayTransitionState
    ) -> Bool {
        handle(
            value: value,
            state: .defaultState(for: mode),
            axis: axis,
            cache: &cache,
            transitionState: &transitionState
        )
    }
}

enum OverlayPresentationDecision {
    static func shouldHoldCurrentFrame(
        transitionState: OverlayTransitionState,
        cache: OverlayMeasurementCache,
        targetState: OverlayLayoutState
    ) -> Bool {
        transitionState.isAwaitingMeasurement && !cache.hasMeasuredSize(for: targetState)
    }

    static func shouldHoldCurrentFrame(
        transitionState: OverlayTransitionState,
        cache: OverlayMeasurementCache,
        targetMode: OverlayDisplayMode
    ) -> Bool {
        shouldHoldCurrentFrame(
            transitionState: transitionState,
            cache: cache,
            targetState: .defaultState(for: targetMode)
        )
    }
}

private struct OverlayMeasurement: Equatable {
    let state: OverlayLayoutState
    let value: CGFloat
}

private struct ContentHeightKey: PreferenceKey {
    nonisolated(unsafe) static var defaultValue: OverlayMeasurement?
    static func reduce(value: inout OverlayMeasurement?, nextValue: () -> OverlayMeasurement?) {
        value = nextValue() ?? value
    }
}

private struct ContentWidthKey: PreferenceKey {
    nonisolated(unsafe) static var defaultValue: OverlayMeasurement?
    static func reduce(value: inout OverlayMeasurement?, nextValue: () -> OverlayMeasurement?) {
        value = nextValue() ?? value
    }
}

struct OverlayContent: View {
    @Bindable var manager: CalendarManager
    var onContentHeight: ((OverlayLayoutState, CGFloat) -> Void)?
    var onContentWidth: ((OverlayLayoutState, CGFloat) -> Void)?

    private var timeFormatter: DateFormatter {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }

    private var currentLayoutState: OverlayLayoutState {
        OverlayLayoutState(model: manager.model)
    }

    /// Two rows are too tall for a capsule — its rounded ends become semicircles
    /// that waste horizontal space at both edges.
    private var compactBackgroundShape: AnyShape {
        manager.model.isShowingMeetingProgress
            ? AnyShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            : AnyShape(Capsule())
    }

    var body: some View {
        Group {
            if manager.model.shouldShowOverlay {
                if manager.model.compactMode {
                    compactLayout
                } else {
                    standardLayout
                }
            }
        }
        .onPreferenceChange(ContentHeightKey.self) { measurement in
            guard let measurement else { return }
            onContentHeight?(measurement.state, measurement.value)
        }
        .onPreferenceChange(ContentWidthKey.self) { measurement in
            guard let measurement else { return }
            onContentWidth?(measurement.state, measurement.value)
        }
        .background(.clear)
    }

    @ViewBuilder
    private var standardLayout: some View {
        VStack(spacing: 4) {
            CircleView(
                minutesRemaining: manager.model.minutesRemaining,
                colourProgress: manager.model.colourProgress,
                isFlashing: manager.model.isFlashing,
                isIdle: manager.model.isIdle,
                isLoading: manager.model.isLoading,
                isDisconnected: !manager.isSignedIn,
                ringProgress: manager.model.ringProgress
            )

            if manager.model.isShowingMeetingProgress {
                MeetingProgressBar(
                    progress: manager.model.meetingProgress,
                    minutesRemaining: manager.model.meetingMinutesRemaining
                )
            }

            if manager.model.showingEventDetails, let event = manager.model.displayedEvent {
                eventDetailsBox(event: event)
            } else if manager.model.shouldShowEmptyMessage {
                emptyMessageBox()
            }
        }
        .frame(width: OverlayLayout.standardWidth)
        .background(GeometryReader { geo in
            Color.clear.preference(
                key: ContentHeightKey.self,
                value: OverlayMeasurement(state: currentLayoutState, value: geo.size.height)
            )
        })
        .frame(maxHeight: .infinity, alignment: .top)
    }

    @ViewBuilder
    private var compactLayout: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                CircleView(
                    minutesRemaining: manager.model.minutesRemaining,
                    colourProgress: manager.model.colourProgress,
                    isFlashing: manager.model.isFlashing,
                    isIdle: manager.model.isIdle,
                    isLoading: manager.model.isLoading,
                    isDisconnected: !manager.isSignedIn,
                    ringProgress: manager.model.ringProgress,
                    compact: true
                )

                if !manager.model.isLoading && !manager.model.isIdle {
                    Text("\(manager.model.minutesRemaining)")
                        .font(.system(size: 14, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                }

                if manager.model.showingEventDetails, let event = manager.model.displayedEvent {
                    Text("\(event.summary) – \(timeFormatter.string(from: event.startTime))")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.white.opacity(0.9))
                        .lineLimit(1)
                } else if manager.model.shouldShowEmptyMessage {
                    Text("No upcoming meetings")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.white.opacity(0.7))
                        .lineLimit(1)
                }
            }

            if manager.model.isShowingMeetingProgress {
                MeetingProgressBar(
                    progress: manager.model.meetingProgress,
                    minutesRemaining: manager.model.meetingMinutesRemaining,
                    compact: true
                )
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .fixedSize(horizontal: true, vertical: false)
        .background(.black.opacity(0.7), in: compactBackgroundShape)
        .background(GeometryReader { geo in
            Color.clear
                .preference(
                    key: ContentHeightKey.self,
                    value: OverlayMeasurement(state: currentLayoutState, value: geo.size.height)
                )
                .preference(
                    key: ContentWidthKey.self,
                    value: OverlayMeasurement(state: currentLayoutState, value: geo.size.width)
                )
        })
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func emptyMessageBox() -> some View {
        Text("No upcoming meetings")
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(.white.opacity(0.7))
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(.black.opacity(0.7), in: RoundedRectangle(cornerRadius: 8))
    }

    @ViewBuilder
    private func eventDetailsBox(event: CalendarEvent) -> some View {
        VStack(spacing: 2) {
            Text(event.summary)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white)
                .lineLimit(2)
                .multilineTextAlignment(.center)
            Text("\(timeFormatter.string(from: event.startTime)) – \(timeFormatter.string(from: event.endTime))")
                .font(.system(size: 11))
                .foregroundStyle(.white.opacity(0.7))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.black.opacity(0.7), in: RoundedRectangle(cornerRadius: 8))
    }
}
