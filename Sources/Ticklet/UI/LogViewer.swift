import AppKit
import UniformTypeIdentifiers

// Custom view to handle keyboard shortcuts
private class KeyboardAwareView: NSView {
    var keyHandler: ((NSEvent) -> Bool)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        // This view is a structural container — hide it from the accessibility tree
        // so VoiceOver navigates directly to the controls it contains.
        setAccessibilityElement(false)
        setAccessibilityRole(.group)
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setAccessibilityElement(false)
        setAccessibilityRole(.group)
    }

    override func keyDown(with event: NSEvent) {
        if let handler = keyHandler, handler(event) {
            return
        }
        super.keyDown(with: event)
    }
}

private final class TimeSeparatorRowView: NSTableRowView {
    var separator: LogViewerWindowController.TimeSeparator? {
        didSet {
            if separator != oldValue {
                needsDisplay = true
            }
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)

        guard let separator else { return }

        let height: CGFloat = separator == .hour ? 2 : 1
        let separatorY = isFlipped ? 0 : (bounds.height - height)
        let separatorRect = NSRect(x: 0, y: separatorY, width: bounds.width, height: height)
        NSColor.controlAccentColor.withAlphaComponent(separator == .hour ? 0.7 : 0.3).setFill()
        separatorRect.fill()
    }
}

@MainActor
final class LogViewerWindowController: NSWindowController, NSTableViewDataSource, NSTableViewDelegate, NSWindowDelegate {
    enum TimeSeparator {
        case hour
        case halfHour
    }

    private let tableView = NSTableView()
    private let scroll = NSScrollView()
    private let datePicker = NSDatePicker()
    private let calendarPicker = NSDatePicker()
    private let calendarPopover = NSPopover()
    private let calendarButton = NSButton()
    private let backButton = NSButton()
    private let forwardButton = NSButton()
    private let todayButton = NSButton(title: "Today", target: nil, action: nil)
    private let refreshButton = NSButton()
    private var entries: [ActivityEntry] = []
    private let logger: CSVLogger
    private let frameDefaultsKey = "LogViewerWindowFrame"
    private let timeFormatter = DateFormatter()

    // Cache app icons by app name for performance
    private var appIconCache: [String: NSImage] = [:]

