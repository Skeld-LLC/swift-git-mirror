// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

/// One file to mirror. The bytes are read only if they are needed: if `stamp` is the same as the one this `GitMirror` remembers for the same path from its
/// last successful commit, and the last commit still holds that blob, the file is known to be unchanged and `read` is never called. A stamp is a promise that
/// it changes whenever the bytes would (a content hash, a version number, a row's changing columns). Stamps live in memory only: a new `GitMirror` reads
/// everything at its first commit.
///
/// `read` returns the bytes together with the stamp that describes exactly those bytes. What the mirror remembers is that returned stamp, never the one the
/// file was listed with: if the source changed between the listing and the read, the listing's stamp would be stale and a later commit could trust it for
/// bytes that are no longer the file's (test `aStampThatWasStaleWhenReadIsNeverRemembered`). Return `nil` as the stamp for "do not remember this file": it is
/// read again on the next commit.
public struct MirrorFile: Sendable {
    public var stamp: String?
    public var read: @Sendable () throws -> (data: Data, stamp: String?)
    public init(stamp: String?, read: @escaping @Sendable () throws -> (data: Data, stamp: String?)) { self.stamp = stamp; self.read = read }
    /// Bytes already in hand: never skipped, never remembered.
    public init(_ data: Data) { stamp = nil; read = { (data, nil) } }
}

/// A plain-text copy of an app's content kept as a Git repository, so desktop Git tools can read it and every committed version is kept.
/// Written in Git's own file format directly: loose objects (blob, tree, commit) deflated with a zlib header and
/// Adler-32, `refs/heads/main`, `HEAD`, a minimal `config`. There is no `git` binary here and no networking.
///
/// `commit` only ever adds: a file that is missing from the set is left out of the new commit, and earlier commits still hold it. `erase` is the one way to
/// lose history: it rebuilds the whole mirror as one fresh commit of the files to keep, so deleted text is in no file under the folder. The folder must be the
/// mirror's own: both refuse one that holds anything else. A kill at any moment leaves a valid repository: objects are written first and the ref is replaced
/// last, atomically.
public final class GitMirror: @unchecked Sendable {
    /// What one call to `commit` did.
    public struct CommitResult: Equatable, Sendable {
        /// A new commit was made (false when nothing changed).
        public var committed: Bool
        /// The commit `main` now names.
        public var commit: String
        /// Loose objects written by this call.
        public var newObjects: Int
        /// Text that an earlier `erase`, or a save that was cut off, should have removed may still be on disk: a file could not be overwritten or removed.
        /// `erase` tries again.
        public var leftoversRemain: Bool
        public init(committed: Bool, commit: String, newObjects: Int, leftoversRemain: Bool) {
            self.committed = committed; self.commit = commit; self.newObjects = newObjects; self.leftoversRemain = leftoversRemain
        }
    }

    /// What one call to `erase` did. The mirror is the one new commit in any case.
    public struct EraseResult: Equatable, Sendable {
        /// The one commit the mirror now has.
        public var commit: String
        /// Loose objects in the new repository.
        public var newObjects: Int
        /// Every file of the old copy was overwritten with zeros and removed. If false, something of it is still on disk in a folder beside the mirror
        /// (`<mirror>.gitmirror-rebuild-<uuid>`): tell the person, or call `erase` again. Every later save tries again too.
        public var oldCopyIsGone: Bool
        public init(commit: String, newObjects: Int, oldCopyIsGone: Bool) { self.commit = commit; self.newObjects = newObjects; self.oldCopyIsGone = oldCopyIsGone }
    }

    /// A name and an email, as git writes them in a commit: `Name <email>`.
    public struct Identity: Hashable, Sendable {
        public var name: String
        public var email: String
        public init(name: String, email: String) { self.name = name; self.email = email }
    }

    /// Who and when a single commit records, where it differs from the mirror's own author and UTC.
    struct Signature {
        var author: Identity
        var committer: Identity
        var timeZone: TimeZone
    }

    /// The mirror's folder, as the app gave it.
    public let directory: URL
    /// Who the commits say wrote them (author and committer) unless a commit says otherwise. Checked at each commit: no line break, NUL, `<` or `>`.
    public let authorName: String
    public let authorEmail: String

