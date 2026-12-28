import Foundation
import AppKit

@MainActor
final class ActivityTracker {
    struct FocusedApplication {
        let name: String
        let processIdentifier: pid_t
    }

    var pollInterval: TimeInterval = 1.0
    var debounceWindow: TimeInterval = 3.0
    var minEntryDuration: TimeInterval = 3.0
    var idleThreshold: TimeInterval = 300.0 // 5 minutes

    // Callbacks
    var onEntryFinalized: ((ActivityEntry) -> Void)?

    private var timer: Timer?
    private var eventMonitor: Any?
    private var currentEntry: ActivityEntry?
    private var observationTask: Task<Void, Never>?
    private var observationID: UUID?

    // pending observation that's waiting to become stable
    private var pendingObservation: (app: String, title: String, firstSeen: Date)?

    // last user activity timestamp
    private var lastUserActivity: Date = Date()

    // for testability, inject a clock
    private let now: () -> Date
    private let focusedApplication: () -> FocusedApplication?
    private let windowTitle: @Sendable (pid_t) -> String

    init(
        now: @escaping () -> Date = { Date() },
        focusedApplication: @escaping () -> FocusedApplication? = {
            guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
            return FocusedApplication(name: app.localizedName ?? "Unknown", processIdentifier: app.processIdentifier)
        },
        windowTitle: @escaping @Sendable (pid_t) -> String = ActivityTracker.windowTitle
    ) {
        self.now = now
        self.focusedApplication = focusedApplication
        self.windowTitle = windowTitle
    }

