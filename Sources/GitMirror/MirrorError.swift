// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

/// What can go wrong, one case for each thing an app would do something different about. `localizedDescription` gives the same text as `description`.
/// Errors from the file system (a full disk, no permission) come through as `POSIXError` or `CocoaError`.
public enum MirrorError: Error, Equatable, Sendable {
    // What the app passed in. Nothing was written.

    /// A path that leaves the mirror, is empty, or has a part git refuses (`..`, `.git` in any spelling).
    case unsafePath(String)
    /// Two paths need the same name as both a file and a folder (`a` and `a/b`). The folder's path is given.
    case pathClash(String)
    /// The file at this path is larger than the 1 GB this package can read back.
    case fileTooLarge(String)
    /// The author name or email has a line break, a NUL, `<` or `>`, which would make a commit git rejects.
    case invalidAuthor
    /// The commit date is before 1970, after the year 9999, or not a number.
    case invalidDate
    /// The commit message holds a NUL, which git rejects.
    case invalidMessage
    /// `erase` was given no files to keep. That is what an app passes when its database failed to load. If everything really should go, pass `evenIfEmpty: true`.
    case nothingToKeep

    // The folder. Nothing was written.

    /// The folder holds something that is not part of a mirror (its name is given). A mirror needs a folder of its own, because `erase` replaces the whole folder.
    case notAMirror(found: String)
    /// Another `GitMirror`, or another process, is writing to this folder now. Try again later.
    case busy
    /// `commit` or `erase` was called from inside a `read` or `message` closure of a save that is still running.
    case nestedSave

    // The repository.

    /// There is no commit with this id here: it was erased, it was never here, or it is not a full id of 40 characters. The mirror itself is fine.
    case noSuchCommit(String)
    /// There is no branch `main`, but there is another one (its name is given): someone renamed the branch with a git tool. A save would start a second history.
    case noMainBranch(found: String)
    /// The repository holds pack files or `packed-refs` (someone ran `git gc` or `git repack` on it). This package reads loose objects and a loose ref only,
    /// so it refuses rather than start a second history beside the first. The history is fine. See README, "If someone runs git gc". `erase` still works.
    case packed
    /// A file of the repository is missing, unreadable or damaged: an object id, or `refs/heads/main`. `erase` still works.
    case damaged(object: String)
}

extension MirrorError: LocalizedError, CustomStringConvertible {
    public var errorDescription: String? { description }

    public var description: String {
        switch self {
        case .unsafePath(let p): return "“\(p)” cannot be the path of a file in the mirror."
        case .pathClash(let p): return "\(p) is needed as both a file and a folder."
        case .fileTooLarge(let p): return "\(p) is larger than 1 GB, the most the mirror can hold in one file."
        case .invalidAuthor: return "The author name or email has a character git does not allow there."
        case .invalidDate: return "The commit date is before 1970 or after the year 9999."
        case .invalidMessage: return "The commit message holds a NUL character, which git does not allow."
        case .nothingToKeep: return "The mirror was asked to erase its history and keep no files at all, so it did nothing."
        case .notAMirror(let name): return "The mirror's folder holds “\(name)”, which is not part of a mirror. The mirror needs a folder of its own."
        case .busy: return "Something else is writing to the mirror. Try again later."
        case .nestedSave: return "The mirror was asked to save while it was already saving."
        case .noSuchCommit(let id): return "The mirror has no commit \(id)."
        case .noMainBranch(let name): return "The mirror's branch “main” is gone, but there is a branch “\(name)”. Rename it back to “main”."
        case .packed: return "The mirror was packed by git gc or git repack. Its history is safe, but it has to be unpacked before anything can be added."
        case .damaged(let object): return "Part of the mirror is missing or damaged (\(object))."
        }
    }
}