    let fm = FileManager.default
    /// Recursive, so that the closures an app passes to `commit` may read the mirror. A save inside a save is refused (`isSaving`).
    let lock = NSRecursiveLock()
    var isSaving = false
    /// The folder itself: `directory`, with a symbolic link followed. Set at the start of each call.
    var root: URL
    /// path -> the stamp and blob id of the last successful commit (see `MirrorFile`).
    var known: [String: (stamp: String, blob: String)] = [:]
    /// Objects this `GitMirror` has written or read back and checked, so that each is checked once.
    var checked: Set<String> = []
    /// Objects written by the save in progress that do not have their names yet (see `publish`).
    var pending: [PendingObject] = []
    var pendingIDs: Set<String> = []
    var objectTempsSwept = false

    /// Test-only (internal): write objects but stop before the ref moves, as a crash would.
    var simulateCrashBeforeRef = false
    struct SimulatedCrash: Error {}
    /// Test-only (internal, reached with `@testable import`): called with a label at each step where a kill or a power cut would leave the disk in a
    /// different state. The crash tests block here and SIGKILL the process. Nil outside tests, so it costs one nil check per step.
    nonisolated(unsafe) static var crashHook: ((String) -> Void)?
    @inline(__always) static func point(_ label: @autoclosure () -> String) { crashHook?(label()) }
    /// Test-only: called for every flush (after it, with the system call's result: `fsync:object rc=0`) and every rename the crash-safety argument rests on
    /// (before it: `rename:ref <from> -> <to>`, `swap:rebuild <a> <b>`), so a test can check which calls are made, in which order, and what is on the disk
    /// when they are about to happen. Nil outside tests, so it costs one nil check per call. Every flush and every rename goes through the functions below.
    nonisolated(unsafe) static var fsHook: ((String) -> Void)?
    @inline(__always) static func trace(_ label: @autoclosure () -> String) { fsHook?(label()) }
    /// Test-only: pretend the volume cannot exchange two folders, so the two-rename fallback of a rebuild runs.
    var swapUnavailable = false

    /// `directory` must be a folder of the mirror's own. It is made at the first save if it is not there.
    public init(directory: URL, authorName: String, authorEmail: String) {
        self.directory = directory; self.authorName = authorName; self.authorEmail = authorEmail; root = directory
    }

    // MARK: Committing

    /// Commits `files` if they differ from the last commit. `files` is the whole current set (path to bytes, paths like `entries/<id>.md`), not only what
    /// changed: a file that is missing is left out of the new commit. Nothing is ever erased; earlier commits still hold it.
    ///
    /// `author` and `committer` default to the mirror's author; `timeZone` (UTC by default) sets the offset git shows beside the time. The instant is `date` either way.
    @discardableResult
    public func commit(files: [String: Data], message: String, at date: Date, timeZone: TimeZone = TimeZone(secondsFromGMT: 0)!,
                       author: Identity? = nil, committer: Identity? = nil) throws -> CommitResult {
        try commit(files: files.mapValues { MirrorFile($0) }, message: { _ in message }, at: date, timeZone: timeZone, author: author, committer: committer)
    }