    func start() {
        // start must be called from the main thread / main actor
        precondition(Thread.isMainThread, "ActivityTracker.start() must be called on the main thread")

        // Schedule the timer
        scheduleTimer()

        // Only add the global event monitor once
        if eventMonitor == nil {
            eventMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .leftMouseDown, .rightMouseDown, .keyDown]) { [weak self] _ in
                guard let self else { return }
                self.recordUserActivity(at: self.now())
            }
        }

        requestObservation(at: now(), initial: true)
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        observationID = nil
        observationTask?.cancel()
        observationTask = nil
        if let m = eventMonitor {
            NSEvent.removeMonitor(m)
            eventMonitor = nil
        }
    }

    private func scheduleTimer() {
        timer?.invalidate()
        let t = Timer.scheduledTimer(withTimeInterval: pollInterval, repeats: true) { [weak self] _ in
            // Ensure tick runs on the main actor
            Task { @MainActor in
                self?.tick()
            }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    /// Update the poll interval at runtime. If the tracker is running this will reschedule the timer.
    func setPollInterval(_ seconds: TimeInterval) {
        pollInterval = seconds
        if timer != nil {
            scheduleTimer()
        }
    }

    func recordUserActivity(at time: Date) {
        lastUserActivity = time
    }

    // Method useful for tests: observe an incoming state at a given time
    func observe(app: String, windowTitle: String, at time: Date) {
        lastUserActivity = time

        // If we don't have a current entry yet, start one immediately
        if currentEntry == nil {
            currentEntry = ActivityEntry(appName: app, windowTitle: windowTitle, startTime: time)
            pendingObservation = nil
            return
        }

        // If currently idle, and we get activity, finalize the idle entry and start a new one
        if let cur = currentEntry, cur.appName == "[IDLE]" {
            // finalize idle entry
            var finalized = cur
            finalized.endTime = time
            onEntryFinalized?(finalized)
            // start new entry immediately
            currentEntry = ActivityEntry(appName: app, windowTitle: windowTitle, startTime: time)
            pendingObservation = nil
            return
        }

        // if same as current, nothing to do
        if let cur = currentEntry, cur.appName == app && cur.windowTitle == windowTitle {
            pendingObservation = nil
            return
        }

        // if no pending or different pending, set pending
        if pendingObservation == nil || pendingObservation!.app != app || pendingObservation!.title != windowTitle {
            pendingObservation = (app: app, title: windowTitle, firstSeen: time)
            return
        }

        // pending exists and matches current observation; check stability
        if let pending = pendingObservation, time.timeIntervalSince(pending.firstSeen) >= debounceWindow {
            // commit the change: finalize currentEntry and start new
            if var cur = currentEntry {
                cur.endTime = time
                // only finalize if duration meets min threshold
                if let dur = cur.durationSeconds, dur >= minEntryDuration {
                    onEntryFinalized?(cur)
                }
            }
            currentEntry = ActivityEntry(appName: pending.app, windowTitle: pending.title, startTime: time)
            pendingObservation = nil
        }
    }

    @MainActor func tick() {
        let t = now()

        // Idle detection
        if t.timeIntervalSince(lastUserActivity) >= idleThreshold {
            // if not already idle, create idle entry
            if let cur = currentEntry, cur.appName != "[IDLE]" {
                var finalized = cur
                finalized.endTime = lastUserActivity.addingTimeInterval(idleThreshold)
                if let dur = finalized.durationSeconds, dur >= minEntryDuration {
                    onEntryFinalized?(finalized)
                }
                // start idle entry
                currentEntry = ActivityEntry(appName: "[IDLE]", windowTitle: "[IDLE]", startTime: finalized.endTime!)
            }
            return
        }

        requestObservation(at: t)
    }

    private func requestObservation(at time: Date, initial: Bool = false) {
        guard observationTask == nil, let app = focusedApplication() else { return }
        let id = UUID()
        observationID = id
        let getTitle = windowTitle
        let wasIdle = currentEntry?.appName == "[IDLE]"
        observationTask = Task { [weak self] in
            let title = await Task.detached(priority: .utility) {
                getTitle(app.processIdentifier)
            }.value
            guard let self, self.observationID == id else { return }
            self.observationTask = nil
            self.observationID = nil
            // A lookup started before idle must not resume tracking after the idle transition.
            guard (wasIdle || self.currentEntry?.appName != "[IDLE]"),
                  self.focusedApplication()?.processIdentifier == app.processIdentifier else { return }

            if initial {
                self.currentEntry = ActivityEntry(appName: app.name, windowTitle: title, startTime: time)
            } else {
                let lastActivity = self.lastUserActivity
                self.observe(app: app.name, windowTitle: title, at: time)
                self.lastUserActivity = max(self.lastUserActivity, lastActivity)
            }
        }
    }

    nonisolated private static func windowTitle(for pid: pid_t) -> String {
        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, 0.1)

        func attributeString(_ attribute: CFString, from element: AXUIElement) -> String? {
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, attribute, &value) == .success else {
                return nil
            }
            guard let stringValue = value as? String else {
                return nil
            }

            let trimmed = stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                return nil
            }

            if attribute == kAXDocumentAttribute as CFString, trimmed.contains("/") {
                return (trimmed as NSString).lastPathComponent
            }
            return trimmed
        }

        func children(of element: AXUIElement) -> [AXUIElement] {
            var childrenRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &childrenRef) == .success,
                  let children = childrenRef as? [AXUIElement] else {
                return []
            }
            return children
        }

        func parent(of element: AXUIElement) -> AXUIElement? {
            var parentRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, kAXParentAttribute as CFString, &parentRef) == .success,
                  let ref = parentRef, CFGetTypeID(ref) == AXUIElementGetTypeID() else {
                return nil
            }
            return (ref as! AXUIElement)
        }

        func role(of element: AXUIElement) -> String? {
            attributeString(kAXRoleAttribute as CFString, from: element)
        }

        func titleFromElement(_ element: AXUIElement) -> String? {
            let directAttributes: [CFString] = [
                kAXTitleAttribute as CFString,
                kAXDescriptionAttribute as CFString,
                kAXValueAttribute as CFString,
                kAXDocumentAttribute as CFString
            ]

            for attribute in directAttributes {
                if let title = attributeString(attribute, from: element) {
                    return title
                }
            }

            var titleUIRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(element, kAXTitleUIElementAttribute as CFString, &titleUIRef) == .success,
               let ref = titleUIRef, CFGetTypeID(ref) == AXUIElementGetTypeID() {
                let titleUIElement = ref as! AXUIElement
                if let title = titleFromElement(titleUIElement) {
                    return title
                }
            }

            // Some apps expose the visible title on descendants of the focused element or toolbar.
            var queue: [(element: AXUIElement, depth: Int)] = children(of: element).map { ($0, 1) }
            var visited = 0
            while !queue.isEmpty && visited < 150 {
                let current = queue.removeFirst()
                visited += 1

                if let currentRole = role(of: current.element),
                   currentRole == kAXStaticTextRole as String || currentRole == kAXTextFieldRole as String || currentRole == kAXToolbarRole as String {
                    for attribute in [kAXValueAttribute as CFString, kAXTitleAttribute as CFString, kAXDescriptionAttribute as CFString] {
                        if let title = attributeString(attribute, from: current.element) {
                            return title
                        }
                    }
                }

                if current.depth < 4 {
                    queue.append(contentsOf: children(of: current.element).map { ($0, current.depth + 1) })
                }
            }

            return nil
        }

        func containingWindow(for element: AXUIElement) -> AXUIElement? {
            var current: AXUIElement? = element
            var traversed = 0
            while let node = current, traversed < 20 {
                if role(of: node) == kAXWindowRole as String {
                    return node
                }
                current = parent(of: node)
                traversed += 1
            }
            return nil
        }

        // Try focused window first (catches active tabs, focused documents)
        var focusedWindow: CFTypeRef?
        if AXUIElementCopyAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, &focusedWindow) == .success,
           let ref = focusedWindow, CFGetTypeID(ref) == AXUIElementGetTypeID() {
            if let t = titleFromElement(ref as! AXUIElement) { return t }
        }

        // Fallback to main window
        var mainWindow: CFTypeRef?
        if AXUIElementCopyAttributeValue(appElement, kAXMainWindowAttribute as CFString, &mainWindow) == .success,
           let ref = mainWindow, CFGetTypeID(ref) == AXUIElementGetTypeID() {
            if let t = titleFromElement(ref as! AXUIElement) { return t }
        }
        
        // For apps with multiple windows but no focused/main window, try the windows list
        var windowsRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &windowsRef) == .success, let windows = windowsRef as? [AXUIElement], !windows.isEmpty {
            // Try first visible window (often the frontmost)
            if let t = titleFromElement(windows[0]) { return t }
        }

        // Try getting a title from the application itself (menu bar apps, status items)
        if let title = titleFromElement(appElement) {
            return title
        }

        // Last resort: return app name with empty title
        return ""
    }
}
