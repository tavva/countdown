// ABOUTME: Central model tracking the next calendar event and countdown display state.
// ABOUTME: Computes colour, flash state, and visibility based on time remaining.

import Foundation
import Observation

enum SizeMode: Int {
    case standard = 0
    case compact = 1
    case auto = 2
}

enum ScreenCorner: Int {
    case topLeft = 0
    case topRight = 1
    case bottomLeft = 2
    case bottomRight = 3
}

@Observable
final class CountdownModel {
    private let defaults: UserDefaults

    var nextEvent: CalendarEvent?
    var displayedEvent: CalendarEvent? { isIdle ? nil : nextEvent }
    var shouldShowEmptyMessage: Bool { isIdle && !isLoading && showingEventDetails }
    var meetingsOnly: Bool {
        didSet { defaults.set(meetingsOnly, forKey: DefaultsKey.meetingsOnly) }
    }
    var hideDeclinedEvents: Bool {
        didSet { defaults.set(hideDeclinedEvents, forKey: DefaultsKey.hideDeclinedEvents) }
    }
    /// When true, filters out non-meeting Google Calendar event types
    /// (tasks, birthdays, out-of-office, working location, Gmail-extracted
    /// events). Keeps `default` and `focusTime` events.
    var hideTasksAndBirthdays: Bool {
        didSet { defaults.set(hideTasksAndBirthdays, forKey: DefaultsKey.hideTasksAndBirthdays) }
    }
    /// When true, filters out Google Calendar `focusTime` events.
    var hideFocusTime: Bool {
        didSet { defaults.set(hideFocusTime, forKey: DefaultsKey.hideFocusTime) }
    }
    /// When true, shows a bar tracking how much of the meeting you are
    /// currently in is left, independently of the countdown to the next event.
    var showMeetingProgress: Bool {
        didSet { defaults.set(showMeetingProgress, forKey: DefaultsKey.showMeetingProgress) }
    }

    /// When set and still in the future, the overlay stays hidden until then,
    /// however near the next event is. Cleared by `updateState()` once it passes.
    private(set) var hiddenUntil: Date? = nil {
        didSet { defaults.set(hiddenUntil, forKey: DefaultsKey.hiddenUntil) }
    }
    /// When true, the overlay stays hidden until there is a meeting to count
    /// down to other than `skippedMeeting`. Only the next hour of events is
    /// fetched, so when that will be is usually not known in advance.
    private(set) var isHiddenUntilNextMeeting: Bool = false {
        didSet { defaults.set(isHiddenUntilNextMeeting, forKey: DefaultsKey.hiddenUntilNextMeeting) }
    }
    var isHidden: Bool { hiddenUntil != nil || isHiddenUntilNextMeeting }

    private(set) var shouldShowOverlay: Bool = true
    private(set) var minutesRemaining: Int = 0
    private(set) var colourProgress: Double = 0.0  // 0 = green (60 min), 1 = red (0 min)
    private(set) var isFlashing: Bool = false
    private(set) var isIdle: Bool = false
    private(set) var isLoading: Bool = true
    private(set) var ringProgress: Double = 0.0  // 0 = no ring, 1 = full ring

    /// The meeting currently under way, i.e. started and not yet ended. Unrelated
    /// to `nextEvent`, which is whatever the dot is counting down to.
    private(set) var currentEvent: CalendarEvent?
    private(set) var meetingMinutesRemaining: Int = 0
    private(set) var meetingProgress: Double = 0.0  // 1 = just started, 0 = ending now
    private(set) var isShowingMeetingProgress: Bool = false

    // Effective state — derived from sizeMode + current display configuration.
    // Production code should route changes through sizeMode or applyEffectiveMode;
    // tests may set it directly to exercise layout logic.
    var compactMode: Bool = false