    init(logger: CSVLogger) {
        self.logger = logger
        let defaultRect = NSRect(x: 0, y: 0, width: 800, height: 600)
        let window = NSWindow(contentRect: defaultRect, styleMask: [.titled, .resizable, .closable], backing: .buffered, defer: false)
        super.init(window: window)
        window.title = "Ticklet Logs"
        window.delegate = self
        restoreWindowFrame()
        setupUI()
        updateTimeFormatterFromPreferences()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleUserDefaultsDidChange),
            name: UserDefaults.didChangeNotification,
            object: nil
        )
        // restore sort before loading so load() captures the correct sort state
        restoreSortDescriptor()
        let today = Calendar.current.startOfDay(for: Date())
        datePicker.dateValue = today
        load(date: today)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func updateTimeFormatterFromPreferences() {
        let use12Hour = UserDefaults.standard.object(forKey: "use12HourTimeDisplay") as? Bool ?? false
        timeFormatter.locale = Locale.autoupdatingCurrent
        timeFormatter.dateFormat = use12Hour ? "h:mm:ss a" : "HH:mm:ss"
    }

    @objc private func handleUserDefaultsDidChange() {
        updateTimeFormatterFromPreferences()
        tableView.reloadData()
    }

    private func setupUI() {
        guard let window = window else { return }
        
        // Use custom view to handle keyboard shortcuts
        let contentView = KeyboardAwareView(frame: window.contentView?.frame ?? .zero)
        contentView.keyHandler = { [weak self] event in
            return self?.handleKeyboardShortcut(event) ?? false
        }
        window.contentView = contentView
        let content = contentView

        if let backImage = NSImage(systemSymbolName: "arrowshape.backward.fill", accessibilityDescription: "Back") {
            backImage.isTemplate = true
            backButton.image = backImage
            backButton.imagePosition = .imageOnly
            backButton.contentTintColor = .labelColor
            backButton.setButtonType(.momentaryPushIn)
            backButton.bezelStyle = .texturedRounded
            backButton.isBordered = true
            backButton.frame = NSRect(x: 10, y: content.bounds.height - 40, width: 28, height: 24)
            backButton.autoresizingMask = [.minYMargin]
            backButton.target = self
            backButton.action = #selector(goBack)
            backButton.toolTip = "Back (previous date)"
            backButton.setAccessibilityLabel("Previous day")
            content.addSubview(backButton)
        } else {
            // Fallback to text if SF Symbol not available
            backButton.title = "◀"
            backButton.setButtonType(.momentaryPushIn)
            backButton.bezelStyle = .rounded
            backButton.frame = NSRect(x: 10, y: content.bounds.height - 40, width: 28, height: 24)
            backButton.autoresizingMask = [.minYMargin]
            backButton.target = self
            backButton.action = #selector(goBack)
            backButton.toolTip = "Back (previous date)"
            backButton.setAccessibilityLabel("Previous day")
            content.addSubview(backButton)
        }

        if let fwdImage = NSImage(systemSymbolName: "arrowshape.forward.fill", accessibilityDescription: "Forward") {
            fwdImage.isTemplate = true
            forwardButton.image = fwdImage
            forwardButton.imagePosition = .imageOnly
            forwardButton.contentTintColor = .labelColor
            forwardButton.setButtonType(.momentaryPushIn)
            forwardButton.bezelStyle = .texturedRounded
            forwardButton.isBordered = true
            forwardButton.frame = NSRect(x: 44, y: content.bounds.height - 40, width: 28, height: 24)
            forwardButton.autoresizingMask = [.minYMargin]
            forwardButton.target = self
            forwardButton.action = #selector(goForward)
            forwardButton.toolTip = "Forward (next date)"
            forwardButton.setAccessibilityLabel("Next day")
            content.addSubview(forwardButton)
        } else {
            forwardButton.title = "▶"
            forwardButton.setButtonType(.momentaryPushIn)
            forwardButton.bezelStyle = .rounded
            forwardButton.frame = NSRect(x: 44, y: content.bounds.height - 40, width: 28, height: 24)
            forwardButton.autoresizingMask = [.minYMargin]
            forwardButton.target = self
            forwardButton.action = #selector(goForward)
            forwardButton.toolTip = "Forward (next date)"
            forwardButton.setAccessibilityLabel("Next day")
            content.addSubview(forwardButton)
        }

        // Today button (text)
        todayButton.setButtonType(.momentaryPushIn)
        todayButton.bezelStyle = .rounded
        todayButton.isBordered = true
        todayButton.frame = NSRect(x: 78, y: content.bounds.height - 40, width: 64, height: 24)
        todayButton.autoresizingMask = [.minYMargin]
        todayButton.target = self
        todayButton.action = #selector(goToday)
        todayButton.toolTip = "Go to today"
        todayButton.setAccessibilityLabel("Go to today")
        content.addSubview(todayButton)

        datePicker.datePickerStyle = .textFieldAndStepper
        datePicker.datePickerElements = [.yearMonthDay]
        datePicker.frame = NSRect(x: 150, y: content.bounds.height - 40, width: 200, height: 24)
        datePicker.autoresizingMask = [.minYMargin]
        datePicker.target = self
        datePicker.action = #selector(dateChanged)
        datePicker.dateValue = Date()
        datePicker.setAccessibilityLabel("Log date")
        content.addSubview(datePicker)

        calendarPicker.datePickerStyle = .clockAndCalendar
        calendarPicker.datePickerElements = [.yearMonthDay]
        calendarPicker.target = self
        calendarPicker.action = #selector(calendarDateChanged)
        calendarPicker.setAccessibilityLabel("Choose log date")
        calendarPicker.sizeToFit()

        let calendarController = NSViewController()
        calendarController.view = calendarPicker
        calendarPopover.contentViewController = calendarController
        calendarPopover.behavior = .transient

        calendarButton.image = NSImage(systemSymbolName: "calendar", accessibilityDescription: "Choose log date")
        calendarButton.imagePosition = .imageOnly
        calendarButton.bezelStyle = .rounded
        calendarButton.frame = NSRect(x: 354, y: content.bounds.height - 40, width: 28, height: 24)
        calendarButton.autoresizingMask = [.minYMargin]
        calendarButton.target = self
        calendarButton.action = #selector(showCalendar)
        calendarButton.toolTip = "Choose log date"
        calendarButton.setAccessibilityLabel("Choose log date")
        calendarButton.setAccessibilityHelp("Opens a calendar to choose the date to view.")
        content.addSubview(calendarButton)

        // Refresh button to reload current day's logs
        refreshButton.title = "Refresh"
        refreshButton.setButtonType(.momentaryPushIn)
        refreshButton.bezelStyle = .rounded
        refreshButton.frame = NSRect(x: content.bounds.width - 90, y: content.bounds.height - 40, width: 80, height: 24)
        refreshButton.autoresizingMask = [.minYMargin, .minXMargin]
        refreshButton.target = self
        refreshButton.action = #selector(refreshLogs)
        refreshButton.toolTip = "Reload logs for selected date"
        refreshButton.setAccessibilityLabel("Refresh logs")
        content.addSubview(refreshButton)

        scroll.documentView = tableView
        scroll.hasVerticalScroller = true
        scroll.frame = NSRect(x: 10, y: 40, width: content.bounds.width - 20, height: content.bounds.height - 90)
        scroll.autoresizingMask = [.width, .height]
        // ensure tableView fills the scroll area
        tableView.frame = scroll.bounds
        tableView.autoresizingMask = [.width, .height]
        content.addSubview(scroll)

        let col1 = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("time"))
        col1.title = "Time"
        col1.width = 200
        // sort by startTime (oldest first by default)
        let defaultTimeSortDescriptor = NSSortDescriptor(key: "startTime", ascending: true)
        col1.sortDescriptorPrototype = defaultTimeSortDescriptor
        tableView.addTableColumn(col1)

        let col2 = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("duration"))
        col2.title = "Duration"
        col2.width = 100
        col2.sortDescriptorPrototype = NSSortDescriptor(key: "durationSeconds", ascending: false)
        tableView.addTableColumn(col2)

        // App column includes an icon and the app name
        let col3 = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("app"))
        col3.title = "App"
        col3.width = 240
        col3.sortDescriptorPrototype = NSSortDescriptor(key: "appName", ascending: true)
        tableView.addTableColumn(col3)

        let col4 = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("window"))
        col4.title = "Window"
        col4.width = 300
        col4.sortDescriptorPrototype = NSSortDescriptor(key: "windowTitle", ascending: true)
        tableView.addTableColumn(col4)

        // Ensure the table is view-based and has a header
        tableView.headerView = NSTableHeaderView()
        tableView.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        tableView.rowSizeStyle = .default

        tableView.delegate = self
        tableView.dataSource = self
        tableView.usesAlternatingRowBackgroundColors = true
        tableView.rowHeight = 22
        tableView.sortDescriptors = [defaultTimeSortDescriptor]
        tableView.setAccessibilityLabel("Activity log entries")
    }

    @objc private func dateChanged() {
        load(date: datePicker.dateValue)
    }

    @objc private func showCalendar() {
        if calendarPopover.isShown {
            calendarPopover.performClose(nil)
        } else {
            calendarPicker.dateValue = datePicker.dateValue
            calendarPopover.show(relativeTo: calendarButton.bounds, of: calendarButton, preferredEdge: .minY)
        }
    }

    @objc private func calendarDateChanged() {
        datePicker.dateValue = calendarPicker.dateValue
        dateChanged()
    }

    @objc private func refreshLogs() {
        load(date: datePicker.dateValue)
    }

    /// Public refresh entry point (usable from menu actions)
    @objc public func refresh() {
        refreshLogs()
    }

    public func load(date: Date) {
        let fileURL = logger.fileURL(for: Calendar.current.startOfDay(for: date))
        let sortKey = tableView.sortDescriptors.first?.key
        let ascending = tableView.sortDescriptors.first?.ascending ?? true
        Task {
            let loaded = await Task.detached(priority: .userInitiated) {
                CSVLogger.parseEntries(from: fileURL)
            }.value
            entries = Self.sorted(loaded, sortKey: sortKey, ascending: ascending)
            tableView.reloadData()
            if tableView.numberOfRows > 0 { tableView.scrollRowToVisible(0) }
            updateNavigationButtons()
        }
    }

    // MARK: - Table Data
    func numberOfRows(in tableView: NSTableView) -> Int {
        return entries.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let column = tableColumn else { return nil }
        let e = entries[row]
        let colId = column.identifier

        if let cell = tableView.makeView(withIdentifier: colId, owner: self) as? NSTableCellView {
            switch colId.rawValue {
            case "time":
                cell.textField?.stringValue = timeFormatter.string(from: e.startTime)
            case "duration":
                cell.textField?.stringValue = e.durationSeconds.map { formatDuration(Int($0)) } ?? ""
            case "app":
                cell.textField?.stringValue = e.appName
                cell.imageView?.image = appIcon(for: e.appName)
            default:
                cell.textField?.stringValue = e.windowTitle
            }
            return cell
        }

        let cell = NSTableCellView()
        cell.identifier = colId

        if colId.rawValue == "app" {
            let iv = NSImageView()
            iv.translatesAutoresizingMaskIntoConstraints = false
            iv.imageScaling = .scaleProportionallyDown
            iv.image = appIcon(for: e.appName)
            iv.setContentHuggingPriority(.required, for: .horizontal)
            iv.setContentCompressionResistancePriority(.required, for: .horizontal)
            iv.setAccessibilityHidden(true)
            cell.imageView = iv
            cell.addSubview(iv)

            let tf = NSTextField(labelWithString: e.appName)
            tf.translatesAutoresizingMaskIntoConstraints = false
            tf.textColor = .labelColor
            tf.lineBreakMode = .byTruncatingTail
            cell.textField = tf
            cell.addSubview(tf)

            NSLayoutConstraint.activate([
                iv.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 6),
                iv.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                iv.widthAnchor.constraint(equalToConstant: 16),
                iv.heightAnchor.constraint(equalToConstant: 16),
                tf.leadingAnchor.constraint(equalTo: iv.trailingAnchor, constant: 6),
                tf.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -6),
                tf.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            ])
            return cell
        }

        let text: String
        switch colId.rawValue {
        case "time":
            text = timeFormatter.string(from: e.startTime)
        case "duration":
            text = e.durationSeconds.map { formatDuration(Int($0)) } ?? ""
        default:
            text = e.windowTitle
        }

        let tf = NSTextField(labelWithString: text)
        tf.translatesAutoresizingMaskIntoConstraints = false
        tf.textColor = .labelColor
        tf.lineBreakMode = .byTruncatingTail
        cell.textField = tf
        cell.addSubview(tf)

        NSLayoutConstraint.activate([
            tf.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 6),
            tf.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -6),
            tf.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        return cell
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        let identifier = NSUserInterfaceItemIdentifier("TimeSeparatorRow")
        let rowView = (tableView.makeView(withIdentifier: identifier, owner: self) as? TimeSeparatorRowView) ?? TimeSeparatorRowView()
        rowView.identifier = identifier
        rowView.separator = timeSeparator(forRow: row)
        return rowView
    }

    // MARK: - App icon helpers

    private func appIcon(for appName: String) -> NSImage {
        if let cached = appIconCache[appName] { return cached }
        if let running = NSWorkspace.shared.runningApplications.first(where: { $0.localizedName == appName }),
           let icon = running.icon {
            appIconCache[appName] = icon
            return icon
        }
        let generic = genericAppIcon()
        appIconCache[appName] = generic  // placeholder prevents duplicate load tasks
        scheduleIconLoad(for: appName)
        return generic
    }

    private func scheduleIconLoad(for appName: String) {
        let searchDirs: [String] = [
            "/Applications",
            "/System/Applications",
            "/System/Applications/Utilities",
            "/Applications/Utilities",
            (NSHomeDirectory() as NSString).appendingPathComponent("Applications"),
        ]
        Task {
            let appPath = await Task.detached(priority: .utility) {
                searchDirs.lazy
                    .map { ($0 as NSString).appendingPathComponent("\(appName).app") }
                    .first { FileManager.default.fileExists(atPath: $0) }
            }.value
            guard let appPath else { return }
            let icon = NSWorkspace.shared.icon(forFile: appPath)
            appIconCache[appName] = icon
            tableView.reloadData()
        }
    }

    private func genericAppIcon() -> NSImage {
        return NSWorkspace.shared.icon(for: UTType.application)
    }

    private func timeSeparator(forRow row: Int) -> TimeSeparator? {
        guard row > 0, isSortedByStartTime else { return nil }
        return Self.timeSeparator(between: entries[row - 1].startTime, and: entries[row].startTime)
    }

    static func timeSeparator(between previous: Date, and current: Date, calendar: Calendar = .current) -> TimeSeparator? {
        if calendar.dateInterval(of: .hour, for: previous) != calendar.dateInterval(of: .hour, for: current) {
            return .hour
        }
        let previousHalf = calendar.component(.minute, from: previous) / 30
        let currentHalf = calendar.component(.minute, from: current) / 30
        return previousHalf != currentHalf ? .halfHour : nil
    }

    private var isSortedByStartTime: Bool {
        guard let sortDescriptor = tableView.sortDescriptors.first else {
            return false
        }

        return sortDescriptor.key == "startTime"
    }

    private func formatDuration(_ seconds: Int) -> String {
        var s = seconds
        if s < 0 { s = 0 }
        let hours = s / 3600
        let minutes = (s % 3600) / 60
        let secs = s % 60
        var parts: [String] = []
        if hours > 0 { parts.append("\(hours)h") }
        if minutes > 0 { parts.append("\(minutes)m") }
        if secs > 0 { parts.append("\(secs)s") }
        if parts.isEmpty { return "0s" }
        return parts.joined(separator: " ")
    }

    // MARK: - Sorting
    func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
        sortEntries()
        saveSortDescriptor()
    }

    private func sortEntries() {
        entries = Self.sorted(entries, sortKey: tableView.sortDescriptors.first?.key, ascending: tableView.sortDescriptors.first?.ascending ?? true)
        tableView.reloadData()
    }

    private static func sorted(_ entries: [ActivityEntry], sortKey: String?, ascending: Bool) -> [ActivityEntry] {
        guard let key = sortKey else { return entries }
        return entries.sorted { a, b in
            switch key {
            case "startTime":
                return ascending ? a.startTime < b.startTime : a.startTime > b.startTime
            case "durationSeconds":
                let da = a.durationSeconds ?? -1
                let db = b.durationSeconds ?? -1
                return ascending ? da < db : da > db
            case "appName":
                let cmp = a.appName.localizedCaseInsensitiveCompare(b.appName)
                return ascending ? (cmp == .orderedAscending) : (cmp == .orderedDescending)
            case "windowTitle":
                let cmp = a.windowTitle.localizedCaseInsensitiveCompare(b.windowTitle)
                return ascending ? (cmp == .orderedAscending) : (cmp == .orderedDescending)
            default:
                return true
            }
        }
    }

    private let sortDefaultsKey = "LogViewerSortDescriptor"
    private func saveSortDescriptor() {
        guard let sd = tableView.sortDescriptors.first, let key = sd.key else { return }
        let dict: [String: Any] = ["key": key, "ascending": sd.ascending]
        UserDefaults.standard.set(dict, forKey: sortDefaultsKey)
    }

    private func restoreSortDescriptor() {
        guard let dict = UserDefaults.standard.dictionary(forKey: sortDefaultsKey), let key = dict["key"] as? String, let ascending = dict["ascending"] as? Bool else {
            tableView.sortDescriptors = [NSSortDescriptor(key: "startTime", ascending: true)]
            sortEntries()
            return
        }
        let sd = NSSortDescriptor(key: key, ascending: ascending)
        tableView.sortDescriptors = [sd]
        sortEntries()
    }
    private func updateNavigationButtons() {
        let today = Calendar.current.startOfDay(for: Date())
        let selected = Calendar.current.startOfDay(for: datePicker.dateValue)
        // Back / Forward now move the date picker by one day
        backButton.isEnabled = true
        // Forward only allowed when the selected date is before today
        forwardButton.isEnabled = selected < today
        todayButton.isEnabled = !Calendar.current.isDate(selected, inSameDayAs: today)

    }

    @objc private func goBack() {
        let current = datePicker.dateValue
        if let prev = Calendar.current.date(byAdding: .day, value: -1, to: current) {
            datePicker.dateValue = prev
            load(date: prev)
        }
    }

    @objc private func goForward() {
        let current = datePicker.dateValue
        if let next = Calendar.current.date(byAdding: .day, value: 1, to: current) {
            let today = Calendar.current.startOfDay(for: Date())
            let nextStart = Calendar.current.startOfDay(for: next)
            // Prevent going into future beyond today
            if nextStart <= today {
                datePicker.dateValue = next
                load(date: next)
            }
        }
    }

    @objc private func goToday() {
        let today = Calendar.current.startOfDay(for: Date())
        datePicker.dateValue = today
        load(date: today)
    }

    // MARK: - Window frame persistence
    private func restoreWindowFrame() {
        guard let w = window else { return }
        if let rectString = UserDefaults.standard.string(forKey: frameDefaultsKey) {
            let r = NSRectFromString(rectString)
            w.setFrame(r, display: false)
        } else {
            w.center()
        }
    }

    public func windowWillClose(_ notification: Notification) {
        saveWindowFrame()
        if let app = NSApp.delegate as? AppDelegate {
            app.logViewerDidClose(self)
        }
    }

    public func windowDidMove(_ notification: Notification) {
        saveWindowFrame()
    }

    private func saveWindowFrame() {
        guard let w = window else { return }
        let s = NSStringFromRect(w.frame)
        UserDefaults.standard.set(s, forKey: frameDefaultsKey)
    }

    // MARK: - Keyboard Shortcuts
    private func handleKeyboardShortcut(_ event: NSEvent) -> Bool {
        // Check for command key (Cmd)
        guard event.modifierFlags.contains(.command) else { return false }
        
        let chars = event.charactersIgnoringModifiers ?? ""
        switch chars.lowercased() {
        case "t":
            self.goToday()
            return true
        case "r":
            self.refreshLogs()
            return true
        case "[":
            self.goBack()
            return true
        case "]":
            self.goForward()
            return true
        default:
            if event.keyCode == 123 {
                self.goBack()
                return true
            } else if event.keyCode == 124 {
                self.goForward()
                return true
            }
            return false
        }
    }
}

