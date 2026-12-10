import AppKit
import HarvestKit
import HarvestUI
import SwiftUI
import UserNotifications

/// Owns the menu bar item and the tracker window. The item shows a clock when
/// idle and an orange dot with the elapsed time while a timer runs. The window
/// opens below the item the first time, then stays wherever you drag it, at
/// whatever size you leave it.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, UNUserNotificationCenterDelegate {
    private let tracker: TimeTracker
    private var statusItem: NSStatusItem!
    /// Harvest-style play/pause square drawn over the item's image spot.
    /// `statusItemClicked` checks whether the click landed on it.
    private let controlButton = NSImageView()
    private var panel: TrackerPanel!
    private var hotKey: HotKey?
    /// Continue the last entry, or stop the timer, from anywhere.
    private var continueHotKey: HotKey?
    private var reminders: Reminders?
    private var weekReviewReminder: WeekReviewReminder?
    private let updates = Updates()
    private lazy var preferences = PreferencesWindowController(
        tracker: tracker, updates: updates, recorder: recorder,
        showTour: { [weak self] in self?.showTour(force: true) }
    ) { [weak self] in
        self?.resetPanelSize()
    }
    /// The first-run tour of the window, after the welcome.
    private let tour = TourModel()
    private var ticker: Timer?
    private var poller: Timer?
    private var lastTitle: String?
    private var hasPlacedPanel = false
    private var onboarding: OnboardingWindowController?
    /// Made the first time it's opened.
    private var weekCalendar: WeekCalendarWindowController?
    private var weeklySummary: WeeklySummaryWindowController?
    /// Shared by the week calendar and the ask box's meeting suggestions.
    private lazy var calendarStore = tracker.isDemo ? CalendarStore.demo() : CalendarStore()
    /// What's in front: the Timeline, on-screen suggestions and the Autotracker.
    /// Beta builds only.
    private lazy var recorder: ActivityRecorder? = Beta.automaticTracking ? ActivityRecorder(tracker: tracker) : nil
    private var autotracker: Autotracker?
    private var meetingLogger: MeetingAutoLogger?
    /// The app that was in front before the window opened.
    private var previousApp: NSRunningApplication?

    private static let frameName = "HarvestBarWindow"
    private static let keepOnTopKey = "keepOnTop"

    init(tracker: TimeTracker) {
        self.tracker = tracker
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        MenuBarDisplay.register()
        AppAppearance.apply()
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        // A fixed name, so macOS remembers this item's place and visibility by
        // it rather than by creation order.
        statusItem.autosaveName = "HarvestbeamTimer"
        statusItem.isVisible = true
        if let button = statusItem.button {
            button.target = self
            button.action = #selector(statusItemClicked)
            // On press, not release: the window is up before your finger lifts.
            button.sendAction(on: [.leftMouseDown, .rightMouseUp])
            button.imagePosition = .imageLeading
            button.setAccessibilityTitle(AppInfo.name)
        }
        controlButton.isHidden = true
        statusItem.button?.addSubview(controlButton)

        installMainMenu()
        makePanel()

        Prefs.register()
        Prefs.applyDockVisibility()
        Analytics.update(isDemo: tracker.isDemo)
        tracker.onUsage = { Analytics.send($0) }
        registerHotKey()
        NotificationCenter.default.addObserver(forName: .keepOnTopChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.setKeptOnTop(UserDefaults.standard.bool(forKey: Self.keepOnTopKey)) }
        }
        NotificationCenter.default.addObserver(forName: .toggleShortcutChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.registerHotKey() }
        }
        // Kept on top, the window floats above other apps, not above this
        // app's own Settings, Weekly Summary or Week Calendar: while one of
        // those is in front it steps down, and floats again after.
        NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.applyKeepOnTop(keyWindow: NSApp.keyWindow) }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.applyKeepOnTop(keyWindow: nil) }
        }
        Notifier.setDelegate(self)
        reminders = Reminders(tracker: tracker) { [weak self] idle, entryID in self?.askAboutIdleTime(idle, entryID: entryID) }
        weekReviewReminder = WeekReviewReminder(tracker: tracker)
        Notifier.registerCategories()
        if let recorder {
            let autotracker = Autotracker(tracker: tracker)
            self.autotracker = autotracker
            recorder.onTick = { [weak autotracker] context, dwell in autotracker?.tick(context, dwell: dwell) }
        }
        // Does nothing until Labs › Auto-logged meetings is on.
        meetingLogger = MeetingAutoLogger(tracker: tracker, calendar: calendarStore)

        // Keep the menu bar clock ticking, and pick up timers started on the web
        // or on another device.
        // .common: the clock keeps going while a menu is open.
        let ticker = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateStatusItem() }
        }
        RunLoop.main.add(ticker, forMode: .common)
        self.ticker = ticker
        // Pick up timers started or stopped in Harvest's own apps.
        poller = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                Task { await self.tracker.refresh(force: true) }
            }
        }
        updateStatusItem()

        Task {
            await tracker.refresh(force: true)
            let forced = CommandLine.arguments.contains("--onboarding")
            if forced || (tracker.phase == .signedOut && !OnboardingWindowController.isCompleted) {
                showOnboarding()
            } else if tracker.phase == .signedOut || tracker.isDemo {
                // Open the window so there's somewhere to paste a token.
                showPanel()
            } else {
                askForNotifications()
            }
        }
    }

    /// The Friday week review is on from the start, so ask once for
    /// notifications when signed in, rather than only when a reminder
    /// switch is flipped (macOS asks just the once).
    private func askForNotifications() {
        guard tracker.phase != .signedOut, !tracker.isDemo else { return }
        Notifier.requestPermission()
    }

    /// Clicking the Dock icon always brings the window back, wherever it went.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showPanel()
        return false
    }

    // MARK: Menu

    /// A menu bar app has no visible menus, but text fields still look up
    /// ⌘A, ⌘C, ⌘V, ⌘X and ⌘Z through the main menu, so give it one.
    private func installMainMenu() {
        let main = NSMenu()

        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Settings…", action: #selector(showPreferences), keyEquivalent: ",")
        appMenu.addItem(withTitle: "Check for Updates…", action: #selector(Updates.checkForUpdates(_:)), keyEquivalent: "").target = updates
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Hide \(AppInfo.name)", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(withTitle: "Quit \(AppInfo.name)", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        main.addItem(appItem)

        let editItem = NSMenuItem()
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit
        main.addItem(editItem)

        let windowItem = NSMenuItem()
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowMenu.addItem(withTitle: "Reset Window Size", action: #selector(resetPanelSize), keyEquivalent: "0")
        windowMenu.addItem(withTitle: "Week Calendar", action: #selector(showWeekCalendar), keyEquivalent: "k")
        windowItem.submenu = windowMenu
        main.addItem(windowItem)

        NSApp.mainMenu = main
    }

    // MARK: Window

    private func makePanel() {
        panel = TrackerPanel(
            contentRect: NSRect(origin: .zero, size: Self.defaultSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        panel.title = AppInfo.name
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.titlebarSeparatorStyle = .none
        // An empty compact toolbar makes the title bar a little taller, with
        // the traffic lights centered in it; SwiftUI draws the bar itself.
        panel.toolbar = NSToolbar(identifier: "TitleBar")
        panel.toolbarStyle = .unifiedCompact
        panel.isMovableByWindowBackground = true
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.isOpaque = true
        // The same near-white (warm dark) surface the SwiftUI content paints, so
        // resizing never flashes the system grey.
        panel.backgroundColor = NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
                ? NSColor(srgbRed: 0x1F / 255, green: 0x1B / 255, blue: 0x18 / 255, alpha: 1)
                : NSColor(srgbRed: 0xF8 / 255, green: 0xF7 / 255, blue: 0xF5 / 255, alpha: 1)
        }
        panel.contentMinSize = NSSize(width: 340, height: 440)
        // .fullScreenNone makes the green button zoom instead of going full screen.
        panel.collectionBehavior = [.managed, .moveToActiveSpace, .fullScreenAuxiliary, .fullScreenNone]
        // It's a panel only so it can float when kept on top; otherwise it's
        // an ordinary window, in the Window menu and Mission Control.
        panel.isExcludedFromWindowsMenu = false
        panel.delegate = self
        panel.tracker = tracker
        setKeptOnTop(UserDefaults.standard.bool(forKey: Self.keepOnTopKey))

        let actions = WindowActions(
            close: { [weak self] in self?.hidePanel() },
            snapToMenuBar: { [weak self] in self?.placeBelowStatusItem() },
            resetSize: { [weak self] in self?.resetPanelSize() },
            isKeptOnTop: { UserDefaults.standard.bool(forKey: Self.keepOnTopKey) },
            setKeptOnTop: { [weak self] in self?.setKeptOnTop($0) },
            setTitle: { [weak self] in self?.panel.title = $0 }
        )
        var windowActions = actions
        windowActions.openPreferences = { [weak self] in self?.showPreferences() }
        windowActions.openWeekCalendar = { [weak self] in self?.showWeekCalendar() }
        windowActions.openWeeklySummary = { [weak self] day in self?.showWeeklySummary(day: day) }
        let host = NSHostingView(rootView: RootView().environment(tracker).environment(calendarStore)
            .environment(recorder).environment(tour).environment(\.windowActions, windowActions))
        host.sizingOptions = []
        panel.contentView = host

        hasPlacedPanel = panel.setFrameUsingName(Self.frameName)
        panel.setFrameAutosaveName(Self.frameName)
    }

    /// The menu bar icon opens the window, or hides it whenever it's on screen,
    /// even if another app is in front. A window buried behind others comes
    /// forward instead.
    @objc func controlClicked() {
        // Nothing to pause or resume: open the window to pick something.
        guard tracker.running != nil || tracker.pausedEntry != nil else {
            showPanel()
            return
        }
        Task {
            if tracker.running != nil { await tracker.pause() } else { await tracker.resume() }
            lastTitle = nil
            updateStatusItem()
        }
    }

    @objc func statusItemClicked() {
        // Right-click (or Control-click): the usual menu bar menu, so Settings
        // and Quit are always a click away.
        if let event = NSApp.currentEvent,
           event.type == .rightMouseUp || event.modifierFlags.contains(.control) {
            showStatusMenu()
            return
        }
        // Status bar clicks report the item's center as their location, so use
        // the pointer's real screen position to tell a click on the square.
        if let button = statusItem.button, let window = button.window, !controlButton.isHidden {
            let point = button.convert(window.convertPoint(fromScreen: NSEvent.mouseLocation), from: nil)
            if controlButton.frame.insetBy(dx: -4, dy: -6).contains(point) {
                controlClicked()
                return
            }
        }
        // Only put it away if you can actually see it. Open but buried under
        // another app's windows, or left on another Space, it counts as
        // visible to AppKit, and hiding it would make this click look dead.
        if panel.isVisible && !panel.isMiniaturized && panel.occlusionState.contains(.visible) {
            hidePanel()
        } else {
            showPanel()
        }
    }

    private func showStatusMenu() {
        guard let button = statusItem.button else { return }
        let menu = NSMenu()
        menu.addItem(withTitle: "Open \(AppInfo.name)", action: #selector(openPanelFromMenu), keyEquivalent: "")
        if tracker.phase == .ready {
            if let running = tracker.running {
                menu.addItem(withTitle: "Pause \(tracker.task(for: running).projectNameParts.name)", action: #selector(controlClicked), keyEquivalent: "")
            } else if let paused = tracker.pausedEntry {
                menu.addItem(withTitle: "Start \(tracker.task(for: paused).projectNameParts.name) Again", action: #selector(controlClicked), keyEquivalent: "")
            }
            menu.addItem(.separator())
            menu.addItem(withTitle: "Week Calendar", action: #selector(showWeekCalendar), keyEquivalent: "")
        }
        menu.addItem(.separator())
        menu.addItem(withTitle: "Settings…", action: #selector(showPreferences), keyEquivalent: ",")
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit \(AppInfo.name)", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        for item in menu.items where item.action != #selector(NSApplication.terminate(_:)) { item.target = self }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.height + 4), in: button)
    }

    @objc private func openPanelFromMenu() { showPanel() }

    /// The first-run welcome. When it's done, the tracker window takes over.
    private func showOnboarding() {
        let controller = OnboardingWindowController(
            tracker: tracker,
            shortcut: HotKey.Shortcut.load() == nil ? nil : UserDefaults.standard.string(forKey: Prefs.shortcutDisplay),
            needsAccessibility: hotKey?.mode == .needsAccessibility
        ) { [weak self] in
            guard let self else { return }
            onboarding = nil
            showTour(force: false)
            askForNotifications()
        }
        onboarding = controller
        controller.show()
    }

    /// Opens the window with the tour running: the first time after the
    /// welcome, or again from Preferences.
    private func showTour(force: Bool) {
        tour.shortcut = HotKey.Shortcut.load() == nil ? nil : UserDefaults.standard.string(forKey: Prefs.shortcutDisplay) ?? "⌥H"
        // Opened by the tour, so the ask box doesn't take the keyboard.
        showPanel(focusSearch: false)
        if force { tour.start() } else { tour.startIfUnseen() }
    }

    /// ⌥H: bring the window forward, or hide it if it's already focused.
    @objc func togglePanel() {
        // During the welcome, the shortcut is something to try out.
        if let onboarding, onboarding.isVisible {
            onboarding.shortcutPressed()
            return
        }
        // In front with the window showing, even if a popover in it has focus:
        // put it away.
        if NSApp.isActive && panel.isVisible && !panel.isMiniaturized && panel.occlusionState.contains(.visible) {
            hidePanel()
        } else {
            // From the keyboard, so you can type straight away.
            showPanel(focusSearch: true)
        }
    }

    /// The ask box waits for a click or ⌘F, except from ⌥H (`focusSearch`).
    func showPanel(focusSearch: Bool = false) {
        // First time, or left on a display that's since been unplugged: put
        // it under the menu bar item, so it never opens somewhere you can't see.
        if !hasPlacedPanel || !NSScreen.screens.contains(where: { $0.visibleFrame.intersects(panel.frame) }) {
            placeBelowStatusItem()
            hasPlacedPanel = true
        }
        // Remember where you were, to go straight back there on hide.
        if let front = NSWorkspace.shared.frontmostApplication, front != .current {
            previousApp = front
        }
        NSApp.unhide(nil)
        if panel.isMiniaturized { panel.deminiaturize(nil) }
        // A menu bar app isn't the active app when you click its icon, and
        // macOS's polite activate() can leave the window behind others. Force
        // it to the front, above every other app's windows.
        // Show it first, then switch apps, so it appears without waiting on
        // the activation.
        panel.orderFrontRegardless()
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        // macOS puts the cursor in the first text field by default; don't.
        if !focusSearch { panel.makeFirstResponder(nil) }
        tracker.didAppear(focusSearch: focusSearch)
    }

    /// Puts the window away. In the Dock (the default), that's an ordinary
    /// Hide, like ⌘H: the window keeps its place, and the Dock icon, ⌘-Tab, the
    /// menu bar item or ⌥H bring it back. As a menu-bar-only app there's no
    /// Dock icon to go back to, so the window goes until the next click.
    func hidePanel() {
        tracker.errorMessage = nil
        // The week calendar stays up on its own; only the small window goes.
        if let week = weekCalendar?.window, week.isVisible, !week.isMiniaturized {
            panel.orderOut(nil)
            previousApp = nil
            return
        }
        if !UserDefaults.standard.bool(forKey: Prefs.showInDock) { panel.orderOut(nil) }
        // Hand focus straight back to whatever you were working in.
        NSApp.hide(nil)
        if let app = previousApp, !app.isTerminated { app.activate() }
        previousApp = nil
    }

    static let defaultSize = NSSize(width: 440, height: 680)

    @objc func showPreferences() {
        preferences.show()
    }

    @objc func showWeekCalendar() {
        if weekCalendar == nil {
            weekCalendar = WeekCalendarWindowController(tracker: tracker, calendar: calendarStore, recorder: recorder)
        }
        weekCalendar?.show()
        Analytics.send(.weekCalendarOpened)
    }

    func showWeeklySummary(day: LocalDate?) {
        if weeklySummary == nil { weeklySummary = WeeklySummaryWindowController(tracker: tracker) }
        weeklySummary?.show(day: day)
    }

    /// (Re)registers the show/hide shortcut from preferences; none if cleared.
    private func registerHotKey() {
        hotKey?.invalidate()
        hotKey = HotKey.Shortcut.load().map { shortcut in
            HotKey(id: 1, keyCode: shortcut.keyCode, carbonModifiers: shortcut.carbonModifiers) { [weak self] in self?.togglePanel() }
        }
        continueHotKey?.invalidate()
        continueHotKey = !Beta.continueShortcut ? nil : HotKey.Shortcut.load("continue", default: nil).map { shortcut in
            HotKey(id: 2, keyCode: shortcut.keyCode, carbonModifiers: shortcut.carbonModifiers) { [weak self] in
                guard let self else { return }
                Task { await self.tracker.continueOrStop() }
            }
        }
    }

    /// Back from being away with a timer running: keep the time, or take it off.
    private func askAboutIdleTime(_ seconds: TimeInterval, entryID: Int) {
        // Only the timer that ran while you were away, and no more than it ran.
        guard let entry = tracker.running, entry.id == entryID else { return }
        let seconds = min(seconds, entry.elapsed())
        guard seconds >= 60 else { return }
        let task = tracker.task(for: entry)
        let alert = NSAlert()
        alert.messageText = "You were away for \(TimeFormat.hoursMinutes(seconds))"
        alert.informativeText = "\(task.project.name) · \(task.task.name) kept running while you were away."
        // Keep is the default: a stray Return or Escape as you sit back down
        // should never delete time.
        let keep = alert.addButton(withTitle: "Keep Time")
        alert.addButton(withTitle: "Remove Time")
        alert.addButton(withTitle: "Remove Time and Stop")
        keep.keyEquivalent = "\r"
        alert.icon = NSApp.applicationIconImage
        NSApp.activate(ignoringOtherApps: true)
        switch alert.runModal() {
        case .alertSecondButtonReturn: Task { await tracker.removeIdleTime(seconds, keepRunning: true, entryID: entryID) }
        case .alertThirdButtonReturn: Task { await tracker.removeIdleTime(seconds, keepRunning: false, entryID: entryID) }
        default: break
        }
    }

    // MARK: Notifications

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let content = response.notification.request.content
        let category = content.categoryIdentifier
        let action = response.actionIdentifier
        let task = (content.userInfo["task"] as? String).flatMap(TaskKey.init)
        let entryID = (content.userInfo["entry"] as? String).flatMap(Int.init)
        let opensReview = content.userInfo[WeekReviewReminder.openKey] as? String == WeekReviewReminder.openValue
        await MainActor.run {
            switch category {
            case Notifier.autotrackCategory where action != UNNotificationDismissActionIdentifier:
                // Start, or a click on the notification itself.
                if let task { autotracker?.start(task) }
            case Notifier.autoLoggedCategory where action == Notifier.undoAction:
                if let entryID, let entry = tracker.entries.first(where: { $0.id == entryID }) {
                    Task { await tracker.deleteEntry(entry) }
                }
            default:
                showPanel()
                if opensReview { WeekReviewPresenter.shared.isPresented = true }
            }
        }
    }

    /// Back to the default size, keeping the window's top-left corner put.
    @objc func resetPanelSize() {
        let content = panel.frameRect(forContentRect: NSRect(origin: .zero, size: Self.defaultSize)).size
        var frame = panel.frame
        frame.origin.y += frame.height - content.height
        frame.size = content
        panel.setFrame(frame, display: true, animate: true)
    }

    /// The green button toggles between your size and a roomier one: wide
    /// enough for four columns of tiles and as tall as fits, never full screen.
    func windowWillUseStandardFrame(_ window: NSWindow, defaultFrame newFrame: NSRect) -> NSRect {
        let visible = window.screen?.visibleFrame ?? newFrame
        let size = NSSize(width: min(780, visible.width - 40), height: min(940, visible.height - 40))
        var frame = window.frame
        frame.origin.y += frame.height - size.height
        frame.size = size
        // Keep it on screen.
        frame.origin.x = min(max(frame.origin.x, visible.minX + 20), visible.maxX - size.width - 20)
        frame.origin.y = min(max(frame.origin.y, visible.minY + 20), visible.maxY - size.height)
        return frame
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        hidePanel()
        return false
    }

    private func placeBelowStatusItem() {
        let size = panel.frame.size
        let anchor = statusItem.button?.window?.frame
        let screen = statusItem.button?.window?.screen ?? NSScreen.main ?? NSScreen.screens[0]
        let visible = screen.visibleFrame
        var x: CGFloat
        if let anchor, anchor.width > 0, visible.insetBy(dx: -1, dy: -40).intersects(anchor) {
            x = anchor.midX - size.width / 2
        } else {
            x = visible.maxX - size.width - 12
        }
        x = min(max(x, visible.minX + 8), visible.maxX - size.width - 8)
        let y = visible.maxY - size.height - 8
        panel.setFrame(NSRect(x: x, y: y, width: size.width, height: size.height), display: true, animate: panel.isVisible)
    }

    private func setKeptOnTop(_ onTop: Bool) {
        panel.level = onTop ? .floating : .normal
        UserDefaults.standard.set(onTop, forKey: Self.keepOnTopKey)
    }

    /// Floats unless another of this app's own windows (not a sheet or
    /// popover on this one) is the key window.
    private func applyKeepOnTop(keyWindow: NSWindow?) {
        guard UserDefaults.standard.bool(forKey: Self.keepOnTopKey) else { return }
        let ownOther = keyWindow.map { $0 !== panel && $0.sheetParent !== panel && $0.parent !== panel && $0.level == .normal } ?? false
        panel.level = ownOther ? .normal : .floating
    }

    // MARK: Status item

    private static let controlWidth: CGFloat = 22
    private static let orange = NSColor(red: 250 / 255, green: 93 / 255, blue: 0, alpha: 1)

    /// Harvest's menu bar control: a filled square with pause, orange while a
    /// timer runs; gray with play when paused. Orange only ever means active.
    private static func controlImage(running: Bool) -> NSImage {
        let size = NSSize(width: controlWidth, height: 16)
        let image = NSImage(size: size, flipped: false) { rect in
            (running ? orange : NSColor(white: 0.5, alpha: 0.85)).setFill()
            NSBezierPath(roundedRect: rect.insetBy(dx: 1, dy: 0.5), xRadius: 4, yRadius: 4).fill()
            let config = NSImage.SymbolConfiguration(pointSize: 9, weight: .black)
                .applying(.init(paletteColors: [.white]))
            if let glyph = NSImage(systemSymbolName: running ? "pause.fill" : "play.fill", accessibilityDescription: nil)?
                .withSymbolConfiguration(config) {
                let g = glyph.size
                glyph.draw(in: NSRect(x: (rect.width - g.width) / 2 + (running ? 0 : 0.5),
                                      y: (rect.height - g.height) / 2, width: g.width, height: g.height))
            }
            return true
        }
        image.isTemplate = false
        image.accessibilityDescription = running ? "Pause timer" : "Start timer"
        return image
    }

    /// " (⌥H)": the show/hide shortcut as set, or nothing when it's cleared.
    private var shortcutHint: String {
        guard HotKey.Shortcut.load() != nil, let keys = UserDefaults.standard.string(forKey: Prefs.shortcutDisplay), !keys.isEmpty else { return "" }
        return " (\(keys))"
    }

    private func updateStatusItem() {
        guard let button = statusItem.button else { return }
        let paused = tracker.pausedEntry
        let title: String
        if let entry = tracker.running {
            title = " " + MenuBarDisplay.title(task: tracker.task(for: entry), notes: entry.notes, elapsed: entry.elapsed())
        } else if let paused {
            title = " " + TimeFormat.hoursMinutes(paused.elapsed())
        } else {
            // Nothing tracked yet today: the gray square and today's 0:00.
            title = " " + TimeFormat.hoursMinutes(tracker.todaySeconds())
        }
        let ready = tracker.phase == .ready
        let key = "\(ready)|\(tracker.running != nil)|\(paused?.id ?? 0)|\(title)"
        guard key != lastTitle else { return }
        lastTitle = key

        if ready {
            let running = tracker.running != nil
            // A clear placeholder reserves the square's spot; the button sits on it.
            button.image = NSImage(size: NSSize(width: Self.controlWidth, height: 16))
            controlButton.image = Self.controlImage(running: running)
            controlButton.toolTip = running ? "Pause timer" : paused.map { "Start \(self.tracker.task(for: $0).projectNameParts.name) again" } ?? "Start a timer"
            controlButton.isHidden = false
            button.attributedTitle = NSAttributedString(string: title, attributes: [
                // No custom color: the menu bar's own text color stays legible on
                // any wallpaper.
                .font: NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .medium),
            ])
            let task = (tracker.running ?? paused).map { tracker.task(for: $0) }
            button.toolTip = task.map { "\($0.task.name) · \($0.subtitle)" } ?? AppInfo.name + shortcutHint
            button.layoutSubtreeIfNeeded()
            if let cell = button.cell as? NSButtonCell {
                controlButton.frame = cell.imageRect(forBounds: button.bounds)
            }
        } else {
            controlButton.isHidden = true
            let image = NSImage(systemSymbolName: "timer", accessibilityDescription: AppInfo.name)?
                .withSymbolConfiguration(.init(pointSize: 14, weight: .medium))
            image?.isTemplate = true
            button.image = image
            button.attributedTitle = NSAttributedString(string: "")
            button.toolTip = AppInfo.name + shortcutHint
        }
    }
}

/// A utility window that can take keyboard focus for the search field.
final class TrackerPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
    /// Whose changes to time ⌘Z and ⇧⌘Z undo and redo.
    var tracker: TimeTracker?

    // MARK: Undo

    // The Edit menu sends undo: and redo: down the responder chain. While
    // you're typing, the field has its own undo; otherwise they go to the
    // time you changed.

    /// The text field you're typing in, when it has something to undo or redo.
    private var editorUndo: UndoManager? {
        guard let editor = firstResponder as? NSText else { return nil }
        return editor.undoManager ?? undoManager
    }

    @objc func undo(_ sender: Any?) {
        if let text = editorUndo, text.canUndo { text.undo(); return }
        guard let tracker, tracker.canUndo else { NSSound.beep(); return }
        Task { await tracker.undo() }
    }

    @objc func redo(_ sender: Any?) {
        if let text = editorUndo, text.canRedo { text.redo(); return }
        guard let tracker, tracker.canRedo else { NSSound.beep(); return }
        Task { await tracker.redo() }
    }

    override func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case Selector(("undo:")):
            if let text = editorUndo, text.canUndo {
                item.title = text.undoMenuItemTitle
                return true
            }
            item.title = tracker?.undoLabel.map { "Undo \($0)" } ?? "Undo"
            return tracker?.canUndo == true
        case Selector(("redo:")):
            if let text = editorUndo, text.canRedo {
                item.title = text.redoMenuItemTitle
                return true
            }
            item.title = tracker?.redoLabel.map { "Redo \($0)" } ?? "Redo"
            return tracker?.canRedo == true
        default:
            return super.validateMenuItem(item)
        }
    }

    /// A click anywhere but a text field takes focus out of the field you were
    /// typing in, like clicking off a field on a web page. The click itself
    /// still goes through.
    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown, let content = contentView,
           let hit = content.hitTest(content.convert(event.locationInWindow, from: nil)) {
            if Self.isInTextField(hit) || isInAskField(event) {
                NotificationCenter.default.post(name: .askFieldClicked, object: nil)
            } else if firstResponder is NSText {
                makeFirstResponder(nil)
            }
        }
        super.sendEvent(event)
    }

    /// Escape closes the ask box's list first, then the window as before.
    override func cancelOperation(_ sender: Any?) {
        if EscapeRouter.closeInnermost?() == true { return }
        super.cancelOperation(sender)
    }

    /// SwiftUI's text field isn't always the view under the mouse, so the
    /// ask box also says where it is.
    private func isInAskField(_ event: NSEvent) -> Bool {
        guard let content = contentView, !AskFieldGeometry.frame.isEmpty else { return false }
        let point = content.convert(event.locationInWindow, from: nil)
        let fromTop = content.isFlipped ? point.y : content.bounds.height - point.y
        return AskFieldGeometry.frame.contains(CGPoint(x: point.x, y: fromTop))
    }

    private static func isInTextField(_ view: NSView) -> Bool {
        sequence(first: view, next: \.superview).contains { $0 is NSTextField || $0 is NSTextView }
    }
}

