import CoreServices
import Foundation

/// Watches the folder macOS saves screenshots to and reports new ones.
/// Clothesline never takes screenshots itself: you keep your usual shortcut
/// (or CleanShot, or anything else) and the line just picks them up.
final class ScreenshotWatcher {
    enum Mode {
        case screenshots, images, airDrop
    }

    let folder: URL
    private let mode: Mode
    /// On the Desktop we only accept real screenshots, tagged by macOS with an
    /// extended attribute. In a dedicated folder, any image counts.
    private let onlyTaggedScreenshots: Bool
    /// Screen recordings carry no tag, so they are only picked up in
    /// Clothesline's own folder, where nothing else is saved.
    private let acceptsRecordings: Bool
    private var known: Set<String>?
    private var source: DispatchSourceFileSystemObject?
    private var airDropEvents: FSEventStreamRef?
    private var pending: DispatchWorkItem?
    /// A `start()` that is still waiting on the folder, off the main thread.
    private var starting = false
    /// A folder listing that is still on its way, off the main thread.
    private var listing = false
    /// A capture landed while that listing was in flight.
    private var missed = false
    /// `stop()` arrived while one of the two was still pending.
    private var stopped = false
    private let onNew: (URL) -> Void
    private let onChange: () -> Void
    /// New images still being written, with their size when last checked.
    /// A watched folder like Downloads gets files that appear under their
    /// final name and fill in over seconds; hung at once, they stayed cut off.
    private var unfinished: [URL: Int] = [:]
    private var checkingUnfinished = false
    /// When each of those was first seen. One that is still not whole after
    /// ten minutes, a stalled download or a broken file, is let go.
    private var firstSeen: [URL: Date] = [:]