    /// The same, for files that may not need reading (see `MirrorFile`). `message` is a function here: it is given the paths the last commit held (empty for the
    /// first commit), so a message can say what is new without the caller reading the repository twice. It and `read` may read the mirror, and may not save to it.
    @discardableResult
    public func commit(files: [String: MirrorFile], message: (Set<String>) -> String, at date: Date,
                       timeZone: TimeZone = TimeZone(secondsFromGMT: 0)!, author: Identity? = nil, committer: Identity? = nil) throws -> CommitResult {
        try saving {
            let signature = try checkedSignature(paths: files.keys, date: date, timeZone: timeZone, author: author, committer: committer)
            let folderLock = try openFolder(); defer { Self.unlockFolder(folderLock) }
            try checkNotPacked()
            Self.point("commit.start")
            let clean = removeLeftovers()
            let head = try blobsInHead()                        // path -> blob id in the last commit, read once; damage is reported, never read as "empty"
            let parent = try headCommit()
            let message = message(Set(head.keys))
            guard !message.utf8.contains(0) else { throw MirrorError.invalidMessage }
            do {
                try ensureLayout()
                let (blobs, remembered) = try writeBlobs(files, head: head)
                let tree = try writeTrees(blobs)
                if let parent, try treeOf(commit: parent) == tree {
                    let repaired = pending.count                       // nothing changed, so anything written replaces a damaged or missing object
                    try publish(journal: nil)
                    known = remembered
                    return CommitResult(committed: false, commit: parent, newObjects: repaired, leftoversRemain: !clean)
                }
                let id = try writeObject(type: "commit", content: commitBody(tree: tree, parent: parent, message: message, at: date, signature: signature))
                let written = pending.count
                try publish(journal: (parent: parent, commit: id))
                Self.point("commit.objectsDone")
                if simulateCrashBeforeRef { throw SimulatedCrash() }
                try setRef(id)
                try? fm.removeItem(at: journalURL)
                Self.point("commit.done")
                known = remembered
                return CommitResult(committed: true, commit: id, newObjects: written, leftoversRemain: !clean)
            } catch let crash as SimulatedCrash {
                pending = []; pendingIDs = []
                throw crash
            } catch {
                discardPending()
                undoInterruptedSave()
                throw error
            }
        }
    }

    // MARK: Erasing

    /// Deletes history for good: the whole mirror is replaced by one fresh commit of `files`, and the old copy is overwritten with zeros and removed. Text that
    /// is not in `files` is then in no file under the folder or beside it. Every earlier version is given up on purpose.
    ///
    /// The old copy is never read, so this works on a mirror that is damaged or packed. It throws `nothingToKeep` for an empty set, which is what an app passes
    /// when its database failed to load, unless `evenIfEmpty` is true. Look at `oldCopyIsGone` in the result.
    ///
    /// What it cannot do: take the text out of a backup, a clone with files of its own, or the spare blocks of a solid-state drive (see README).
    @discardableResult
    public func erase(keeping files: [String: Data], message: String, at date: Date, timeZone: TimeZone = TimeZone(secondsFromGMT: 0)!,
                      author: Identity? = nil, committer: Identity? = nil, evenIfEmpty: Bool = false) throws -> EraseResult {
        try erase(keeping: files.mapValues { MirrorFile($0) }, message: message, at: date, timeZone: timeZone, author: author, committer: committer, evenIfEmpty: evenIfEmpty)
    }

    /// The same, for files read one at a time. Every file is read, whatever its stamp; the next commit skips the unchanged ones again.
    @discardableResult
    public func erase(keeping files: [String: MirrorFile], message: String, at date: Date, timeZone: TimeZone = TimeZone(secondsFromGMT: 0)!,
                      author: Identity? = nil, committer: Identity? = nil, evenIfEmpty: Bool = false) throws -> EraseResult {
        try saving {
            let signature = try checkedSignature(paths: files.keys, date: date, timeZone: timeZone, author: author, committer: committer)
            guard !message.utf8.contains(0) else { throw MirrorError.invalidMessage }
            guard evenIfEmpty || !files.isEmpty else { throw MirrorError.nothingToKeep }
            let folderLock = try openFolder(); defer { Self.unlockFolder(folderLock) }
            Self.point("erase.start")
            let earlierGone = removeRebuildFolders()

            // The new repository, complete, beside the old one.
            let fresh = rebuildFolderURL()
            let builder = GitMirror(directory: fresh, authorName: authorName, authorEmail: authorEmail)
            let remembered: [String: (stamp: String, blob: String)], id: String, written: Int, freshLock: Int32
            do {
                try fm.createDirectory(at: fresh, withIntermediateDirectories: true)
                freshLock = try Self.lockFolder(fresh)                 // it becomes the live folder at the swap; nobody else may write there until the old copy is gone
                do {
                    try builder.ensureLayout()
                    let blobs: [String: String]
                    (blobs, remembered) = try builder.writeBlobs(files, head: [:])
                    let tree = try builder.writeTrees(blobs)
                    id = try builder.writeObject(type: "commit", content: commitBody(tree: tree, parent: nil, message: message, at: date, signature: signature))
                    written = builder.pending.count
                    try builder.publish(journal: nil)                  // no journal: a cut-off rebuild is thrown away whole
                    try builder.setRef(id)
                } catch { Self.unlockFolder(freshLock); throw error }
            } catch {
                Self.overwriteAndRemoveTree(fresh)
                throw error
            }
            defer { Self.unlockFolder(freshLock) }
            Self.point("rebuild.freshBuilt")

            let old: URL
            do {
                try checkIsMirrorFolder()                              // again: files may have been put there while the new repository was being built
                old = try swapIn(fresh)
            } catch {
                Self.overwriteAndRemoveTree(fresh)
                throw error
            }
            let gone = Self.overwriteAndRemoveTree(old)
            Self.point("rebuild.done")
            known = remembered
            checked = builder.checked
            return EraseResult(commit: id, newObjects: written, oldCopyIsGone: gone && earlierGone)
        }
    }