    var sizeMode: SizeMode {
        didSet {
            defaults.set(sizeMode.rawValue, forKey: DefaultsKey.sizeMode)
            switch sizeMode {
            case .standard: compactMode = false
            case .compact: compactMode = true
            case .auto: break  // AppDelegate calls applyEffectiveMode via observation
            }
        }
    }

    var autoReposition: Bool {
        didSet { defaults.set(autoReposition, forKey: DefaultsKey.autoReposition) }
    }

    var repositionCorner: ScreenCorner {
        didSet { defaults.set(repositionCorner.rawValue, forKey: DefaultsKey.repositionCorner) }
    }

    var showingEventDetails: Bool {
        didSet { defaults.set(showingEventDetails, forKey: DefaultsKey.showingEventDetails) }
    }

    static let nonMeetingEventTypes: Set<String> = [
        "task", "birthday", "fromGmail", "outOfOffice", "workingLocation",
    ]

    private var events: [CalendarEvent] = []
    private var dismissedEventID: String?
    private var flashAcknowledgedEventID: String?

    /// The meeting being counted down to when the overlay was hidden until the
    /// next one. The start time is part of its identity, so moving the meeting
    /// to another time stops it being skipped.
    private struct SkippedMeeting: Equatable {
        let id: String
        let startTime: Date
    }
    private var skippedMeeting: SkippedMeeting? {
        didSet {
            defaults.set(skippedMeeting?.id, forKey: DefaultsKey.skippedMeetingID)
            defaults.set(skippedMeeting?.startTime, forKey: DefaultsKey.skippedMeetingStart)
        }
    }

    init(defaults: UserDefaults = .app) {
        self.defaults = defaults
        self.meetingsOnly = defaults.bool(forKey: DefaultsKey.meetingsOnly)
        if defaults.object(forKey: DefaultsKey.hideDeclinedEvents) == nil {
            self.hideDeclinedEvents = true
        } else {
            self.hideDeclinedEvents = defaults.bool(forKey: DefaultsKey.hideDeclinedEvents)
        }

        self.hideTasksAndBirthdays = defaults.bool(forKey: DefaultsKey.hideTasksAndBirthdays)
        self.hideFocusTime = defaults.bool(forKey: DefaultsKey.hideFocusTime)
        self.showMeetingProgress = defaults.bool(forKey: DefaultsKey.showMeetingProgress)

        // Migrate: if sizeMode isn't set but legacy compactMode is, derive sizeMode from it.
        let resolvedMode: SizeMode
        if defaults.object(forKey: DefaultsKey.sizeMode) != nil {
            resolvedMode = SizeMode(rawValue: defaults.integer(forKey: DefaultsKey.sizeMode)) ?? .standard
        } else if defaults.object(forKey: DefaultsKey.compactMode) != nil {
            resolvedMode = defaults.bool(forKey: DefaultsKey.compactMode) ? .compact : .standard
        } else {
            resolvedMode = .standard
        }
        self.sizeMode = resolvedMode
        // Persist migrated value so the didSet-free init path still writes it.
        defaults.set(resolvedMode.rawValue, forKey: DefaultsKey.sizeMode)

        self.autoReposition = defaults.bool(forKey: DefaultsKey.autoReposition)
        self.repositionCorner = ScreenCorner(rawValue: defaults.integer(forKey: DefaultsKey.repositionCorner)) ?? .topLeft

        // Set initial compactMode to match non-auto sizeMode. Auto mode is applied
        // by AppDelegate after init once NSScreen is available.
        switch resolvedMode {
        case .standard: self.compactMode = false
        case .compact: self.compactMode = true
        case .auto: self.compactMode = false  // placeholder, replaced on applyEffectiveMode
        }

        if defaults.object(forKey: DefaultsKey.showingEventDetails) == nil {
            self.showingEventDetails = true
        } else {
            self.showingEventDetails = defaults.bool(forKey: DefaultsKey.showingEventDetails)
        }

        if let stored = defaults.object(forKey: DefaultsKey.hiddenUntil) as? Date, stored > Date() {
            self.hiddenUntil = stored
            self.shouldShowOverlay = false
        } else {
            defaults.removeObject(forKey: DefaultsKey.hiddenUntil)
        }

        if defaults.bool(forKey: DefaultsKey.hiddenUntilNextMeeting) {
            self.isHiddenUntilNextMeeting = true
            self.shouldShowOverlay = false
            if let id = defaults.string(forKey: DefaultsKey.skippedMeetingID),
               let start = defaults.object(forKey: DefaultsKey.skippedMeetingStart) as? Date {
                self.skippedMeeting = SkippedMeeting(id: id, startTime: start)
            }
        }
    }

