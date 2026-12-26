// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

// Every flush and rename the crash-safety argument rests on (docs/CRASH_SAFETY.md), and the overwriting of text that has to go.
extension GitMirror {
    // MARK: Overwriting and removing

    /// Zeroes every file under `root`, makes sure the zeros are on the drive, and only then deletes the folder and flushes its parent. Each file's bytes are
    /// overwritten and handed to the drive (`fsync`) before anything is unlinked; the drive's cache is then flushed once for the whole tree (`F_FULLFSYNC`)
    /// instead of twice per file. A large mirror is about 2,000 object files, and two full flushes per file took a rebuild from about a second to 23 s.
    /// Returns true if every file was overwritten and the folder is gone (or was never there).
    @discardableResult
    static func overwriteAndRemoveTree(_ root: URL) -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: root.path) else { return true }
        var files: [URL] = []
        var complete = true
        func collect(_ folder: URL) {
            chmod(folder.path, 0o700)                                    // a write-protected folder cannot be emptied
            guard let entries = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey]) else { complete = false; return }
            for url in entries {
                let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey])
                if values?.isDirectory == true { collect(url) } else if values?.isRegularFile == true { files.append(url) }          // a link is removed, never followed
            }
        }
        collect(root)
        if !zero(files) { complete = false }
        try? fm.removeItem(at: root)
        point("zero.removed")
        flushDirectory(root.deletingLastPathComponent(), "dir.zeroRemoved")
        return complete && !fm.fileExists(atPath: root.path)
    }

    /// The same for single files: zeroed, on the drive, then unlinked. True if every one was overwritten and is gone.
    @discardableResult
    static func overwriteAndRemove(files: [URL]) -> Bool {
        let fm = FileManager.default
        let there = files.filter { fm.fileExists(atPath: $0.path) }
        guard !there.isEmpty else { return true }
        let zeroed = zero(there)
        for url in there where unlink(url.path) != 0 {
            chmod(url.deletingLastPathComponent().path, 0o700)                    // a write-protected folder
            unlink(url.path)
        }
        return zeroed && !there.contains { fm.fileExists(atPath: $0.path) }
    }

    /// Overwrites each file with zeros and puts all of it on the drive. True if nothing failed.
    static func zero(_ files: [URL]) -> Bool {
        var complete = true
        var lastFD: Int32 = -1
        defer { if lastFD >= 0 { close(lastFD) } }
        let block = [UInt8](repeating: 0, count: 1 << 20)
        for url in files {
            var fd = open(url.path, O_WRONLY | O_NOFOLLOW | O_CLOEXEC)
            if fd < 0, chmod(url.path, 0o600) == 0 { fd = open(url.path, O_WRONLY | O_NOFOLLOW | O_CLOEXEC) }     // git's own objects are write-protected
            guard fd >= 0 else { complete = false; continue }
            var left = Int(lseek(fd, 0, SEEK_END))
            lseek(fd, 0, SEEK_SET)
            while left > 0 {
                let n = write(fd, block, min(left, block.count))
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { complete = false; break }
                left -= n
            }
            if syncFile(fd, "zero.file") != 0 { complete = false }
            point("zero.file")
            if lastFD >= 0 { close(lastFD) }
            lastFD = fd
        }
        point("zero.allZeroed")
        if lastFD >= 0, fullSyncFile(lastFD, "zero.all") != 0 { complete = false }          // every zeroed file was fsynced above; this puts the whole lot on permanent storage
        point("zero.flushed")
        return complete
    }

    // MARK: Writing

    /// Creates `url` (which must not exist), writes `data`, and `fsync`s it before returning. `fsync` hands the bytes to the drive; the one `F_FULLFSYNC` on the
    /// ref file, before the ref is moved, then makes everything fsynced before it permanent (fcntl(2): data fsync'd earlier on the same device is guaranteed
    /// persisted when F_FULLFSYNC returns). Git itself does the same in its `core.fsyncMethod=batch` mode.
    static func writeFlushed(_ data: Data, to url: URL, why: String) throws {
        let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o644)
        guard fd >= 0 else { throw lastPOSIXError() }
        defer { close(fd) }
        try data.withUnsafeBytes { raw in
            var done = 0
            while done < raw.count {
                let n = write(fd, raw.baseAddress! + done, raw.count - done)
                if n < 0 { if errno == EINTR { continue }; throw lastPOSIXError() }
                done += n
            }
        }
        guard syncFile(fd, why) == 0 else { throw lastPOSIXError() }
    }

    static func lastPOSIXError() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }

    // Every flush in this package goes through these three, so the tests can see which flushes were made and in what order (`fsHook`).

    /// `fsync(2)`: hands the file's bytes to the drive.
    @discardableResult
    static func syncFile(_ fd: Int32, _ why: String) -> Int32 {
        let rc = fsync(fd)
        trace("fsync:\(why) rc=\(rc)")
        return rc
    }

    /// `fcntl(F_FULLFSYNC)`: the same, then asks the drive to flush its cache; a barrier for everything `fsync`ed before it on the same device. A drive that
    /// does not support it (some external and network drives) gets the plain `fsync`, which is all it can do.
    @discardableResult
    static func fullSyncFile(_ fd: Int32, _ why: String) -> Int32 {
        let rc = fcntl(fd, F_FULLFSYNC)
        trace("fullfsync:\(why) rc=\(rc)")
        return rc == 0 ? 0 : syncFile(fd, why)
    }

    static func flushDirectory(_ url: URL, _ why: String) {
        let fd = open(url.path, O_RDONLY | O_CLOEXEC)
        if fd >= 0 { fullSyncFile(fd, why); close(fd) }
    }

    static func writeFileAtomically(_ data: Data, to url: URL) throws {
        let temp = url.deletingLastPathComponent().appendingPathComponent(url.lastPathComponent + ".tmp-\(UUID().uuidString)")
        try writeFlushed(data, to: temp, why: "layout")
        try replace(temp, with: url, why: "layout")
    }

    /// `rename(2)`: moves `temp` onto `url`, replacing whatever is there, in one step. (`FileManager.moveItem` refuses to replace, which is why the old code
    /// removed the ref first and so had a moment with no ref at all.)
    static func replace(_ temp: URL, with url: URL, why: String) throws {
        trace("rename:\(why) \(temp.path) -> \(url.path)")
        guard rename(temp.path, url.path) == 0 else { throw lastPOSIXError() }
    }

    /// The two-rename fallback of a rebuild (a gap between them, see docs/CRASH_SAFETY.md): `rename(2)` of a folder onto a name that does not exist.
    static func moveFolder(_ from: URL, to: URL) throws {
        trace("rename:folder \(from.path) -> \(to.path)")
        guard rename(from.path, to.path) == 0 else { throw lastPOSIXError() }
    }
}