    /// Puts `fresh` in the mirror's place and returns where the old copy is now.
    private func swapIn(_ fresh: URL) throws -> URL {
        let parent = root.deletingLastPathComponent()
        // One atomic step puts the new repository in place and the old one beside it (macOS `renamex_np` with RENAME_SWAP, documented in rename(2)):
        // there is never a moment with no repository, or with half of each. Where the volume cannot swap, fall back to two renames (a gap between them).
        if !swapUnavailable {
            Self.trace("swap:rebuild \(fresh.path) \(root.path)")
            if renamex_np(fresh.path, root.path, UInt32(RENAME_SWAP)) == 0 {
                Self.point("rebuild.swapped")
                Self.flushDirectory(parent, "dir.swap")          // the swap is on the drive before the old copy's bytes are overwritten
                Self.point("rebuild.swapFlushed")
                return fresh                                     // this name now holds the OLD copy
            }
        }
        let old = rebuildFolderURL()
        try Self.moveFolder(root, to: old)
        Self.point("rebuild.oldMoved")
        do { try Self.moveFolder(fresh, to: root) } catch { try? Self.moveFolder(old, to: root); throw error }
        Self.point("rebuild.freshInPlace")
        Self.flushDirectory(parent, "dir.swap")
        return old
    }

    // MARK: The parts of a save

    /// Runs `body` with the lock held and the folder's real path known, and refuses a save inside a save.
    private func saving<T>(_ body: () throws -> T) throws -> T {
        try locked {
            guard !isSaving else { throw MirrorError.nestedSave }
            isSaving = true; defer { isSaving = false }
            return try body()
        }
    }

    /// Everything that is checked before anything is written, or even looked at.
    private func checkedSignature(paths: Dictionary<String, MirrorFile>.Keys, date: Date, timeZone: TimeZone, author: Identity?, committer: Identity?) throws -> Signature {
        for path in paths { guard Self.isSafePath(path) else { throw MirrorError.unsafePath(path) } }
        try Self.checkNoClash(paths)
        let own = Identity(name: authorName, email: authorEmail)
        let signature = Signature(author: author ?? own, committer: committer ?? author ?? own, timeZone: timeZone)
        for who in [signature.author, signature.committer] {
            guard Self.isValidIdentity(who.name), Self.isValidIdentity(who.email) else { throw MirrorError.invalidAuthor }
        }
        guard Self.isValidDate(date) else { throw MirrorError.invalidDate }
        return signature
    }

    /// Writes a blob for every file that is new or changed. Returns every file's blob id, and what to remember if the save succeeds.
    private func writeBlobs(_ files: [String: MirrorFile], head: [String: String]) throws -> (blobs: [String: String], remembered: [String: (stamp: String, blob: String)]) {
        var blobs: [String: String] = [:]
        var remembered: [String: (stamp: String, blob: String)] = [:]
        for (path, file) in files {
            if let stamp = file.stamp, let k = known[path], k.stamp == stamp, head[path] == k.blob, objectExists(k.blob) { blobs[path] = k.blob; remembered[path] = k; continue }
            let (data, readStamp) = try file.read()
            guard data.count < Self.largestObject - 64 else { throw MirrorError.fileTooLarge(path) }          // 64: git's header is part of the object
            let id = try writeObject(type: "blob", content: data)
            blobs[path] = id
            if let readStamp { remembered[path] = (readStamp, id) }          // the stamp of the bytes that were read, not the one the file was listed with
        }
        return (blobs, remembered)
    }

