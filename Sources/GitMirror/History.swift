// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

// Reading: the commits on `main`, newest first, and any file as it was in any of them. Nothing here writes, so it cannot touch crash safety. Every object
// read is checked (zlib header, Adler-32, size, SHA-1). Safe from any thread, and from inside the closures of a save (which see the last finished save).
extension GitMirror {
    /// One saved version of the whole set of files, as git wrote it.
    public struct Commit: Hashable, Identifiable, Sendable {
        public var id: String
        /// Empty for the first commit (and for the one commit an `erase` leaves).
        public var parents: [String]
        public var author: Identity
        public var committer: Identity
        /// The author time.
        public var date: Date
        /// The offset git recorded beside the author time, in seconds east of UTC.
        public var secondsFromGMT: Int
        public var message: String
        public init(id: String, parents: [String], author: Identity, committer: Identity, date: Date, secondsFromGMT: Int, message: String) {
            self.id = id; self.parents = parents; self.author = author; self.committer = committer
            self.date = date; self.secondsFromGMT = secondsFromGMT; self.message = message
        }
    }

    /// The newest commit, or nil if the mirror has none yet.
    public func head() throws -> Commit? {
        try locked { try headCommit().map(readCommit) }
    }

    /// The commits on `main`, newest first, following first parents, at most `limit`. Empty if the mirror has no commit yet.
    public func history(limit: Int = .max) throws -> [Commit] {
        try locked {
            var out: [Commit] = []
            guard limit > 0 else { return out }
            try walkHistory { out.append($0); return out.count < limit }
            return out
        }
    }

    /// The commits in which one file was new or changed, newest first, at most `limit`: the list for an "earlier versions" screen. Read each with
    /// `data(_:at:)`. A commit that only removed the file is not listed.
    public func versions(of path: String, limit: Int = .max) throws -> [Commit] {
        try locked {
            var out: [Commit] = []
            guard limit > 0 else { return out }
            var newer: (commit: Commit, blob: String?)?                                 // the commit visited just before, which is one save later
            try walkHistory { commit in
                let blob = try blobID(of: path, at: commit.id)
                if let newer, let changed = newer.blob, changed != blob { out.append(newer.commit) }
                newer = (commit, blob)
                return out.count < limit
            }
            if out.count < limit, let newer, newer.blob != nil { out.append(newer.commit) }          // the walk reached the first commit
            return out
        }
    }

    /// The bytes of one file in a commit (the newest one if `commit` is nil), or nil if that commit has no such file or the mirror has no commit yet.
    /// Throws `noSuchCommit` if `commit` is not one here.
    public func data(_ path: String, at commit: String? = nil) throws -> Data? {
        try locked {
            guard let id = try commit.map(checkedCommitID) ?? headCommit(), let blob = try blobID(of: path, at: id) else { return nil }
            return try readObject(blob).content
        }
    }

    /// Every file path in a commit (the newest one if `commit` is nil). Empty if the mirror has no commit yet. Throws `noSuchCommit` if `commit` is not one here.
    public func paths(at commit: String? = nil) throws -> Set<String> {
        try locked {
            guard let id = try commit.map(checkedCommitID) ?? headCommit() else { return [] }
            return Set(try blobs(atCommit: id).keys)
        }
    }

    // MARK: Parts

    /// Calls `visit` for each commit from the newest back, until it returns false or the first commit is reached.
    func walkHistory(_ visit: (Commit) throws -> Bool) throws {
        var next = try headCommit()
        var seen = Set<String>()
        while let id = next {
            guard seen.insert(id).inserted else { throw MirrorError.damaged(object: id) }      // a loop is not a history
            let commit = try readCommit(id)
            guard try visit(commit) else { return }
            next = commit.parents.first
        }
    }

    /// The id an app passed in, if it is a commit here.
    func checkedCommitID(_ id: String) throws -> String {
        guard Self.isObjectID(id) else { throw MirrorError.noSuchCommit(id) }
        guard objectExists(id) else { try checkNotPacked(); throw MirrorError.noSuchCommit(id) }
        guard try readObject(id).type == "commit" else { throw MirrorError.noSuchCommit(id) }
        return id
    }

    /// The blob one path names in a commit, reading only the folders on the way.
    func blobID(of path: String, at commit: String) throws -> String? {
        var tree = try treeOf(commit: commit)
        let parts = Self.components(path)
        for (i, part) in parts.enumerated() {
            guard let entry = try entries(ofTree: tree).first(where: { $0.name == part }), entry.isTree == (i < parts.count - 1) else { return nil }
            tree = entry.id
        }
        return tree
    }

    func readCommit(_ id: String) throws -> Commit {
        let raw = try readObject(id)
        guard raw.type == "commit", let commit = Self.parseCommit(id: id, raw.content) else { throw MirrorError.damaged(object: id) }
        return commit
    }

    /// Header lines, an empty line, then the message. Split on bytes, as git does.
    static func parseCommit(id: String, _ content: Data) -> Commit? {
        let bytes = [UInt8](content)
        var parents: [String] = []
        var author: (Identity, Int, Int)?
        var committer: (Identity, Int, Int)?
        var start = 0
        while let end = bytes[start...].firstIndex(of: 0x0A), end > start {
            let line = bytes[start..<end]
            if line.starts(with: "parent ".utf8) { parents.append(String(decoding: line.dropFirst(7), as: UTF8.self)) }
            else if line.starts(with: "author ".utf8) { author = person(line.dropFirst(7)) }
            else if line.starts(with: "committer ".utf8) { committer = person(line.dropFirst(10)) }
            start = end + 1
        }
        guard start < bytes.count, bytes[start] == 0x0A, let author, let committer else { return nil }
        var message = bytes[(start + 1)...]
        if message.last == 0x0A { message.removeLast() }
        return Commit(id: id, parents: parents, author: author.0, committer: committer.0, date: Date(timeIntervalSince1970: TimeInterval(author.1)),
                      secondsFromGMT: author.2, message: String(decoding: message, as: UTF8.self))
    }

    /// `Name <email> 1767225600 -0800` to its parts, or nil.
    static func person(_ line: ArraySlice<UInt8>) -> (Identity, Int, Int)? {
        guard let open = line.firstIndex(of: 0x3C), let close = line.lastIndex(of: 0x3E), open < close else { return nil }
        var name = line[..<open]
        if name.last == 0x20 { name.removeLast() }                                  // the one space git puts before `<`
        let rest = String(decoding: line[(close + 1)...], as: UTF8.self).split(separator: " ")
        guard rest.count == 2, let seconds = Int(rest[0]), rest[1].count == 5, let sign = rest[1].first, sign == "+" || sign == "-",
              let hhmm = Int(rest[1].dropFirst()) else { return nil }
        let offset = (hhmm / 100 * 3600 + hhmm % 100 * 60) * (sign == "-" ? -1 : 1)
        return (Identity(name: String(decoding: name, as: UTF8.self), email: String(decoding: line[(open + 1)..<close], as: UTF8.self)), seconds, offset)
    }
}
