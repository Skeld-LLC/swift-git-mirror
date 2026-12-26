// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import CryptoKit
import Foundation

// Git's on-disk format: reading the last commit back, and writing loose objects, trees, commits, the ref and the layout files.
extension GitMirror {
    // MARK: Reading

    /// The commit `refs/heads/main` names, or nil if the mirror has none yet. A missing file is the only thing that means "none yet": one that is there and
    /// cannot be read, or is not a commit id, is `damaged`; a ref that git moved into `packed-refs` is `packed`; and if another branch is there instead, someone
    /// renamed it. Taking any of those for "none yet" would start a second history and orphan the first.
    func headCommit() throws -> String? {
        let path = root.path + "/refs/heads/main"
        let fd = open(path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else {
            guard errno == ENOENT else { throw MirrorError.damaged(object: "refs/heads/main") }
            if fm.fileExists(atPath: root.path + "/packed-refs") { throw MirrorError.packed }
            let branches = ((try? fm.contentsOfDirectory(atPath: root.path + "/refs/heads")) ?? []).filter { !Self.isTempFileName($0) && !$0.hasPrefix(".") }
            if let other = branches.min() { throw MirrorError.noMainBranch(found: other) }
            return nil
        }
        close(fd)
        let id = String(decoding: fm.contents(atPath: path) ?? Data(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isObjectID(id) else { throw MirrorError.damaged(object: "refs/heads/main") }
        return id
    }

    /// This package reads and writes loose objects and a loose ref only. After `git gc` or `git repack` the history is in a pack file and the ref may be in
    /// `packed-refs`; writing on top of that would either fail halfway or start a new history. So it refuses, and the README says how to unpack.
    func checkNotPacked() throws {
        if fm.fileExists(atPath: root.path + "/packed-refs") { throw MirrorError.packed }
        let packs = (try? fm.contentsOfDirectory(atPath: root.path + "/objects/pack")) ?? []
        if packs.contains(where: { $0.hasSuffix(".pack") }) { throw MirrorError.packed }
    }

    func treeOf(commit: String) throws -> String {
        let raw = try readObject(commit)
        let first = raw.content.prefix { $0 != 0x0A }
        let line = String(decoding: first, as: UTF8.self)
        guard raw.type == "commit", line.hasPrefix("tree "), Self.isObjectID(String(line.dropFirst(5))) else { throw MirrorError.damaged(object: commit) }
        return String(line.dropFirst(5))
    }

    /// Reads one object and checks it. A missing one is `packed` if git has put the objects in a pack file, and `damaged` if not.
    func readObject(_ id: String) throws -> (type: String, content: Data) {
        guard let deflated = fm.contents(atPath: objectPath(id)) else { try checkNotPacked(); throw MirrorError.damaged(object: id) }
        guard let object = Self.decodeObject(deflated, id: id) else { throw MirrorError.damaged(object: id) }
        checked.insert(id)
        return object
    }

    /// Nil unless `deflated` is a whole, undamaged object with this id.
    static func decodeObject(_ deflated: Data, id: String) -> (type: String, content: Data)? {
        // A zlib stream: a two-byte header (deflate, header checksum divisible by 31), the deflate data, then the Adler-32 of the inflated bytes.
        guard deflated.count > 6, deflated[deflated.startIndex] & 0x0F == 8, (UInt16(deflated[deflated.startIndex]) << 8 | UInt16(deflated[deflated.startIndex + 1])) % 31 == 0,
              let inflated = inflate(Data(deflated.dropFirst(2).dropLast(4))) else { return nil }
        let trailer = deflated.suffix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        guard adler32(inflated) == trailer else { return nil }
        // The file must hold the object its name says: the SHA-1 of the inflated bytes is the id.
        guard Insecure.SHA1.hash(data: inflated).map({ String(format: "%02x", $0) }).joined() == id else { return nil }
        guard let nul = inflated.firstIndex(of: 0), let header = String(data: inflated[..<nul], encoding: .utf8), let space = header.firstIndex(of: " "),
              Int(header[header.index(after: space)...]) == inflated.count - nul - 1 else { return nil }
        return (String(header[..<space]), Data(inflated[(nul + 1)...]))
    }

    /// Path to blob id for every file in the last commit, read from the repository itself (never from a side file that a crash could leave stale).
    func blobsInHead() throws -> [String: String] {
        guard let commit = try headCommit() else { return [:] }
        return try blobs(atCommit: commit)
    }

    /// Path to blob id for every file in one commit.
    func blobs(atCommit commit: String) throws -> [String: String] {
        var out: [String: String] = [:]
        func walk(_ tree: String, _ prefix: String) throws {
            for entry in try entries(ofTree: tree) {
                if entry.isTree { try walk(entry.id, prefix + entry.name + "/") } else { out[prefix + entry.name] = entry.id }
            }
        }
        try walk(try treeOf(commit: commit), "")
        return out
    }

    func entries(ofTree tree: String) throws -> [(name: String, id: String, isTree: Bool)] {
        let object = try readObject(tree)
        guard object.type == "tree" else { throw MirrorError.damaged(object: tree) }
        let data = Array(object.content)
        var out: [(name: String, id: String, isTree: Bool)] = []
        var i = 0
        while i < data.count {
            guard let space = data[i...].firstIndex(of: 0x20), let nul = data[space...].firstIndex(of: 0), nul + 20 < data.count else { throw MirrorError.damaged(object: tree) }
            let isTree = data[i..<space].elementsEqual("40000".utf8)
            out.append((String(decoding: data[(space + 1)..<nul], as: UTF8.self), Self.hex(data[(nul + 1)..<(nul + 21)]), isTree))
            i = nul + 21
        }
        return out
    }

    // MARK: Objects

    func objectPath(_ id: String) -> String { "\(root.path)/objects/\(id.prefix(2))/\(id.dropFirst(2))" }
    func objectURL(_ id: String) -> URL { URL(fileURLWithPath: objectPath(id)) }

    /// One system call on a plain string path. (Building the path with `URL.appendingPathComponent` costs a file-system query of its own; with 1,500 files that
    /// was a third of an unchanged commit.) `access` and not `lstat`, which Apple wants a written reason for in every app that calls it.
    func objectExists(_ id: String) -> Bool { access(objectPath(id), F_OK) == 0 }

    /// Whether the object is there and undamaged. Each object is read and checked once per `GitMirror`; after that its file being there is enough.
    func objectIsSound(_ id: String) -> Bool {
        guard objectExists(id) else { return false }
        return checked.contains(id) || (try? readObject(id)) != nil
    }

    /// An object on disk under a temporary name, waiting for `publish`.
    struct PendingObject {
        var id: String
        var type: String
        var temp: URL
        /// It replaces a damaged file of the same name, which some commit needs.
        var repairs: Bool
    }

    /// Writes one loose object under a temporary name, unless it is already there and undamaged. It gets its real name in `publish`. Returns its id.
    @discardableResult
    func writeObject(type: String, content: Data) throws -> String {
        var framed = Data("\(type) \(content.count)\0".utf8)
        framed.append(content)
        let id = Insecure.SHA1.hash(data: framed).map { String(format: "%02x", $0) }.joined()
        if pendingIDs.contains(id) || objectIsSound(id) { return id }
        let folder = objectURL(id).deletingLastPathComponent()
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        var out = Data([0x78, 0x01])
        out.append(try Self.deflate(framed))
        var adler = Self.adler32(framed).bigEndian
        out.append(Data(bytes: &adler, count: 4))
        let temp = folder.appendingPathComponent("tmp_\(UUID().uuidString)")
        pending.append(PendingObject(id: id, type: type, temp: temp, repairs: objectExists(id)))
        pendingIDs.insert(id)
        try Self.writeFlushed(out, to: temp, why: "object")        // on its way to the drive before it has its final name (see docs/CRASH_SAFETY.md)
        Self.point("object.\(type).tempWritten")
        return id
    }

    /// Gives every object of this save its name. First a list of the new ones goes into the journal, so that if the save is cut off before the ref moves, the next
    /// one can find them: they may hold text the person has deleted since, and no commit names them. `journal` is nil when there is nothing to undo.
    func publish(journal: (parent: String?, commit: String)?) throws {
        if let journal {
            let lines = ["parent \(journal.parent ?? "none")", "commit \(journal.commit)"] + pending.filter { !$0.repairs }.map(\.id)
            try Self.writeFlushed(Data((lines.joined(separator: "\n") + "\n").utf8), to: journalURL, why: "journal")
            Self.point("journal.written")
        }
        for object in pending {
            try Self.replace(object.temp, with: objectURL(object.id), why: "object")           // a complete file appears under its final name, or nothing does
            checked.insert(object.id)
            Self.point("object.\(object.type).renamed")
        }
        pending = []; pendingIDs = []
    }

    /// Removes the objects of a save that failed before `publish` was done with them.
    func discardPending() {
        if !Self.overwriteAndRemove(files: pending.map(\.temp)) { objectTempsSwept = false }          // the next commit looks for them again
        pending = []; pendingIDs = []
    }

    // MARK: The journal

    /// There only while a save is giving its objects their names and moving the ref: the commit it started from, the commit it is making, and the new objects.
    static let journalName = "gitmirror.saving"
    var journalURL: URL { root.appendingPathComponent(Self.journalName) }

    /// If the last save was cut off between its first renamed object and the ref, overwrites and removes the objects it wrote. Returns false if any may be left.
    @discardableResult
    func undoInterruptedSave() -> Bool {
        guard fm.fileExists(atPath: journalURL.path) else { return true }
        guard let text = fm.contents(atPath: journalURL.path), let head = try? headCommit() ?? "none" else { return false }
        let lines = String(decoding: text, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var clean = true
        if lines.count >= 3, lines.last == "" {                                                          // no last line break: the journal itself was cut off, so nothing had been renamed yet
            let parent = String(lines[0].dropFirst(7)), commit = String(lines[1].dropFirst(7))
            if head == parent {                                                                          // the ref never moved, so the new objects belong to nothing
                let ids = lines[2...].filter(Self.isObjectID)
                checked.subtract(ids)
                clean = Self.overwriteAndRemove(files: ids.map(objectURL))
            } else if head != commit {                                                                   // something else has written here since and may use them: they stay
                clean = false
            }                                                                                            // else the ref moved: the save was complete, and only the journal is left
        }
        try? fm.removeItem(at: journalURL)
        return clean && !fm.fileExists(atPath: journalURL.path)
    }

    // MARK: Layout, trees, commits, the ref

    func ensureLayout() throws {
        for sub in ["objects", "objects/info", "objects/pack", "refs/heads", "refs/tags"] { try fm.createDirectory(at: root.appendingPathComponent(sub), withIntermediateDirectories: true) }
        let head = root.appendingPathComponent("HEAD")
        if !fm.fileExists(atPath: head.path) { try Self.writeFileAtomically(Data("ref: refs/heads/main\n".utf8), to: head) }
        let config = root.appendingPathComponent("config")
        if !fm.fileExists(atPath: config.path) || fm.contents(atPath: config.path) == Self.configBefore030 { try Self.writeFileAtomically(Self.config, to: config) }
    }

    /// `gc.auto = 0` stops git from packing the mirror on its own (see `MirrorError.packed`). A `git gc` someone runs by hand still packs it.
    static let config = Data("[core]\n\trepositoryformatversion = 0\n\tfilemode = false\n\tbare = true\n[gc]\n\tauto = 0\n[maintenance]\n\tauto = false\n".utf8)
    /// The config 0.1.0 and 0.2.0 wrote. Exactly this file is brought up to date; a config anyone has edited is left alone.
    static let configBefore030 = Data("[core]\n\trepositoryformatversion = 0\n\tfilemode = false\n\tbare = true\n".utf8)

    /// Builds trees from `blobIDs` (paths with slashes) and returns the root tree id.
    func writeTrees(_ blobIDs: [String: String]) throws -> String {
        final class Node { var blobs: [String: String] = [:]; var dirs: [String: Node] = [:] }
        let top = Node()
        for (path, id) in blobIDs {
            let parts = Self.components(path)
            var node = top
            for dir in parts.dropLast() { if let n = node.dirs[dir] { node = n } else { let n = Node(); node.dirs[dir] = n; node = n } }
            node.blobs[parts.last!] = id
        }
        func write(_ node: Node) throws -> String {
            var entries: [(sortKey: [UInt8], mode: String, name: String, id: String)] = []
            for (name, id) in node.blobs { entries.append((Array(name.utf8), "100644", name, id)) }
            for (name, child) in node.dirs { entries.append((Array(name.utf8) + [0x2F], "40000", name, try write(child))) }   // Git sorts a directory as if its name ended in "/"
            entries.sort { $0.sortKey.lexicographicallyPrecedes($1.sortKey) }
            var body = Data()
            for e in entries {
                body.append(Data("\(e.mode) \(e.name)\0".utf8))
                body.append(contentsOf: Self.unhex(e.id))
            }
            return try writeObject(type: "tree", content: body)
        }
        return try write(top)
    }

    func commitBody(tree: String, parent: String?, message: String, at date: Date, signature: Signature) -> Data {
        let stamp = "\(Int(date.timeIntervalSince1970)) \(Self.offset(signature.timeZone, at: date))"
        var text = "tree \(tree)\n"
        if let parent { text += "parent \(parent)\n" }
        let author = "\(signature.author.name) <\(signature.author.email)>"
        let committer = "\(signature.committer.name) <\(signature.committer.email)>"
        text += "author \(author) \(stamp)\ncommitter \(committer) \(stamp)\n\n\(message)\n"
        return Data(text.utf8)
    }

    /// Git's `+hhmm` or `-hhmm` for a zone at an instant (daylight saving included).
    static func offset(_ zone: TimeZone, at date: Date) -> String {
        let seconds = zone.secondsFromGMT(for: date)
        let minutes = abs(seconds) / 60
        return String(format: "%@%02d%02d", seconds < 0 ? "-" : "+", minutes / 60, minutes % 60)
    }

    /// Moves `refs/heads/main` to `commit` in one atomic step.
    func setRef(_ commit: String) throws {
        // The temporary file sits beside `refs/`, not in it: git reads every file under refs/heads as a branch, so a leftover there would be a broken branch.
        let temp = root.appendingPathComponent("main.tmp-\(UUID().uuidString)")
        try Data("\(commit)\n".utf8).write(to: temp)
        Self.point("ref.tempWritten")
        let fd = open(temp.path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { throw Self.lastPOSIXError() }
        let rc = Self.fullSyncFile(fd, "ref")
        close(fd)
        guard rc == 0 else { try? fm.removeItem(at: temp); throw POSIXError(.EIO) }          // not on the drive: the ref must not name what may not be there
        Self.point("ref.flushed")
        try Self.replace(temp, with: root.appendingPathComponent("refs/heads/main"), why: "ref")   // rename(2) replaces the old ref in one step: there is always a ref, the old one or the new one
        Self.point("ref.renamed")
    }
}