    // MARK: Cleaning up after a save that was cut off

    /// The names this package gives a file while it is being written: `<name>.tmp-<uuid>`, beside the file it will replace (`setRef` for the ref,
    /// `writeFileAtomically` for `HEAD` and `config`), and `objects/xx/tmp_<uuid>` for a loose object.
    static let tempFilePrefixes = ["main.tmp-", "HEAD.tmp-", "config.tmp-"]
    /// The folder a rebuild uses beside the mirror: `<mirror>.gitmirror-rebuild-<uuid>`, a name no person would choose.
    static let rebuildSuffix = ".gitmirror-rebuild-"
    func rebuildFolderURL() -> URL { root.deletingLastPathComponent().appendingPathComponent("\(root.lastPathComponent)\(Self.rebuildSuffix)\(UUID().uuidString)", isDirectory: true) }

    /// A commit or a rebuild that was cut off may have left files beside the mirror or inside it, and they may hold text that has been deleted since, so they
    /// go first. Removed here: rebuild folders; the objects of a save that never finished (`undoInterruptedSave`); every `main.tmp-<uuid>`, `HEAD.tmp-<uuid>`
    /// and `config.tmp-<uuid>` in the repository's root and in `refs/heads` (a ref temp file there, from older versions, would be read by git as a branch);
    /// and, once per `GitMirror` (a kill ends the process, so a new one is where a leftover can have come from), every `objects/xx/tmp_<uuid>` (git calls these
    /// garbage). Nothing else is touched: a name has to be exactly one of these followed by a UUID. Returns false if something could not be removed.
    func removeLeftovers() -> Bool {
        var clean = removeRebuildFolders()
        if !undoInterruptedSave() { clean = false }
        for folder in [root, root.appendingPathComponent("refs/heads")] {
            for name in (try? fm.contentsOfDirectory(atPath: folder.path)) ?? [] where Self.isTempFileName(name) { try? fm.removeItem(at: folder.appendingPathComponent(name)) }
        }
        if !objectTempsSwept {
            let objects = root.appendingPathComponent("objects")
            var temps: [URL] = []
            for sub in (try? fm.contentsOfDirectory(atPath: objects.path)) ?? [] where sub.utf8.count == 2 {
                let folder = objects.appendingPathComponent(sub)
                for name in (try? fm.contentsOfDirectory(atPath: folder.path)) ?? [] where name.hasPrefix("tmp_") && UUID(uuidString: String(name.dropFirst(4))) != nil {
                    temps.append(folder.appendingPathComponent(name))
                }
            }
            if Self.overwriteAndRemove(files: temps) { objectTempsSwept = true } else { clean = false }
        }
        return clean
    }

    /// Removes what a cut-off rebuild left beside the mirror. Only folders with this package's own name for them that hold nothing but a repository's files.
    func removeRebuildFolders() -> Bool {
        let parent = root.deletingLastPathComponent()
        let prefix = root.lastPathComponent + Self.rebuildSuffix
        var clean = true
        for name in (try? fm.contentsOfDirectory(atPath: parent.path)) ?? [] where name.hasPrefix(prefix) && UUID(uuidString: String(name.dropFirst(prefix.count))) != nil {
            let url = parent.appendingPathComponent(name, isDirectory: true)
            guard let names = try? fm.contentsOfDirectory(atPath: url.path), names.allSatisfy(Self.isMirrorFileName) else { clean = false; continue }
            if !Self.overwriteAndRemoveTree(url) { clean = false }
        }
        return clean
    }

    static func isTempFileName(_ name: String) -> Bool {
        for prefix in tempFilePrefixes where name.hasPrefix(prefix) { return UUID(uuidString: String(name.dropFirst(prefix.count))) != nil }
        return false
    }
}
