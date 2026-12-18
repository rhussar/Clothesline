import AppKit
import Carbon
import Combine
import Quartz
import ServiceManagement
import Sparkle
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let line = Line()
    private let updater = SPUStandardUpdaterController(
        startingUpdater: false, updaterDelegate: nil, userDriverDelegate: nil
    )
    private var panel: LinePanel!
    private var statusItem: NSStatusItem!
    private var watcher: ScreenshotWatcher!
    /// In inbox mode, a second watcher on the Desktop. If a macOS version
    /// ignores the screenshot settings (macOS 27 renamed one), captures keep
    /// landing on the Desktop, and they still hang on the line.
    /// Folders chosen in "Watch folders", like the one another
    /// screenshot app saves to.
    private var folderWatchers: [ScreenshotWatcher] = []
    private var airDropWatcher: ScreenshotWatcher?
    private var airDropFocus: (app: NSRunningApplication, expires: TimeInterval)?
    private var clipboardWatcher: ClipboardWatcher!
    private var noteWatcher: NoteWatcher!
    private var signalSources: [DispatchSourceSignal] = []
    private var hotKey: HotKey?
    /// ⌃⌥F searches the line. Fixed, apart from the shortcut that shows it.
    private var searchHotKey: HotKey?
    private var searchBar: SearchBar!
    private let zoom = Zoom()
    private var cancellables = Set<AnyCancellable>()
    private var mouseTimer: Timer?
    private var deletedCleanupTimer: Timer?
    private var statusMenuTracking = false

    /// Whether the panel is ordered in. It can be in and still tucked away
    /// above the top edge, like an auto-hiding Dock.
    private var isPresent = false
    /// Whether the line has slid down into view.
    private var isRevealed = false
    /// Opened on purpose with the shortcut or the menu: it stays down until
    /// the cursor has visited it and left, or the shortcut is pressed again.
    private var pinned = false
    /// A new screenshot shows itself for a moment, then tucks away.
    private var peekUntil = Date.distantPast
    private var hotZoneSince: Date?
    /// After a click in the menu bar the line stays up there hidden until the
    /// pointer leaves the menu bar, so it does not come back over a menu.
    private var menuBarSuppressed = false
    private var clickMonitors: [Any] = []
    private var awaySince: Date?
    /// Whether the line should be up when allowed by the current Space.
    private var wanted = false
    /// Set when you open the line on purpose, so it stays up while empty.
    private var keepOpen = false
    /// Opened on purpose with the shortcut or the menu, which counts over a
    /// full screen app too, until the line tucks away.
    private var openedOnPurpose = false

    /// Resting the pointer in the menu bar can bring the line down.
    static var opensFromMenuBar: Bool {
        get { !UserDefaults.standard.bool(forKey: "menuBarRevealOff") }
        set { UserDefaults.standard.set(!newValue, forKey: "menuBarRevealOff") }
    }

    /// Screenshots and captures from watched folders bring the line down.
    static var peeksAtScreenshots: Bool {
        get { !UserDefaults.standard.bool(forKey: "quietHang") }
        set { UserDefaults.standard.set(!newValue, forKey: "quietHang") }
    }

    /// Clipboard items hang without a preview unless the user turns it on.
    static var peeksAtClipboard: Bool {
        get { UserDefaults.standard.bool(forKey: "peekAtClipboard") }
        set { UserDefaults.standard.set(newValue, forKey: "peekAtClipboard") }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let host = NSHostingView(rootView: LineView(line: line))
        host.sizingOptions = []
        panel = LinePanel(content: host)
        panel.placeOnScreen()
        updateCapacity()

        if Inbox.isEnabled { Inbox.apply() }
        startDeletedCleanup()
        restoreSettingsOnTermination()
        startWatcher()
        refreshAirDropWatcher()
        clipboardWatcher = ClipboardWatcher { [weak self] url in self?.hangClipboardItem(url) }
        if ClipboardWatcher.isEnabled { clipboardWatcher.start() }
        noteWatcher = NoteWatcher { [weak self] in self?.line.refreshNotes() }
        noteWatcher.start()

        registerShortcut()
        searchBar = SearchBar(line: line)
        searchBar.onReturn = { [weak self] in self?.copyFirstMatch() }
        searchBar.onEnd = { [weak self] in self?.endSearch(tuckAway: true) }
        registerSearchShortcut()

        setUpStatusItem()
        updater.startUpdater()
        watchMenuBarClicks()
        watchPutBackKey()

        // Hang on Clothesline, in the menu of images in Finder and other apps.
        NSApp.servicesProvider = self
        NSUpdateDynamicServices()

        Markup.shared.onSaved = { [weak self] url in self?.line.reloadThumbnail(for: url) }
        Share.shared.clearAll()
        Trim.shared.onSaved = { [weak self] url in self?.line.reloadThumbnail(for: url) }
        panel.onScroll = { [weak self] event in
            // Sideways on a trackpad, or the wheel of a mouse.
            let delta = abs(event.scrollingDeltaX) >= abs(event.scrollingDeltaY)
                ? event.scrollingDeltaX : event.scrollingDeltaY
            self?.line.scroll(by: event.hasPreciseScrollingDeltas ? delta : delta * 12)
        }
        line.onFall = { [weak self] item in self?.fall(item) }
        line.onHold = { [weak self] id in self?.hold(id) }
        line.onHangBack = { id in Held.hangBack(id) }
        line.onUndoableAction = { [weak self] in self?.keepUndoAtPointer() }

        line.$items
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.itemsChanged() }
            .store(in: &cancellables)
        if line.liveCount > 0 {
            wanted = true
            refresh()
        }

        // Entering or leaving full screen switches Space. Check again once the
        // switch animation has settled.
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.activeSpaceDidChangeNotification, NSWorkspace.didActivateApplicationNotification] {
            workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] notification in
                MainActor.assumeIsolated {
                    // Opened on purpose counts for the Space it was opened on.
                    if name == NSWorkspace.activeSpaceDidChangeNotification { self?.openedOnPurpose = false }
                    if name == NSWorkspace.didActivateApplicationNotification {
                        self?.restoreAirDropFocus(after: notification)
                    }
                    self?.refresh()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                        self?.refresh()
                        self?.keepOnActiveSpace()
                    }
                }
            }
        }

        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.panel.placeOnScreen()
                self?.updateCapacity()
            }
        }

        if !Inbox.wasOffered {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                self?.offerInbox()
                self?.offerCopying()
            }
        } else if !Self.copyingOffered {
            // Updated from a version that only hung screenshots: shown once.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in self?.offerCopying() }
        } else if Self.shouldOfferLogin {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { Self.offerLogin() }
        }

        if !UserDefaults.standard.bool(forKey: "welcomed") {
            UserDefaults.standard.set(true, forKey: "welcomed")
            keepOpen = true
            wanted = true
            refresh()
            reveal(pinned: true)
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
                guard let self, self.line.liveCount == 0 else { return }
                self.keepOpen = false
                self.wanted = false
                self.refresh()
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        if Inbox.isEnabled { Inbox.restore() }
        deletedCleanupTimer?.invalidate()
        Share.shared.clearAll()
    }

    // MARK: Deleted screenshots

    private func startDeletedCleanup() {
        DeletedScreenshots.purgeExpired()
        let timer = Timer(timeInterval: 3600, repeats: true) { _ in
            DeletedScreenshots.purgeExpired()
        }
        RunLoop.main.add(timer, forMode: .common)
        deletedCleanupTimer = timer
    }

    private func chooseDeletedFiles() {
        do { try DeletedScreenshots.prepare() }
        catch { NSSound.beep(); return }
        let picker = NSOpenPanel()
        picker.directoryURL = DeletedScreenshots.folder
        picker.canChooseFiles = true
        picker.canChooseDirectories = false
        picker.allowsMultipleSelection = true
        picker.resolvesAliases = false
        picker.prompt = L("Restore")
        picker.message = L("Choose deleted files to restore to their original folders.")
        NSApp.activate(ignoringOtherApps: true)
        guard picker.runModal() == .OK else { return }
        let result = line.restoreDeleted(picker.urls)
        if !result.restored.isEmpty { prepareLine(on: nil, peek: true) }
        if !result.failed.isEmpty {
            let alert = NSAlert()
            alert.messageText = L("Could not restore some files")
            alert.informativeText = result.failed.map(\.lastPathComponent).joined(separator: "\n")
            alert.runModal()
        }
    }

    // MARK: Inbox mode

    private func startWatcher() {
        watcher?.stop()
        watcher = ScreenshotWatcher(
            onNew: { [weak self] url in self?.hangCapture(url, screenshot: true) },
            onChange: { [weak self] in self?.line.prune() })
        watcher.start()
        folderWatchers.forEach { $0.stop() }
        folderWatchers = []
        // A folder may also be watched for screenshots, like the Desktop; an
        // image both report hangs once.
        for folder in Self.extraFolders {
            let extra = ScreenshotWatcher(
                folder: folder, mode: .images,
                onNew: { [weak self] url in self?.hangCapture(url) },
                onChange: { [weak self] in self?.line.prune() })
            extra.start()
            folderWatchers.append(extra)
        }
    }

    private static var hangsAirDroppedImages: Bool {
        get { UserDefaults.standard.bool(forKey: "hangAirDroppedImages") }
        set { UserDefaults.standard.set(newValue, forKey: "hangAirDroppedImages") }
    }

    private func refreshAirDropWatcher() {
        guard Self.hangsAirDroppedImages else {
            airDropWatcher?.stop()
            airDropWatcher = nil
            airDropFocus = nil
            return
        }
        guard airDropWatcher == nil,
              let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first else { return }
        let watcher = ScreenshotWatcher(
            folder: downloads, mode: .airDrop,
            onNew: { [weak self] url in self?.hangAirDrop(url) },
            onChange: { [weak self] in self?.line.prune() })
        airDropWatcher = watcher
        watcher.start()
    }

    private func hangAirDrop(_ url: URL) {
        do {
            let imported = try ScreenshotWatcher.importAirDrop(url, into: Inbox.airDropFolder)
            if let app = NSWorkspace.shared.frontmostApplication,
               app.activationPolicy == .regular, app.bundleIdentifier != "com.apple.finder" {
                airDropFocus = (app, ProcessInfo.processInfo.systemUptime + 1)
            }
            hangCapture(imported)
        } catch {
            NSLog("Clothesline: could not move AirDropped image into the inbox: \(error.localizedDescription)")
            hangCapture(url)
        }
    }

    /// Finder can come forward even when AirDrop's reveal found no file.
    /// Give focus back if Finder activates immediately after an import and
    /// there was no recent input that could have opened it on purpose.
    private func restoreAirDropFocus(after notification: Notification) {
        guard let focus = airDropFocus else { return }
        airDropFocus = nil
        guard ProcessInfo.processInfo.systemUptime < focus.expires,
              let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              app.bundleIdentifier == "com.apple.finder", app.isActive,
              [CGEventType.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown].allSatisfy({
                  CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) > 0.3
              })
        else { return }
        focus.app.activate()
    }

    /// Up to three folders: enough for another screenshot app or an export
    /// folder, few enough that screenshots still have room on the line.
    static let maxExtraFolders = 3

    /// The folders from "Watch folders" that still exist. New images in
    /// them hang like screenshots; taking one down leaves the file there.
    static var extraFolders: [URL] {
        get {
            let paths = UserDefaults.standard.stringArray(forKey: "extraFolders") ?? []
            return paths.compactMap { path in
                var isDir: ObjCBool = false
                guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else { return nil }
                return URL(fileURLWithPath: path, isDirectory: true)
            }
        }
        set { UserDefaults.standard.set(newValue.map(\.path), forKey: "extraFolders") }
    }

    /// Each new screenshot goes to the clipboard as it hangs.
    static var copiesScreenshots: Bool {
        get { UserDefaults.standard.bool(forKey: "copyScreenshots") }
        set { UserDefaults.standard.set(newValue, forKey: "copyScreenshots") }
    }

    private func chooseExtraFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = L("Watch")
        panel.message = L("New images saved to this folder will hang on the line.")
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url, Self.extraFolders.count < Self.maxExtraFolders,
              !Self.extraFolders.contains(where: { $0.standardizedFileURL == url.standardizedFileURL }) else { return }
        Self.extraFolders.append(url)
        startWatcher()
    }

    private func setInbox(_ on: Bool) {
        Inbox.isEnabled = on
        if on { Inbox.apply() } else { Inbox.restore() }
        startWatcher()
    }

    /// Asked once. Changing system settings is the user's call, never ours.
    private func offerInbox() {
        Inbox.wasOffered = true
        let alert = NSAlert()
        alert.messageText = L("Let Clothesline handle your screenshots?")
        alert.informativeText = L(
            "Screenshots will hang on the line the instant you take them, without the floating thumbnail, and will not pile up on your Desktop. Drag one to a folder to keep it, or discard it with the cross. You can turn this off from the menu bar, and your settings come back when Clothesline quits.")
        alert.addButton(withTitle: L("Turn on"))
        alert.addButton(withTitle: L("Not now"))
        if let icon = NSImage(named: "Clothesline") ?? NSApp.applicationIconImage { alert.icon = icon }
        // A menu bar app that does not open at login is gone after the first
        // restart, so the first launch offers it too, ticked.
        let login = Self.shouldOfferLogin ? NSButton(checkboxWithTitle: L("Open at login"), target: nil, action: nil) : nil
        if let login {
            login.state = .on
            alert.accessoryView = login
            Self.loginOffered()
        }
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn { setInbox(true) }
        if login?.state == .on { Self.openAtLogin() }
    }

    // MARK: Hang what you copy

    private static let copyingOfferedKey = "copyingOffered"
    private static var copyingOffered: Bool {
        get { UserDefaults.standard.bool(forKey: copyingOfferedKey) }
        set { UserDefaults.standard.set(newValue, forKey: copyingOfferedKey) }
    }

    /// Asked once, on the first launch or the first after an update: what
    /// you copy can hang too. Each kind is ticked and shown, but nothing is
    /// kept until Turn on. Open at login rides along when it is due, so an
    /// update asks one thing, not two.
    private func offerCopying() {
        Self.copyingOffered = true
        let alert = NSAlert()
        alert.messageText = L("Hang what you copy too?")
        alert.informativeText = L("Images, text and links you copy can hang on the line as well: text as a note, a link with its site. They stay on this Mac, and nothing is ever kept from a password field. Change it anytime under Clipboard in the menu bar.")
        alert.addButton(withTitle: L("Turn on"))
        alert.addButton(withTitle: L("Not now"))
        if let icon = NSImage(named: "Clothesline") ?? NSApp.applicationIconImage { alert.icon = icon }
        let kinds: [(String, ReferenceWritableKeyPath<ClipboardWatcher.Type, Bool>)] = [
            (L("Images"), \.imagesEnabled), (L("Text"), \.textEnabled), (L("Links"), \.linksEnabled),
        ]
        let boxes = kinds.map { kind -> NSButton in
            let box = NSButton(checkboxWithTitle: kind.0, target: nil, action: nil)
            box.state = .on
            return box
        }
        let login = Self.shouldOfferLogin ? NSButton(checkboxWithTitle: L("Open at login"), target: nil, action: nil) : nil
        login?.state = .on
        if login != nil { Self.loginOffered() }
        let stack = NSStackView(views: boxes + (login.map { [$0] } ?? []))
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        // Open at login is a separate question: a little apart.
        if login != nil { stack.setCustomSpacing(14, after: boxes[boxes.count - 1]) }
        stack.frame = NSRect(x: 0, y: 0, width: 240, height: stack.fittingSize.height)
        alert.accessoryView = stack
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn {
            for (kind, box) in zip(kinds, boxes) { ClipboardWatcher.self[keyPath: kind.1] = box.state == .on }
            refreshClipboardWatcher()
        }
        if login?.state == .on { Self.openAtLogin() }
    }

    // MARK: Open at login

    private static let loginOfferedKey = "loginOfferedVersion"
    private static var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
    }

    /// Each install or update asks once whether Clothesline should open at
    /// login, unless it already does.
    private static var shouldOfferLogin: Bool {
        SMAppService.mainApp.status != .enabled
            && UserDefaults.standard.string(forKey: loginOfferedKey) != version
    }

    private static func loginOffered() {
        UserDefaults.standard.set(version, forKey: loginOfferedKey)
    }

    private static func offerLogin() {
        loginOffered()
        let alert = NSAlert()
        alert.messageText = L("Open Clothesline at login?")
        alert.informativeText = L("Clothesline does not open when you log in, so after a restart the line is gone until you open it again.")
        alert.addButton(withTitle: L("Open at login"))
        alert.addButton(withTitle: L("Not now"))
        if let icon = NSImage(named: "Clothesline") ?? NSApp.applicationIconImage { alert.icon = icon }
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn { openAtLogin() }
    }

    /// Turned off in System Settings, macOS asks for approval there.
    private static func openAtLogin() {
        guard SMAppService.mainApp.status != .enabled else { return }
        toggleLaunchAtLogin()
        if SMAppService.mainApp.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
    }

    /// Watching the clipboard is opt in, from the menu bar only.
    private func refreshClipboardWatcher() {
        if ClipboardWatcher.isEnabled { clipboardWatcher.start() } else { clipboardWatcher.stop() }
        updateStatusIcon()
    }

    /// Quitting from the menu or logging out runs applicationWillTerminate.
    /// A plain kill does not, so settings are also restored on those signals.
    private func restoreSettingsOnTermination() {
        for sig in [SIGTERM, SIGINT, SIGHUP] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler {
                if Inbox.isEnabled { Inbox.restore() }
                exit(0)
            }
            source.resume()
            signalSources.append(source)
        }
    }

    // MARK: Showing and hiding

    /// An empty line goes away, unless it was opened on purpose.
    private func itemsChanged() {
        updateStatusIcon()
        Held.forget(except: Set(line.items.filter { !$0.falling && $0.held }.map(\.id)))
        guard line.liveCount == 0, !keepOpen, undoAnchor == nil else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { [weak self] in
            guard let self, self.line.liveCount == 0, !self.keepOpen, self.undoAnchor == nil else { return }
            self.wanted = false
            self.refresh()
        }
    }

    /// Readies the line on the capture's screen, or the one under the pointer.
    private func prepareLine(on screen: NSScreen?, peek: Bool) {
        panel.placeOnScreen(screen)
        updateCapacity()
        wanted = true
        refresh()
        if peek { reveal(peekFor: 2.5) }
    }

    private func hangClipboardItem(_ url: URL) {
        if Self.peeksAtClipboard { prepareLine(on: nil, peek: true) }
        guard line.hang(url) != nil else {
            itemsChanged()
            return
        }
        if !wanted {
            wanted = true
            refresh()
        }
    }

    // MARK: The capture flying to the line

    /// A new screenshot lifts off from where it was taken and flies to its
    /// place on the line. Without a known capture area it simply drops in.
    private func hangCapture(_ url: URL, screenshot: Bool = false) {
        // Several watchers may report a file we just saved. Keep ignoring
        // that same file after either a move or a copy.
        guard !line.isDesktopSave(url) else { return }
        // Already hanging: a photo put back with ⌘Z comes out of the Trash
        // into the folder, and the watcher sees it arrive. It must not pull
        // the line over to the screen it was first taken on.
        guard !line.items.contains(where: { $0.url.standardizedFileURL == url.standardizedFileURL && !$0.falling })
        else { return }
        let from = captureRect(of: url)
        let screen = from.flatMap { from in
            NSScreen.screens.first { NSMouseInRect(CGPoint(x: from.midX, y: from.midY), $0.frame, false) }
        }
        // When previews are on, the oldest photo can fall in view as the new
        // one flies in.
        prepareLine(on: screen, peek: Self.peeksAtScreenshots)
        // A screenshot macOS took already played its shutter, so it hangs
        // without a chime of its own. Unmarked captures keep the chime.
        guard let id = line.hang(url, quietly: from != nil, flying: from != nil) else {
            // Nothing hung after all, so an empty line goes away again.
            itemsChanged()
            return
        }
        // Recordings hang from the same folder, but the option is for screenshots.
        if screenshot, Self.copiesScreenshots, !isRecording(url) { line.copy(id) }
        guard let from else { return }
        // Let the line come down and lay out before measuring the landing spot.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { [weak self] in
            self?.fly(id, from: from)
        }
    }

    private func fly(_ id: UUID, from: CGRect) {
        guard isPresent, isRevealed, !Self.reducesMotion, CaptureFlight.flightsInProgress < 2,
              let screen = panel.screen,
              let to = cardFrame(for: id),
              let item = line.items.first(where: { $0.id == id }) else {
            line.land(id)
            return
        }
        // Sharp enough while it starts out at the captured size, which a
        // full Retina screen would otherwise take at full resolution.
        let pixels = Int(max(from.width, from.height) * screen.backingScaleFactor)
        guard let image = makeThumbnail(item.url, maxPixels: min(1500, max(400, pixels)))?
            .cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            line.land(id)
            return
        }
        CaptureFlight.fly(image: image, from: from, to: to, tilt: CGFloat(item.tilt), on: screen) { [weak self] in
            self?.line.land(id)
        }
    }

    /// A discarded card falls over the whole screen, from where it hangs.
    /// Reduce motion in Accessibility settings: photos land and leave
    /// without flying across the screen or falling down it.
    private static var reducesMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    private func fall(_ item: Pegged) {
        guard isPresent, isRevealed, !item.flying, !Self.reducesMotion, let screen = panel.screen,
              let card = cardFrame(for: item.id),
              let image = item.thumb.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
        CaptureFlight.fall(image: image, card: card, tilt: CGFloat(item.tilt), pinned: item.kept, on: screen)
    }

    /// Where a card will hang, in screen coordinates, using the same layout
    /// as the line view.
    private func cardFrame(for id: UUID) -> CGRect? {
        guard let index = line.items.firstIndex(where: { $0.id == id }) else { return nil }
        let width = panel.frame.width
        let x = Layout.x(index: index, count: line.items.count, width: width,
                         visible: line.visibleCount, scroll: line.scroll, pinned: line.pinnedLead)
        let viewTop = Layout.ropeY(x: x, width: width) - Layout.pinAbove
        let cardTop = viewTop + PeggedView.cardOffsetBelowTop
        let size = PeggedView.cardSize(for: line.items[index].thumb.size)
        return CGRect(x: panel.frame.minX + x - size.width / 2,
                      y: panel.frame.maxY - cardTop - size.height,
                      width: size.width, height: size.height)
    }

    /// Decides whether the panel is ordered in at all: something to show,
    /// and no full screen app on that screen unless you asked for the line.
    private func refresh() {
        let screen = panel.screen ?? LinePanel.screenUnderPointer()
        let inFullScreen = screen.map(FullScreen.isActive(on:)) ?? false
        let blocked = inFullScreen && !FullScreen.showLineOver && !openedOnPurpose
        if wanted && !blocked {
            if let screen { panel.placeOnScreen(screen, inFullScreen: inFullScreen) }
            present()
        } else {
            dismiss()
        }
        // The cursor is watched while there is a line, even tucked away,
        // to notice it pushing against the top edge.
        if wanted { startMouseTracking() } else { stopMouseTracking() }
    }

    private func present() {
        guard !isPresent else { return }
        isPresent = true
        panel.alphaValue = 1
        // The window itself only comes in while the line is down; see setRevealed.
        if isRevealed { orderLineFront() }
    }

    private func dismiss() {
        guard isPresent else { return }
        isPresent = false
        setRevealed(false)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self, !self.isPresent else { return }
            self.panel.orderOut(nil)
        }
    }

    /// The line is one window on every Space. After a long time running,
    /// macOS can leave it bound to a single Space, where ordering it in does
    /// nothing on the others while captures keep arriving (#80). Quitting and
    /// opening the app again fixes it because the window is new, so do the
    /// same here: a fresh window with the same contents, in the same place.
    private func keepOnActiveSpace() {
        guard isPresent, isRevealed, panel.isVisible, !panel.isOnActiveSpace else { return }
        log.notice("The line was not on the active Space; making its window again")
        let old = panel!
        let content = old.contentView
        old.contentView = NSView()
        old.orderOut(nil)
        let fresh = LinePanel(content: content ?? NSView())
        fresh.onScroll = old.onScroll
        fresh.setFrame(old.frame, display: false)
        fresh.level = old.level
        fresh.ignoresMouseEvents = old.ignoresMouseEvents
        fresh.alphaValue = old.alphaValue
        panel = fresh
        fresh.orderFrontRegardless()
    }

    private func orderLineFront() {
        panel.orderFrontRegardless()
        DispatchQueue.main.async { [weak self] in self?.keepOnActiveSpace() }
        // The window server can report the old Space until the reveal settles.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            self?.keepOnActiveSpace()
        }
    }

    private func reveal(pinned: Bool = false, peekFor seconds: TimeInterval = 0) {
        guard isPresent else { return }
        if pinned { self.pinned = true }
        if seconds > 0 { peekUntil = Date().addingTimeInterval(seconds) }
        awaySince = nil
        setRevealed(true)
    }

    private func setRevealed(_ on: Bool) {
        guard on != isRevealed else { return }
        isRevealed = on
        line.revealed = on
        // It always comes down showing the newest.
        if on { line.scroll = 0 }
        // Tucked away, the line leaves no window behind: an invisible strip
        // over the top of the screen would still sit above other apps for
        // anything that checks what is on top, like screen automation.
        if on {
            if isPresent { orderLineFront() }
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                guard let self, !self.isRevealed else { return }
                self.panel.orderOut(nil)
            }
        }
        if !on {
            // Tucked away by any means, a search under way ends with it.
            if searchBar?.isShown == true { endSearch(tuckAway: false) }
            zoom.hide()
            undoAnchor = nil
            holdPutBackKey(statusMenuTracking)
            line.clearSelection()
            holdSelectionKeys(false)
            pinned = false
            peekUntil = .distantPast
            panel.ignoresMouseEvents = true
            // Opened on purpose lasts until the line tucks away, however that
            // happens: an empty line then goes, as with the shortcut, and over
            // a full screen app the line goes too.
            if keepOpen || openedOnPurpose {
                keepOpen = false
                openedOnPurpose = false
                if line.liveCount == 0 { wanted = false }
                refresh()
            }
        }
    }

    // MARK: Searching the line


    /// Brings the line down and opens the search field under it.
    private func startSearch() {
        if !isRevealed { toggle() }
        keepOpen = true
        pinned = true
        searchBar.show(below: panel.frame, level: panel.level)
    }

    /// Return copies the newest photo, note or link that matches, and the
    /// line goes back up, as after picking a result in Spotlight.
    private func copyFirstMatch() {
        guard line.isSearching, let item = line.shown.last(where: { !$0.falling }) else { return }
        line.copy(item.id)
        endSearch(tuckAway: true)
    }

    /// The whole line comes back. With Escape it also tucks away; after a
    /// click elsewhere it stays as it is.
    private func endSearch(tuckAway: Bool) {
        line.query = ""
        searchBar.hide()
        if tuckAway, isRevealed { setRevealed(false) }
    }

    @objc private func toggle() {
        if isRevealed {
            setRevealed(false)
        } else {
            keepOpen = true
            wanted = true
            openedOnPurpose = true
            panel.placeOnScreen()
            updateCapacity()
            refresh()
            reveal(pinned: true)
        }
    }

    private func startMouseTracking() {
        guard mouseTimer == nil else { return }
        let timer = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        mouseTimer = timer
    }

    private func stopMouseTracking() {
        mouseTimer?.invalidate()
        mouseTimer = nil
        panel.ignoresMouseEvents = true
        holdPutBackKey(statusMenuTracking)
        holdPhotoKeys(over: nil)
        holdSelectionKeys(false)
    }

    /// How long the cursor rests against the top edge before the line comes
    /// down. Short enough to feel instant, long enough that a quick trip to
    /// the menu bar does not trigger it.
    private static let revealDelay: TimeInterval = 0.25

    /// The menu bar strip at the top of a screen. With an auto-hiding menu
    /// bar the visible frame reaches the top, so the system thickness is used.
    static func menuBarBand(of screen: NSScreen) -> NSRect {
        var h = screen.frame.maxY - screen.visibleFrame.maxY
        if h < 1 { h = max(NSStatusBar.system.thickness, screen.safeAreaInsets.top) }
        return NSRect(x: screen.frame.minX, y: screen.frame.maxY - h, width: screen.frame.width, height: h)
    }

    /// The camera notch, or a narrow strip at the center of a notchless display.
    static func revealBand(of screen: NSScreen) -> NSRect {
        let bar = menuBarBand(of: screen)
        if let left = screen.auxiliaryTopLeftArea, let right = screen.auxiliaryTopRightArea,
           left.width + right.width < bar.width {
            return NSRect(x: bar.minX + left.width, y: bar.minY,
                          width: bar.width - left.width - right.width, height: bar.height)
        }
        let width = min(240, bar.width)
        return NSRect(x: bar.midX - width / 2, y: bar.minY, width: width, height: bar.height)
    }

    /// A click anywhere in the top bar of any screen, a menu or an icon, puts the line away.
    private func watchMenuBarClicks() {
        let handler: (NSEvent?) -> Void = { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                // A new click ends the previous menu interaction. If this
                // click performs another undoable action it gets a new anchor.
                self.releaseUndoAnchor()
                let p = NSEvent.mouseLocation
                guard NSScreen.screens.contains(where: { NSMouseInRect(p, Self.menuBarBand(of: $0), false) }) else { return }
                self.menuBarSuppressed = true
                self.hotZoneSince = nil
                if self.isRevealed {
                    self.pinned = false
                    self.setRevealed(false)
                }
            }
        }
        if let global = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown], handler: handler) {
            clickMonitors.append(global)
        }
        if let local = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown], handler: { e in handler(e); return e }) {
            clickMonitors.append(local)
        }
    }
    /// How long the cursor is away before the line tucks back up.
    private static let retractDelay: TimeInterval = 0.5

    private func tick() {
        let mouse = NSEvent.mouseLocation
        let now = Date()

        let screenUnderPointer = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) }
        let inMenuBar = screenUnderPointer.map { NSMouseInRect(mouse, Self.menuBarBand(of: $0), false) } ?? false
        if !inMenuBar { menuBarSuppressed = false }
        let inRevealBand = screenUnderPointer.map { NSMouseInRect(mouse, Self.revealBand(of: $0), false) } ?? false

        guard isRevealed else {
            holdPutBackKey(statusMenuTracking || isAtUndoAnchor(mouse))
            holdPhotoKeys(over: nil)
            holdSelectionKeys(false)
            line.closeGaps()
            // Resting in the middle of the menu bar brings the line down on
            // that screen. Pushing against the top edge is part of it, and it
            // also works when another display sits above and the pointer
            // never stops.
            // An empty line stays up there: only the shortcut and the menu
            // bring it down on purpose.
            if line.liveCount > 0, Self.opensFromMenuBar, let screen = screenUnderPointer,
               inRevealBand, !menuBarSuppressed, !FullScreen.blocksLine(on: screen) {
                let since = hotZoneSince ?? now
                hotZoneSince = since
                if now.timeIntervalSince(since) >= Self.revealDelay {
                    hotZoneSince = nil
                    if panel.screen != screen {
                        panel.placeOnScreen()
                        updateCapacity()
                    }
                    refresh()
                    reveal()
                }
            } else {
                hotZoneSince = nil
            }
            return
        }

        updateMousePassThrough(mouse)
        updateZoom(mouse)

        // The line's zone runs from its lowest point up to the top of the
        // screen, menu bar included, so moving up never hides it.
        var zone = panel.frame
        if let screen = panel.screen { zone.size.height = screen.frame.maxY - zone.minY }
        let inside = NSMouseInRect(mouse, zone, false)
        // While searching, the keys belong to the search field: Space and
        // Delete type, and ⌘Z undoes typing.
        let searching = searchBar?.isShown == true
        let atUndoAnchor = isAtUndoAnchor(mouse)
        if inside && pinned && !searching { pinned = false }
        holdPutBackKey((statusMenuTracking || inside || atUndoAnchor) && !searching && !GrabView.isShowingMenu && !Share.shared.isOpen)
        holdPhotoKeys(over: inside && !searching ? photo(under: mouse) : nil)
        holdSelectionKeys(inside && !searching && !GrabView.isShowingMenu && !Share.shared.isOpen)
        // Gaps left by discarded photos close once the pointer moves away.
        if !inside { line.closeGaps() }

        // A search keeps the line down until Escape or a click elsewhere.
        let busy = pinned || searching || atUndoAnchor || GrabView.isDragging || GrabView.isShowingMenu || Share.shared.isOpen
            || line.pressedID != nil || now < peekUntil
        if inside || busy {
            awaySince = nil
        } else {
            let since = awaySince ?? now
            awaySince = since
            if now.timeIntervalSince(since) >= Self.retractDelay {
                awaySince = nil
                setRevealed(false)
            }
        }
    }

    /// The card under the pointer opens larger below the line. Not while
    /// dragging, in a card's menu, or while one of our windows is in front,
    /// like Quick Look.
    private func updateZoom(_ mouse: NSPoint) {
        guard Zoom.isEnabled, !GrabView.isDragging, !GrabView.isShowingMenu, NSApp.keyWindow == nil,
              let screen = panel.screen else {
            zoom.hide()
            return
        }
        let local = panel.convertPoint(fromScreen: mouse)
        let flipped = CGPoint(x: local.x, y: panel.frame.height - local.y)
        let hit = line.hitRects.first { $0.value.contains(flipped) }
        let item = hit.flatMap { hit in line.items.first { $0.id == hit.key && !$0.falling && !$0.flying } }
        let card = hit.map {
            CGRect(x: panel.frame.minX + $0.value.minX, y: panel.frame.maxY - $0.value.maxY,
                   width: $0.value.width, height: $0.value.height)
        }
        zoom.update(item, card: card, on: screen)
    }

    /// The panel spans the whole width of the screen, so it only accepts the
    /// mouse while the cursor is over a photo. Everywhere else, clicks go to
    /// whatever is underneath.
    private func updateMousePassThrough(_ mouse: NSPoint) {
        guard !GrabView.isDragging else { return }
        let local = panel.convertPoint(fromScreen: mouse)
        let flipped = CGPoint(x: local.x, y: panel.frame.height - local.y)
        var overPhoto = line.hitRects.values.contains { $0.insetBy(dx: -4, dy: -4).contains(flipped) }
        // A line longer than the screen also takes the band the photos hang
        // in, gaps included, so a swipe anywhere along it moves it.
        if !overPhoto, line.items.count > line.visibleCount, Line.keepOnLine != nil {
            let band = line.hitRects.values.reduce(CGRect.null) { $0.union($1) }
            overPhoto = !band.isNull && flipped.y >= band.minY - 4 && flipped.y <= band.maxY + 4
        }
        if panel.ignoresMouseEvents == overPhoto {
            panel.ignoresMouseEvents = !overPhoto
        }
    }

    // MARK: Holding

    /// Takes a photo off the line to hold in front of you. The line goes
    /// up, so it is out of the way of the photo you are looking at.
    private func hold(_ id: UUID) {
        guard let item = line.items.first(where: { $0.id == id && !$0.falling && !$0.held }) else { return }
        line.setHeld(id, true)
        Held.show(id, url: item.url, line: line) { [weak self] id, frame in self?.hangBack(id, from: frame) }
    }

    /// Back onto its clip: the line comes down and the photo flies home.
    private func hangBack(_ id: UUID, from frame: CGRect) {
        line.setHeld(id, false)
        prepareLine(on: NSScreen.screens.first { $0.frame.intersects(frame) }, peek: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { [weak self] in
            self?.fly(id, from: frame)
        }
    }

    // MARK: Hang on Clothesline

    /// The service macOS lists for images and text files in Finder and
    /// elsewhere. What you hang yourself is pinned, and the line comes down
    /// to show it. A text file is copied in as a note.
    @objc func hangOnLine(_ pasteboard: NSPasteboard, userData: String?,
                          error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        let urls = pasteboard.readObjects(forClasses: [NSURL.self],
                                          options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        guard !urls.isEmpty else { return }
        prepareLine(on: nil, peek: true)
        var any = false
        for url in urls {
            let hung = NoteFolder.isTextFile(url) ? NoteFolder.adopt(url) : url
            if let hung, line.hangKept(hung) { any = true }
        }
        if !any { NSSound.beep() }
    }

    // MARK: Keys over a photo

    /// Delete and Space while the pointer rests on a photo: Delete does what
    /// its corner button does, Space takes a quick look, as in Finder. Like
    /// ⌘Z, they are borrowed as hot keys only then, so every other app keeps
    /// them.
    private var photoKeys: [HotKey] = []
    private var photoKeysFor: UUID?

    private func holdPhotoKeys(over id: UUID?) {
        let id = id.flatMap { id in line.items.first { $0.id == id && !$0.falling && !$0.held }?.id }
        guard id != photoKeysFor else { return }
        photoKeysFor = id
        photoKeys = []
        guard let id else { return }
        photoKeys = [
            HotKey(Shortcut(keyCode: kVK_Delete, modifiers: [], key: "\u{8}")) { [weak self] in
                guard let line = self?.line else { return }
                let ids = line.selectedItems.map(\.id)
                if ids.isEmpty { line.pressCorner(id) } else { line.discard(ids) }
            },
            HotKey(Shortcut(keyCode: kVK_Space, modifiers: [], key: " ")) { [weak self] in
                self?.quickLookToggle(id)
            },
        ].compactMap { $0 }
    }

    /// Like Delete and undo, these belong to the line only while the
    /// pointer is over it. Selection never takes focus from another app.
    private var selectionKeys: [HotKey] = []
    private var selectionKeysHeld = false

    private func holdSelectionKeys(_ hold: Bool) {
        let hold = hold && !line.selectedIDs.isEmpty
        guard hold != selectionKeysHeld else { return }
        selectionKeysHeld = hold
        selectionKeys = []
        guard hold else { return }
        selectionKeys = [
            HotKey(Shortcut(keyCode: kVK_Escape, modifiers: [], key: "\u{1b}")) { [weak self] in
                self?.line.clearSelection()
            },
            HotKey(Shortcut(keyCode: kVK_ANSI_C, modifiers: [.command], key: "c")) { [weak self] in
                guard let line = self?.line else { return }
                line.copy(line.selectedItems.map(\.id))
            },
        ].compactMap { $0 }
    }

    /// The photo whose card is under the pointer, if any.
    private func photo(under mouse: NSPoint) -> UUID? {
        let local = panel.convertPoint(fromScreen: mouse)
        let flipped = CGPoint(x: local.x, y: panel.frame.height - local.y)
        return line.hitRects.first { $0.value.contains(flipped) }?.key
    }

    /// Space opens Quick Look, and closes it again if it is already open.
    private func quickLookToggle(_ id: UUID) {
        if QLPreviewPanel.sharedPreviewPanelExists(), let panel = QLPreviewPanel.shared(), panel.isVisible {
            panel.orderOut(nil)
        } else {
            line.quickLook(id)
        }
    }

    // MARK: Putting back

    /// ⌘Z while the pointer is on the line or where its menu just closed.
    /// The line never takes the keyboard, so it only borrows ⌘Z then as a
    /// hot key. Everywhere else
    /// ⌘Z stays the undo of the app you are in.
    private var putBackKey: HotKey?
    private var putBackMonitor: Any?
    private var undoAnchor: (point: NSPoint, application: pid_t?)?

    /// Key events delivered to Clothesline itself also need a route to undo,
    /// such as after a menu activates it. The global hot key covers other
    /// apps; this consumes only a local key in the same narrow undo scope.
    private func watchPutBackKey() {
        putBackMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.putBackKey != nil,
                  !GrabView.isShowingMenu, !Share.shared.isOpen,
                  Int(event.keyCode) == Shortcut.putBack.keyCode,
                  event.modifierFlags.intersection([.command, .control, .option, .shift]) == .command else { return event }
            self.putBack()
            return nil
        }
    }

    private func keepUndoAtPointer() {
        guard isRevealed || statusMenuTracking else { return }
        undoAnchor = (NSEvent.mouseLocation, NSWorkspace.shared.frontmostApplication?.processIdentifier)
        holdPutBackKey(true)
    }

    /// A context menu can end below the photo band. Keep that spot part of
    /// the undo interaction until the pointer moves, another app is chosen,
    /// or a new click starts something else. Other apps keep their own undo.
    private func isAtUndoAnchor(_ point: NSPoint) -> Bool {
        guard let anchor = undoAnchor else { return false }
        guard line.canPutBack,
              abs(point.x - anchor.point.x) <= 12, abs(point.y - anchor.point.y) <= 12,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == anchor.application else {
            releaseUndoAnchor()
            return false
        }
        return true
    }

    private func releaseUndoAnchor() {
        guard undoAnchor != nil else { return }
        undoAnchor = nil
        holdPutBackKey(statusMenuTracking)
        itemsChanged()
    }

    /// Set when another app holds ⌘Z, so it is not asked for again on every
    /// tick, only the next time the pointer comes to the line.
    private var putBackKeyRefused = false

    private func holdPutBackKey(_ hold: Bool) {
        guard hold && line.canPutBack else {
            putBackKey = nil
            putBackKeyRefused = false
            return
        }
        guard putBackKey == nil, !putBackKeyRefused else { return }
        putBackKey = HotKey(Shortcut.putBack) { [weak self] in self?.putBack() }
        putBackKeyRefused = putBackKey == nil
    }

    /// From the menu the line is usually up, so it comes down for a moment
    /// to show the photos going back.
    private func putBack() {
        if !isRevealed {
            panel.placeOnScreen()
            updateCapacity()
            wanted = true
            refresh()
            reveal(peekFor: 2.5)
        }
        line.putBack()
        if let menu = statusItem?.menu { StatusMenuItem.refreshItems(in: menu) }
    }

    // MARK: Shortcut

    private func registerShortcut() {
        hotKey = nil
        guard let shortcut = Shortcut.current else { return }
        hotKey = HotKey(shortcut) { [weak self] in self?.toggle() }
    }

    private func registerSearchShortcut() {
        searchHotKey = nil
        guard let shortcut = Shortcut.search else { return }
        searchHotKey = HotKey(shortcut) { [weak self] in self?.startSearch() }
    }

    private func changeShortcut() {
        record(\.current, register: registerShortcut, other: registerSearchShortcut,
               registered: { [weak self] in self?.hotKey != nil })
    }

    private func changeSearchShortcut() {
        record(\.search, register: registerSearchShortcut, other: registerShortcut,
               registered: { [weak self] in self?.searchHotKey != nil })
    }

    /// Both shortcuts are off while recording, so pressing either one
    /// records it instead of showing or searching the line.
    private func record(_ setting: ReferenceWritableKeyPath<Shortcut.Type, Shortcut?>,
                        register: @escaping () -> Void, other: @escaping () -> Void,
                        registered: @escaping () -> Bool) {
        hotKey = nil
        searchHotKey = nil
        ShortcutRecorder.shared.record { result in
            // The other one first, so taking its keys fails below.
            other()
            if let result {
                let previous = Shortcut.self[keyPath: setting]
                Shortcut.self[keyPath: setting] = result
                register()
                // Taken by another app, or by the other shortcut: keep the
                // one that worked.
                if result != nil && !registered() {
                    NSSound.beep()
                    Shortcut.self[keyPath: setting] = previous
                }
            }
            register()
        }
    }

    private func setKeep(_ n: Int?) {
        guard n != Line.keepOnLine else { return }
        Line.keepOnLine = n
        updateCapacity()
        line.trim()
    }

    private func setSize(_ size: Layout.Size) {
        guard size != Layout.size else { return }
        Layout.size = size
        panel.placeOnScreen(panel.screen)
        updateCapacity()
        line.reloadThumbnails()
    }

    private func updateCapacity() {
        let usable = panel.frame.width - 200
        let fits = max(3, min(12, Int(usable / Layout.spacing)))
        line.visibleCount = fits
        line.maxItems = max(fits, Line.keepOnLine ?? fits)
    }

    // MARK: Menu bar

    private func setUpStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        updateStatusIcon()
        let menu = NSMenu()
        // Items say themselves whether they can be used, like Take everything
        // down on an empty line.
        menu.autoenablesItems = false
        menu.delegate = self
        statusItem.menu = menu
    }

    /// The photo icon fills in while copied images are hung, so it shows at a
    /// glance that the clipboard is being watched. It is dimmed while the
    /// line is empty, so resting in the menu bar and seeing nothing come down
    /// does not look broken.
    private func updateStatusIcon() {
        let on = ClipboardWatcher.isEnabled
        let count = line.liveCount
        let description = on ? L("Clothesline, hanging copied images") : "Clothesline"
        let state = count == 0 ? L("The line is empty") : String(format: L("%d on the line"), count)
        let image = NSImage(systemSymbolName: on ? "photo.fill" : "photo",
                            accessibilityDescription: "\(description), \(state)")
        image?.isTemplate = true
        statusItem.button?.image = image
        statusItem.button?.appearsDisabled = count == 0
        statusItem.button?.toolTip = "\(description)\n\(state)"
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        // Submenus are already populated by the root. Refresh their live controls
        // without replacing the rows the user is interacting with.
        if menu.supermenu != nil {
            StatusMenuItem.refreshItems(in: menu)
            return
        }
        menu.removeAllItems()

        let toggleItem = StatusMenuItem(isRevealed ? L("Hide line") : L("Show line"),
                                        shortcut: Shortcut.current?.display,
                                        update: { [weak self] item in
            let title = self?.isRevealed == true ? L("Hide line") : L("Show line")
            if item.title != title { item.title = title }
        }) { [weak self] _ in self?.toggle() }
        if let shortcut = Shortcut.current, shortcut.key.count == 1 {
            toggleItem.keyEquivalent = shortcut.key
            toggleItem.keyEquivalentModifierMask = shortcut.modifiers
        }
        menu.addItem(toggleItem)

        let searchItem = StatusMenuItem(L("Search screenshots"), staysOpen: false, update: { [weak self] item in
            item.isEnabled = (self?.line.liveCount ?? 0) > 0
        }) { [weak self] _ in self?.startSearch() }
        if let shortcut = Shortcut.search, shortcut.key.count == 1 {
            searchItem.keyEquivalent = shortcut.key
            searchItem.keyEquivalentModifierMask = shortcut.modifiers
        }
        menu.addItem(searchItem)

        let putBackItem = StatusMenuItem(L("Put back"), key: "z", staysOpen: false, update: { [weak self] item in
            item.isEnabled = self?.line.canPutBack == true
        }) { [weak self] _ in self?.putBack() }
        putBackItem.isHidden = true
        putBackItem.allowsKeyEquivalentWhenHidden = true
        menu.addItem(putBackItem)

        let clearItem = StatusMenuItem(L("Take everything down"), update: { [weak self] item in
            item.isEnabled = self?.line.canClear == true
        }) { [weak self] _ in self?.line.clear() }
        clearItem.toolTip = L("Move unpinned Clothesline files to Deleted Screenshots and take other unpinned items off the line.")
        menu.addItem(clearItem)
        if !Held.heldIDs.isEmpty {
            menu.addItem(StatusMenuItem(L("Hang everything back"), update: { item in
                item.isEnabled = !Held.heldIDs.isEmpty
            }) { _ in Held.hangEverythingBack() })
        }

        menu.addItem(.separator())
        addFolderActions(to: menu, openTitle: L("Open screenshots folder"), copyTitle: L("Copy screenshots folder path")) { [weak self] in
            self?.watcher?.folder
        }
        let deletedFolder: () -> URL? = {
            do {
                try DeletedScreenshots.prepare()
                return DeletedScreenshots.folder
            } catch { return nil }
        }
        let deleted = addSubmenu(L("Deleted Screenshots"), to: menu)
        deleted.addItem(.sectionHeader(title: L("Kept for 30 days")))
        deleted.addItem(ClosureMenuItem(L("Open folder")) {
            guard let url = deletedFolder(), NSWorkspace.shared.open(url) else { NSSound.beep(); return }
        })
        deleted.addItem(ClosureMenuItem(L("Restore files…")) { [weak self] in self?.chooseDeletedFiles() })
        addFolderPathAlternate(to: menu, title: L("Copy deleted screenshots folder path"), folder: deletedFolder)
        menu.addItem(.separator())
        addScreenshotItems(to: addSubmenu(L("Screenshots"), to: menu))
        addClipboardItems(to: addSubmenu(L("Clipboard"), to: menu))
        addSettingsItems(to: addSubmenu(L("Settings"), to: menu))

        menu.addItem(.separator())
        let checkForUpdates = NSMenuItem(
            title: L("Check for Updates…"),
            action: #selector(SPUStandardUpdaterController.checkForUpdates(_:)),
            keyEquivalent: ""
        )
        checkForUpdates.target = updater
        checkForUpdates.isEnabled = updater.updater.canCheckForUpdates
        menu.addItem(checkForUpdates)
        menu.addItem(ClosureMenuItem(L("Quit Clothesline"), key: "q") {
            NSApp.terminate(nil)
        })
        StatusMenuItem.refreshItems(in: menu)
    }

    func menuWillOpen(_ menu: NSMenu) {
        guard menu.supermenu == nil else { return }
        statusMenuTracking = true
        holdPutBackKey(true)
    }

    func menuDidClose(_ menu: NSMenu) {
        guard menu.supermenu == nil else { return }
        statusMenuTracking = false
        holdPutBackKey(isAtUndoAnchor(NSEvent.mouseLocation))
    }

    func menu(_ menu: NSMenu, willHighlight item: NSMenuItem?) {
        for row in menu.items { row.view?.needsDisplay = true }
    }

    private func addSubmenu(_ title: String, to menu: NSMenu) -> NSMenu {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let submenu = NSMenu(title: title)
        submenu.autoenablesItems = false
        submenu.delegate = self
        item.submenu = submenu
        menu.addItem(item)
        return submenu
    }

    /// Holding Option reveals the path action in place of opening the folder.
    private func addFolderActions(to menu: NSMenu, openTitle: String, copyTitle: String,
                                  folder: @escaping () -> URL?) {
        menu.addItem(ClosureMenuItem(openTitle) {
            guard let url = folder(), NSWorkspace.shared.open(url) else { NSSound.beep(); return }
        })
        addFolderPathAlternate(to: menu, title: copyTitle, folder: folder)
    }

    private func addFolderPathAlternate(to menu: NSMenu, title: String, folder: @escaping () -> URL?) {
        let copy = StatusMenuItem(title) { _ in
            guard let url = folder() else { NSSound.beep(); return }
            let entry = NSPasteboardItem()
            entry.setString(url.path, forType: .string)
            entry.setData(Data(), forType: selfCopyType)
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.writeObjects([entry])
        }
        copy.isAlternate = true
        copy.keyEquivalentModifierMask = .option
        menu.addItem(copy)
    }

    private func addScreenshotItems(to menu: NSMenu) {
        let inbox = StatusMenuItem(L("Save screenshots to Clothesline"), checked: { Inbox.isEnabled }) { [weak self] _ in
            self?.setInbox(!Inbox.isEnabled)
        }
        inbox.toolTip = L("Screenshots hang instantly and skip the Desktop")
        menu.addItem(inbox)
        let copyItem = StatusMenuItem(L("Copy each screenshot"), checked: { Self.copiesScreenshots }) { _ in
            AppDelegate.copiesScreenshots.toggle()
        }
        copyItem.toolTip = L("Each new screenshot goes to the clipboard as it hangs")
        menu.addItem(copyItem)
    }

    private func addWatchedFolders(to menu: NSMenu) {
        let folders = Self.extraFolders
        let add = ClosureMenuItem(L("Add Folder…")) { [weak self] in self?.chooseExtraFolder() }
        add.isEnabled = folders.count < Self.maxExtraFolders
        menu.addItem(add)
        for folder in folders {
            let separator = NSMenuItem.separator()
            menu.addItem(separator)
            let name = FileManager.default.displayName(atPath: folder.path)
            let reveal = ClosureMenuItem(String(format: L("Show “%@” in Finder"), name)) {
                NSWorkspace.shared.open(folder)
            }
            menu.addItem(reveal)
            menu.addItem(StatusMenuItem(String(format: L("Stop watching “%@”"), name)) { [weak self] item in
                AppDelegate.extraFolders.removeAll { $0.standardizedFileURL == folder.standardizedFileURL }
                self?.startWatcher()
                item.isHidden = true
                reveal.isHidden = true
                separator.isHidden = true
                add.isEnabled = Self.extraFolders.count < Self.maxExtraFolders
            })
        }
    }

    private func addClipboardItems(to menu: NSMenu) {
        let kinds: [(String, String, ReferenceWritableKeyPath<ClipboardWatcher.Type, Bool>)] = [
            (L("Hang copied images"), L("Images you copy hang on the line too"), \.imagesEnabled),
            (L("Hang copied text"), L("Text you copy hangs on the line too"), \.textEnabled),
            (L("Hang copied links"), L("Links you copy hang on the line too"), \.linksEnabled),
        ]
        for (title, tip, key) in kinds {
            let item = StatusMenuItem(title, checked: { ClipboardWatcher.self[keyPath: key] }) { [weak self] _ in
                ClipboardWatcher.self[keyPath: key].toggle()
                self?.refreshClipboardWatcher()
            }
            item.toolTip = tip
            menu.addItem(item)
        }
    }

    private func addImageSourceItems(to menu: NSMenu) {
        let airDrop = StatusMenuItem(L("Hang AirDropped Images"), checked: { Self.hangsAirDroppedImages }) { [weak self] _ in
            AppDelegate.hangsAirDroppedImages.toggle()
            self?.refreshAirDropWatcher()
        }
        airDrop.toolTip = L("Hang images that AirDrop saves to Downloads")
        menu.addItem(airDrop)
        addWatchedFolders(to: addSubmenu(L("Watch folders"), to: menu))
    }

    private func addRevealItems(to menu: NSMenu) {
        let screenshots = StatusMenuItem(L("After new captures or imports"), checked: { Self.peeksAtScreenshots }) { _ in
            AppDelegate.peeksAtScreenshots.toggle()
        }
        menu.addItem(screenshots)
        let clipboard = StatusMenuItem(L("After hanging copied items"), checked: { Self.peeksAtClipboard }) { _ in
            AppDelegate.peeksAtClipboard.toggle()
        }
        menu.addItem(clipboard)
        let hover = StatusMenuItem(L("On hover at the top center"), checked: { Self.opensFromMenuBar }) { _ in
            AppDelegate.opensFromMenuBar.toggle()
        }
        menu.addItem(hover)
        let fullScreen = StatusMenuItem(L("Over full screen apps"), checked: { FullScreen.showLineOver }) { [weak self] _ in
            FullScreen.showLineOver.toggle()
            self?.refresh()
        }
        menu.addItem(fullScreen)
    }

    private func addSettingsItems(to menu: NSMenu) {
        menu.addItem(.sectionHeader(title: L("Show line")))
        addRevealItems(to: menu)
        menu.addItem(.separator())
        menu.addItem(.sectionHeader(title: L("Appearance and sound")))
        addAppearanceItems(to: menu)
        menu.addItem(.separator())
        menu.addItem(.sectionHeader(title: L("Other image sources")))
        addImageSourceItems(to: menu)
        menu.addItem(.separator())
        menu.addItem(.sectionHeader(title: L("App")))
        addAppSettings(to: menu)
    }

    private func addAppearanceItems(to menu: NSMenu) {
        let sizes = addSubmenu(L("Size"), to: menu)
        for (size, title) in [(Layout.Size.small, L("Small")), (.medium, L("Medium")), (.large, L("Large"))] {
            sizes.addItem(StatusMenuItem(title, checked: { Layout.size == size }) { [weak self] _ in
                self?.setSize(size)
            })
        }

        let keeps = addSubmenu(L("Keep on line"), to: menu)
        keeps.addItem(StatusMenuItem(L("As many as fit"), checked: { Line.keepOnLine == nil }) { [weak self] _ in
            self?.setKeep(nil)
        })
        for n in Line.keepChoices {
            keeps.addItem(StatusMenuItem(String(format: L("%d photos"), n), checked: { Line.keepOnLine == n }) { [weak self] _ in
                self?.setKeep(n)
            })
        }

        let zoomItem = StatusMenuItem(L("Zoom on hover"), checked: { Zoom.isEnabled }) { [weak self] _ in
            Zoom.isEnabled.toggle()
            if !Zoom.isEnabled { self?.zoom.hide() }
        }
        menu.addItem(zoomItem)

        let sound = StatusMenuItem(L("Sounds"), checked: { [weak self] in self?.line.soundOn == true }) { [weak self] _ in
            self?.line.soundOn.toggle()
        }
        menu.addItem(sound)
    }

    private func addAppSettings(to menu: NSMenu) {
        let shortcuts = addSubmenu(L("Keyboard shortcuts"), to: menu)
        let shortcutKinds: [(String, Shortcut?, () -> Void)] = [
            (L("Show line"), Shortcut.current, { [weak self] in self?.changeShortcut() }),
            (L("Search screenshots"), Shortcut.search, { [weak self] in self?.changeSearchShortcut() }),
        ]
        for kind in shortcutKinds {
            let title = String(format: L("%@ (%@)…"), kind.0, kind.1?.display ?? L("None"))
            shortcuts.addItem(ClosureMenuItem(title, handler: kind.2))
        }

        let login = StatusMenuItem(L("Open at login"), checked: { SMAppService.mainApp.status == .enabled }) { _ in
            AppDelegate.toggleLaunchAtLogin()
        }
        menu.addItem(login)

        let automaticUpdates = StatusMenuItem(L("Automatically check for updates"), checked: { [weak self] in
            self?.updater.updater.automaticallyChecksForUpdates == true
        }) { [weak self] _ in self?.updater.updater.automaticallyChecksForUpdates.toggle() }
        menu.addItem(automaticUpdates)
    }

    private static func toggleLaunchAtLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            let alert = NSAlert()
            alert.messageText = L("Could not change the login setting")
            alert.informativeText = L("Move Clothesline to the Applications folder and try again.")
            NSApp.activate(ignoringOtherApps: true)
            alert.runModal()
        }
    }

    // MARK: Quick Look

    /// With no window of ours in front, Quick Look finds its controller here.
    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { true }

    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        QuickLook.shared.take(panel)
    }

    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        QuickLook.shared.release(panel)
    }

}