    /// The first 4am after `date`: 4am today if it is still before then, else
    /// 4am tomorrow.
    static func nextFourAM(after date: Date, calendar: Calendar = .current) -> Date {
        calendar.nextDate(
            after: date,
            matching: DateComponents(hour: 4, minute: 0, second: 0),
            matchingPolicy: .nextTime
        )!
    }

    func setEvents(_ events: [CalendarEvent]) {
        isLoading = false
        self.events = events
        nextEvent = events.first { $0.startTime.timeIntervalSinceNow >= -5 * 60 }
    }

    /// Whether an event is one the user wants to see, per the event filters.
    func passesFilters(_ event: CalendarEvent) -> Bool {
        if meetingsOnly && !event.hasOtherAttendees { return false }
        if hideDeclinedEvents
            && (event.summary.hasPrefix("Declined:") || event.summary.hasPrefix("Cancelled:")) {
            return false
        }
        if hideTasksAndBirthdays && CountdownModel.nonMeetingEventTypes.contains(event.eventType ?? "") {
            return false
        }
        if hideFocusTime && event.eventType == "focusTime" { return false }
        return true
    }

    func toggleCompactMode() {
        if compactMode {
            sizeMode = .standard
            compactMode = false
        } else {
            sizeMode = .compact
            compactMode = true
        }
    }

    func applyEffectiveMode(hasExternalDisplay: Bool) {
        let newValue: Bool
        switch sizeMode {
        case .standard: newValue = false
        case .compact: newValue = true
        case .auto: newValue = !hasExternalDisplay
        }
        if compactMode != newValue {
            compactMode = newValue
        }
    }

    func toggleEventDetails() {
        showingEventDetails.toggle()
    }

    func acknowledgeFlash() {
        flashAcknowledgedEventID = nextEvent?.id
        isFlashing = false
    }

    func updateState() {
        updateMeetingProgress()

        if let hiddenUntil {
            if hiddenUntil > Date() {
                shouldShowOverlay = false
                isFlashing = false
                return
            }
            self.hiddenUntil = nil
        }

        if isHiddenUntilNextMeeting {
            guard let event = eventToCountDownTo, !isSkipped(event) else {
                shouldShowOverlay = false
                isFlashing = false
                return
            }
            endHide()
        }

        if isLoading {
            shouldShowOverlay = true
            return
        }

        guard let event = eventToCountDownTo else {
            setIdleOrHidden()
            return
        }

        let minutesUntil = event.startTime.timeIntervalSinceNow / 60.0

        shouldShowOverlay = true
        isIdle = false
        minutesRemaining = max(0, Int(ceil(minutesUntil)))
        ringProgress = max(0.0, minutesUntil / 60.0)

        if minutesUntil > 0 {
            let linear = 1.0 - (minutesUntil / 60.0)
            colourProgress = pow(linear, 2)
        } else {
            colourProgress = 1.0
        }
        colourProgress = min(1.0, max(0.0, colourProgress))

        let shouldFlash = minutesUntil < 1 && minutesUntil >= -5
        isFlashing = shouldFlash && flashAcknowledgedEventID != event.id
    }

