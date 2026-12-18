import Foundation
import CryptoKit

/// The identity survives a rename on the same volume. Check it before
/// removing or restoring a path that may have been reused by another file.
struct FileIdentity: Codable, Equatable {
    let volume: UInt64
    let file: UInt64
    let created: Date?

    init?(_ url: URL) {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let volume = attributes[.systemNumber] as? NSNumber,
              let file = attributes[.systemFileNumber] as? NSNumber else { return nil }
        self.volume = volume.uint64Value
        self.file = file.uint64Value
        created = attributes[.creationDate] as? Date
    }
}

/// A free name without overwriting an existing file.
func availableFileURL(in folder: URL, for name: String) -> URL {
    let base = (name as NSString).deletingPathExtension
    let ext = (name as NSString).pathExtension
    var candidate = folder.appendingPathComponent(name)
    var n = 2
    while FileManager.default.fileExists(atPath: candidate.path) {
        candidate = folder.appendingPathComponent("\(base) \(n)")
        if !ext.isEmpty { candidate.appendPathExtension(ext) }
        n += 1
    }
    return candidate
}

/// Clothesline's own recoverable deletions. A hidden record beside each file
/// keeps its original path and the date it was deleted, independent of its
/// original creation or modification date. Files stay in their original format.
enum DeletedScreenshots {
    static var folder: URL {
        Inbox.folder.deletingLastPathComponent().appendingPathComponent("Deleted Screenshots", isDirectory: true)
    }
    private static var recordsFolder: URL { folder.appendingPathComponent(".records", isDirectory: true) }
    static let retention: TimeInterval = 30 * 24 * 60 * 60

    struct Deletion {
        let url: URL
        let id: UUID
    }

    private struct Entry: Codable {
        let id: UUID
        let name: String
        let originalPath: String
        let deletedAt: Date
        let identity: FileIdentity
    }

    static func prepare() throws {
        let fm = FileManager.default
        for directory in [folder, recordsFolder] {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let values = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values.isDirectory == true, values.isSymbolicLink != true else {
                throw CocoaError(.fileWriteUnknown)
            }
        }
    }

    private static func recordURL(for name: String) -> URL {
        let key = SHA256.hash(data: Data(name.precomposedStringWithCanonicalMapping.utf8)).map { String(format: "%02x", $0) }.joined()
        return recordsFolder.appendingPathComponent(key).appendingPathExtension("plist")
    }

    private static func read(_ url: URL) -> Entry? {
        guard let data = try? Data(contentsOf: url),
              let entry = try? PropertyListDecoder().decode(Entry.self, from: data),
              entry.name == (entry.name as NSString).lastPathComponent,
              !entry.name.isEmpty, entry.name != ".", entry.name != "..",
              entry.originalPath.hasPrefix("/") else { return nil }
        return entry
    }

    private static func contains(_ url: URL) -> Bool {
        url.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL == folder.resolvingSymlinksInPath().standardizedFileURL
    }

    /// Move first, then write the record. If writing it fails, try to return
    /// the file to its original path. An interrupted move leaves a recoverable
    /// file without a record, which expiry will never remove.
    static func move(_ source: URL, at date: Date = Date()) throws -> Deletion {
        try prepare()
        guard !contains(source), FileIdentity(source) != nil else { throw CocoaError(.fileWriteUnknown) }
        let fm = FileManager.default
        let target = availableFileURL(in: folder, for: source.lastPathComponent)
        let deletion = Deletion(url: target, id: UUID())
        try fm.moveItem(at: source, to: target)
        do {
            guard let identity = FileIdentity(target) else { throw CocoaError(.fileWriteUnknown) }
            let entry = Entry(id: deletion.id, name: target.lastPathComponent, originalPath: source.path, deletedAt: date, identity: identity)
            try PropertyListEncoder().encode(entry).write(to: recordURL(for: entry.name), options: .atomic)
            return deletion
        } catch {
            do { try fm.moveItem(at: target, to: source) }
            catch {
                // Never lose the only copy if the original path is no longer free.
                log.error("Could not record or roll back a Clothesline deletion: \(error.localizedDescription, privacy: .public)")
                return deletion
            }
            throw error
        }
    }

    /// Undo and manual recovery use the recorded original folder. A conflicting
    /// filename gets a numbered name. A file changed or replaced in the deleted
    /// folder must never be restored as if it were the old one.
    static func restore(_ source: URL, expectedID: UUID? = nil, allowUnrecorded: Bool = false) throws -> URL {
        try prepare()
        guard contains(source), let identity = FileIdentity(source) else { throw CocoaError(.fileNoSuchFile) }
        let record = recordURL(for: source.lastPathComponent)
        let entry = read(record)
        var original: URL
        if let entry, entry.identity == identity, entry.name == source.lastPathComponent,
           expectedID == nil || entry.id == expectedID {
            original = URL(fileURLWithPath: entry.originalPath)
        } else if allowUnrecorded {
            original = Inbox.folder.appendingPathComponent(source.lastPathComponent)
        } else {
            throw CocoaError(.fileNoSuchFile)
        }
        guard !contains(original) else { throw CocoaError(.fileWriteUnknown) }
        var parent = original.deletingLastPathComponent()
        let base = Inbox.folder.deletingLastPathComponent().standardizedFileURL.path
        let fm = FileManager.default
        if parent.standardizedFileURL.path == base || parent.standardizedFileURL.path.hasPrefix(base + "/") {
            try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        } else if allowUnrecorded {
            var isDirectory: ObjCBool = false
            if !fm.fileExists(atPath: parent.path, isDirectory: &isDirectory) || !isDirectory.boolValue {
                parent = Inbox.folder
                original = parent.appendingPathComponent(original.lastPathComponent)
                try fm.createDirectory(at: parent, withIntermediateDirectories: true)
            }
        }
        let destination = availableFileURL(in: parent, for: original.lastPathComponent)
        try FileManager.default.moveItem(at: source, to: destination)
        try? FileManager.default.removeItem(at: record)
        return destination
    }

    /// Remove only items we previously moved here, at least 30 days ago.
    /// A file dragged in manually, or a replacement using an old name, is
    /// never expired by an old record. Also forget files moved out in Finder.
    static func purgeExpired(at date: Date = Date()) {
        let fm = FileManager.default
        do {
            try prepare()
            let records = try fm.contentsOfDirectory(at: recordsFolder, includingPropertiesForKeys: [.isRegularFileKey])
            let files = try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            let byName = Dictionary(uniqueKeysWithValues: files.map { ($0.lastPathComponent, $0) })
            for record in records where record.pathExtension == "plist" {
                guard let entry = read(record), record.lastPathComponent == recordURL(for: entry.name).lastPathComponent else { continue }
                guard let file = byName[entry.name], FileIdentity(file) == entry.identity else {
                    try? fm.removeItem(at: record)
                    continue
                }
                guard date.timeIntervalSince(entry.deletedAt) >= retention else { continue }
                do {
                    try fm.removeItem(at: file)
                    try fm.removeItem(at: record)
                } catch {
                    log.error("Could not expire a deleted Clothesline file: \(error.localizedDescription, privacy: .public)")
                }
            }
        } catch {
            log.error("Could not check deleted Clothesline files: \(error.localizedDescription, privacy: .public)")
        }
    }
}
