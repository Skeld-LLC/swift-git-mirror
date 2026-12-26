// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

// Whose folder it is: the mirror's own, and one writer at a time.
extension GitMirror {
    /// Everything this package or git itself puts at the top of a mirror. `hooks`, `description` and `branches` are left out on purpose: `git init` and
    /// `git clone` make those and this package never does, so a folder that has them is somebody's own repository.
    static let mirrorFileNames: Set<String> = [
        "HEAD", "config", "objects", "refs", journalName,                                                                       // this package
        "packed-refs", "info", "logs", "ORIG_HEAD", "FETCH_HEAD", "gc.log", "gc.pid", "worktrees",                            // git, run on a mirror
        "HEAD.lock", "config.lock", "packed-refs.lock", "gc.pid.lock", "shallow",
        ".DS_Store", ".localized",                                                                                              // the Finder
    ]
    static func isMirrorFileName(_ name: String) -> Bool { mirrorFileNames.contains(name) || isTempFileName(name) }

    /// Throws `notAMirror` unless the folder is missing, empty, or holds a mirror and nothing else. Only names are looked at, so a damaged mirror passes.
    func checkIsMirrorFolder() throws {
        guard fm.fileExists(atPath: root.path) else { return }
        let names = try fm.contentsOfDirectory(atPath: root.path).sorted()
        if let foreign = names.first(where: { !Self.isMirrorFileName($0) }) { throw MirrorError.notAMirror(found: foreign) }
        // `objects` is the first thing a new mirror gets. A folder with a file called "config" and no objects is something else.
        if !names.contains("objects"), let first = names.first(where: { !$0.hasPrefix(".") }) { throw MirrorError.notAMirror(found: first) }
    }

    /// Makes the folder if it is not there, checks that it is the mirror's own, and locks it. The caller unlocks it (`unlockFolder`).
    func openFolder() throws -> Int32 {
        try checkIsMirrorFolder()
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        return try Self.lockFolder(root)
    }

    /// `flock(2)` on the folder itself: nothing is written, and the system lets go of it when the process ends, however it ends. `busy` if someone else has
    /// it. A volume that has no such locks (some network drives) is used without one. Undo with `unlockFolder`.
    static func lockFolder(_ folder: URL) throws -> Int32 {
        let fd = open(folder.path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { throw lastPOSIXError() }
        if flock(fd, LOCK_EX | LOCK_NB) != 0 && errno == EWOULDBLOCK { close(fd); throw MirrorError.busy }
        return fd
    }

    /// Unlocks first: closing alone would leave the folder locked while a process the app is just starting still holds a copy of the descriptor.
    static func unlockFolder(_ fd: Int32) { flock(fd, LOCK_UN); close(fd) }

    /// Runs `body` with the lock held and `root` up to date: a mirror whose path is a symbolic link lives where the link points.
    func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock(); defer { lock.unlock() }
        root = directory
        if (try? fm.destinationOfSymbolicLink(atPath: directory.path)) != nil, let real = realpath(directory.path, nil) {
            root = URL(fileURLWithPath: String(cString: real), isDirectory: true)
            free(real)
        }
        return try body()
    }
}