    /// The next event, if the circle should be counting down to it now: it
    /// passes the filters, has not been dismissed, and starts within the next
    /// hour or started no more than five minutes ago.
    private var eventToCountDownTo: CalendarEvent? {
        guard let event = nextEvent, passesFilters(event), event.id != dismissedEventID else { return nil }
        let minutesUntil = event.startTime.timeIntervalSinceNow / 60.0
        return minutesUntil <= 60 && minutesUntil >= -5 ? event : nil
    }

    private func isSkipped(_ event: CalendarEvent) -> Bool {
        skippedMeeting == SkippedMeeting(id: event.id, startTime: event.startTime)
    }

    /// Whether a meeting is being counted down to or is under way, including
    /// while the overlay is hidden or the meeting bar is turned off.
    var isNearMeeting: Bool { eventToCountDownTo != nil || meetingInProgress != nil }

    /// The meeting under way. When meetings overlap the one ending soonest
    /// wins — that's the one you have to leave first.
    private var meetingInProgress: CalendarEvent? {
        let now = Date()
        return events
            .filter { $0.startTime <= now && $0.endTime > now }
            .filter { passesFilters($0) }
            .filter { $0.id != dismissedEventID }
            .min { $0.endTime < $1.endTime }
    }

    /// Picks the meeting under way and works out how much of it is left.
    private func updateMeetingProgress() {
        guard showMeetingProgress else {
            clearMeetingProgress()
            return
        }

        guard let meeting = meetingInProgress else {
            clearMeetingProgress()
            return
        }

        let now = Date()
        let remaining = meeting.endTime.timeIntervalSince(now)
        let duration = meeting.endTime.timeIntervalSince(meeting.startTime)

        currentEvent = meeting
        meetingMinutesRemaining = max(0, Int(ceil(remaining / 60.0)))
        meetingProgress = duration > 0 ? min(1.0, max(0.0, remaining / duration)) : 0
        if !isShowingMeetingProgress { isShowingMeetingProgress = true }
    }

    private func clearMeetingProgress() {
        currentEvent = nil
        meetingMinutesRemaining = 0
        meetingProgress = 0
        if isShowingMeetingProgress { isShowingMeetingProgress = false }
    }

    private func setIdleOrHidden() {
        ringProgress = 0
        shouldShowOverlay = true
        isIdle = true
        isFlashing = false
    }

    func hide(until date: Date) {
        endHide()
        hiddenUntil = date
        updateState()
    }

    /// Hides the overlay until there is another meeting to count down to,
    /// skipping the one it is counting down to now, if any.
    func hideUntilNextMeeting() {
        endHide()
        skippedMeeting = eventToCountDownTo.map { SkippedMeeting(id: $0.id, startTime: $0.startTime) }
        isHiddenUntilNextMeeting = true
        updateState()
    }

    func showNow() {
        endHide()
        updateState()
    }

    private func endHide() {
        hiddenUntil = nil
        isHiddenUntilNextMeeting = false
        skippedMeeting = nil
    }

    func dismiss() {
        dismissedEventID = nextEvent?.id
        shouldShowOverlay = false
        isFlashing = false
    }
}

private enum DefaultsKey {
    static let meetingsOnly = "meetingsOnly"
    static let hideDeclinedEvents = "hideDeclinedEvents"
    static let hideTasksAndBirthdays = "hideTasksAndBirthdays"
    static let hideFocusTime = "hideFocusTime"
    static let showMeetingProgress = "showMeetingProgress"
    static let compactMode = "compactMode"
    static let showingEventDetails = "showingEventDetails"
    static let sizeMode = "sizeMode"
    static let autoReposition = "autoReposition"
    static let repositionCorner = "repositionCorner"
    static let hiddenUntil = "hiddenUntil"
    static let hiddenUntilNextMeeting = "hiddenUntilNextMeeting"
    static let skippedMeetingID = "skippedMeetingID"
    static let skippedMeetingStart = "skippedMeetingStart"
}