    private static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "heic", "heif", "tif", "tiff", "gif", "webp"]

    static let desktop = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Desktop")

    /// Watches the folder macOS saves screenshots to, or a given folder.
    init(folder: URL? = nil, mode: Mode = .screenshots, onNew: @escaping (URL) -> Void, onChange: @escaping () -> Void) {
        self.onNew = onNew
        self.onChange = onChange
        self.mode = mode
        self.folder = folder ?? Self.screenshotFolder()
        onlyTaggedScreenshots = mode == .screenshots
            && self.folder.standardizedFileURL.path == Self.desktop.standardizedFileURL.path
        acceptsRecordings = mode != .airDrop
            && self.folder.standardizedFileURL.path == Inbox.folder.standardizedFileURL.path
    }

    static func screenshotFolder() -> URL {
        let fm = FileManager.default
        // Read fresh through cfprefsd: inbox mode changes this value at runtime.
        CFPreferencesAppSynchronize("com.apple.screencapture" as CFString)
        // macOS 27 keeps it in "location-screenshot"; earlier versions in "location".
        let domain = "com.apple.screencapture" as CFString
        let raw = (CFPreferencesCopyAppValue("location-screenshot" as CFString, domain) as? String)
            ?? (CFPreferencesCopyAppValue("location" as CFString, domain) as? String)
        if let raw, !raw.isEmpty {
            let url = URL(fileURLWithPath: (raw as NSString).expandingTildeInPath, isDirectory: true)
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue { return url }
        }
        return fm.homeDirectoryForCurrentUser.appendingPathComponent("Desktop", isDirectory: true)
    }

    /// Anything created after the app launched counts as new, even if it
    /// landed before the watcher was ready (macOS may be asking for Desktop
    /// access at that moment).
    private let launchDate = Date()

    /// The folder is opened off the main thread, because `open()` blocks while
    /// macOS asks whether Clothesline may look inside it. On the Desktop that is
    /// the consent prompt, and it waits for an answer. Asking from
    /// `applicationDidFinishLaunching` meant the app had not finished launching
    /// while that was pending: no status item appeared, and the signal sources
    /// that put the screenshot settings back never ran.
    func start() {
        stopped = false
        guard source == nil, !starting else { return }
        starting = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let fd = open(self.folder.path, O_EVTONLY)
            DispatchQueue.main.async { self.watch(fd) }
        }
    }

    /// Starts watching, then reads the folder. The watcher is live before the
    /// listing begins, so a capture that lands in between is not lost.
    private func watch(_ fd: Int32) {
        starting = false
        guard !stopped else {
            if fd >= 0 { close(fd) }
            return
        }
        guard fd >= 0 else {
            NSLog("Clothesline: cannot watch \(folder.path)")
            return
        }
        let src = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd, eventMask: [.write, .rename, .delete], queue: .main)
        src.setEventHandler { [weak self] in self?.scheduleScan() }
        src.setCancelHandler { close(fd) }
        src.resume()
        source = src
        if mode == .airDrop { watchAirDropMetadata() }
        refresh()
    }

    /// Downloads can contain the finished image before sharingd sets its
    /// quarantine attribute. A directory dispatch source misses that change.
    private func watchAirDropMetadata() {
        var context = FSEventStreamContext()
        context.info = Unmanaged.passUnretained(self).toOpaque()
        let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer)
        guard let stream = FSEventStreamCreate(
            nil, { _, info, _, _, _, _ in
                guard let info else { return }
                Unmanaged<ScreenshotWatcher>.fromOpaque(info).takeUnretainedValue().scheduleScan()
            }, &context, [folder.path] as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.01, flags)
        else { return }
        FSEventStreamSetDispatchQueue(stream, .main)
        if FSEventStreamStart(stream) {
            airDropEvents = stream
        } else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
    }

    /// Safe to call while `start()` or a listing is still pending: the file
    /// descriptor is closed as soon as it arrives, and a listing that lands
    /// afterwards is dropped.
    func stop() {
        stopped = true
        missed = false
        unfinished = [:]
        firstSeen = [:]
        pending?.cancel()
        pending = nil
        source?.cancel()
        source = nil
        if let stream = airDropEvents {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            airDropEvents = nil
        }
    }

    private func scheduleScan() {
        guard !stopped, pending == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pending = nil
            self.refresh()
        }
        pending = work
        // Batch the temporary-file and rename events without letting other
        // activity in Downloads keep postponing the scan.
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(mode == .airDrop ? 10 : 40), execute: work)
    }

    /// Reads the folder off the main thread. Sorting by creation date and
    /// reading it back costs one filesystem call per file, and this folder can
    /// be the Desktop, so none of it belongs on the main thread.
    private func refresh() {
        guard !listing else {
            missed = true
            return
        }
        listing = true
        let previouslySeen = known
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let files = self.listFolder()
            // A file that has yet to be marked by AirDrop stays eligible
            // when its quarantine attribute changes after this scan.
            let tracked = self.mode == .airDrop ? files.filter(self.isCandidate) : files
            // At startup, ignore existing files but allow captures that arrive
            // while the folder opens. Later, compare against the last scan.
            let fresh = tracked.filter { url in
                let new = previouslySeen.map { !$0.contains(url.path) }
                    ?? (self.creationDate(url) >= self.launchDate)
                return new && (self.mode == .airDrop || self.isCandidate(url))
            }
            DispatchQueue.main.async { self.adopt(tracked, fresh) }
        }
    }

    /// Takes a finished listing, reports what is new, then runs the listing
    /// that was asked for while this one was in flight.
    private func adopt(_ files: [URL], _ fresh: [URL]) {
        listing = false
        guard !stopped else { return }
        let first = known == nil
        if !fresh.isEmpty { report(fresh) }
        known = Set(files.map(\.path))
        if !first { onChange() }
        if missed {
            missed = false
            refresh()
        }
    }

    /// Hangs what is complete and waits for the rest. Screenshots macOS takes
    /// arrive whole, so they hang with no delay; an image still being written
    /// is looked at again every half second until it is whole.
    private func report(_ urls: [URL], sizes: [URL: Int] = [:]) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let checked = urls.map { url -> (URL, Int?, Bool) in
                let size = Self.fileSize(url)
                return (url, size, size.map { Self.isWhole(url, size: $0, before: sizes[url]) } ?? false)
            }
            DispatchQueue.main.async {
                guard !self.stopped else { return }
                for (url, size, whole) in checked {
                    let since = self.firstSeen[url] ?? Date()
                    if whole {
                        self.unfinished[url] = nil
                        self.firstSeen[url] = nil
                        self.onNew(url)
                    } else if let size, Date().timeIntervalSince(since) < 600 {
                        self.unfinished[url] = size
                        self.firstSeen[url] = since
                    } else {
                        // Gone before it was finished, a download that was
                        // cancelled, or never finished at all.
                        self.unfinished[url] = nil
                        self.firstSeen[url] = nil
                    }
                }
                self.checkUnfinishedLater()
            }
        }
    }

    private func checkUnfinishedLater() {
        guard !unfinished.isEmpty, !checkingUnfinished else { return }
        checkingUnfinished = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self else { return }
            self.checkingUnfinished = false
            guard !self.stopped, !self.unfinished.isEmpty else { return }
            let waiting = self.unfinished
            self.report(Array(waiting.keys), sizes: waiting)
        }
    }

    /// Asked of the file system each time: a URL keeps the resource values it
    /// read once, and a file still being written would seem to stop growing.
    private static func fileSize(_ url: URL) -> Int? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int
    }

    /// Whether an image has been written to the end. Most formats say where
    /// they end, so a cut-off file is told apart at once; ImageIO alone does
    /// not, and draws the missing part as empty. For the rest, a size that
    /// held still for half a second has to do. Recordings arrive whole: macOS
    /// moves them into the folder once they are saved.
    static func isWhole(_ url: URL, size: Int, before: Int?) -> Bool {
        if isRecording(url) { return true }
        guard size > 0, let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        let head = (try? handle.read(upToCount: 16)) ?? Data()
        let tailLength = min(size, 32)
        try? handle.seek(toOffset: UInt64(size - tailLength))
        let tail = [UInt8]((try? handle.read(upToCount: tailLength)) ?? Data())
        switch url.pathExtension.lowercased() {
        case "png":
            // The IEND chunk and its checksum close every PNG.
            return tail.count >= 12 && Array(tail.suffix(12)) == [0, 0, 0, 0, 0x49, 0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82]
        case "jpg", "jpeg":
            // The end of image marker, allowing a few bytes of padding after it.
            return zip(tail, tail.dropFirst()).contains { $0 == 0xFF && $1 == 0xD9 }
        case "gif":
            return tail.last == 0x3B
        case "webp":
            // RIFF says how long the file is.
            let h = [UInt8](head)
            guard h.count >= 8, h[0..<4] == [0x52, 0x49, 0x46, 0x46] else { return false }
            let declared = Int(h[4]) | Int(h[5]) << 8 | Int(h[6]) << 16 | Int(h[7]) << 24
            return size >= declared + 8
        case "heic", "heif":
            return isoBoxesEnd(handle, size: size)
        default:
            return before == size
        }
    }

    /// HEIC is a chain of boxes, each starting with its length: whole when the
    /// last one ends where the file does.
    private static func isoBoxesEnd(_ handle: FileHandle, size: Int) -> Bool {
        var offset = 0
        while offset < size {
            try? handle.seek(toOffset: UInt64(offset))
            let header = [UInt8]((try? handle.read(upToCount: 16)) ?? Data())
            guard header.count >= 8 else { return false }
            var length = header[0..<4].reduce(0) { $0 << 8 | Int($1) }
            if length == 1 {
                guard header.count >= 16 else { return false }
                length = header[8..<16].reduce(0) { $0 << 8 | Int($1) }
            } else if length == 0 {
                return true
            }
            guard length >= 8, length <= size - offset else { return false }
            offset += length
        }
        return offset == size
    }

    private func listFolder() -> [URL] {
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.creationDateKey], options: [.skipsHiddenFiles])) ?? []
        return urls.map { ($0, creationDate($0)) }.sorted { $0.1 < $1.1 }.map(\.0)
    }

    private func creationDate(_ url: URL) -> Date {
        (try? url.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
    }

    private func isCandidate(_ url: URL) -> Bool {
        if isRecording(url) { return acceptsRecordings }
        guard Self.imageExtensions.contains(url.pathExtension.lowercased()) else { return false }
        if mode == .airDrop {
            return (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
                && isAirDropped(url)
        }
        return onlyTaggedScreenshots ? isScreenCapture(url) : true
    }

    /// macOS records the receiving agent in the third quarantine field.
    private func isAirDropped(_ url: URL) -> Bool {
        url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return false }
            var bytes = [UInt8](repeating: 0, count: 512)
            let count = bytes.withUnsafeMutableBytes {
                getxattr(path, "com.apple.quarantine", $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW)
            }
            guard count > 0 else { return false }
            let fields = String(decoding: bytes.prefix(count), as: UTF8.self)
                .split(separator: ";", maxSplits: 3, omittingEmptySubsequences: false)
            return fields.count >= 3 && fields[2] == "sharingd"
        }
    }

    /// Transfer ownership to Clothesline before Finder reveals the download.
    /// A second drop with the same name must keep both files.
    static func importAirDrop(_ url: URL, into folder: URL) throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let name = url.deletingPathExtension().lastPathComponent
        var target = folder.appendingPathComponent(url.lastPathComponent)
        var suffix = 2
        while true {
            do {
                try fm.moveItem(at: url, to: target)
                return target
            } catch let error as CocoaError where error.code == .fileWriteFileExists {
                target = folder.appendingPathComponent("\(name) \(suffix)").appendingPathExtension(url.pathExtension)
                suffix += 1
            }
        }
    }

    private func isScreenCapture(_ url: URL) -> Bool {
        url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return false }
            return getxattr(path, "com.apple.metadata:kMDItemIsScreenCapture", nil, 0, 0, 0) >= 0
        }
    }
}
