// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

// Checks made before anything is written, and the hex helpers. Git compares bytes, so these do too: to Swift, a slash followed by a combining accent is one
// character that is not a slash.
extension GitMirror {
    static let hexDigits = Array("0123456789abcdef".utf8)
    static func hex(_ bytes: ArraySlice<UInt8>) -> String {
        String(unsafeUninitializedCapacity: bytes.count * 2) { out in
            var o = 0
            for b in bytes { out[o] = hexDigits[Int(b >> 4)]; out[o + 1] = hexDigits[Int(b & 15)]; o += 2 }
            return o
        }
    }
    static func unhex(_ id: String) -> [UInt8] {
        var out: [UInt8] = []; out.reserveCapacity(20)
        var high: UInt8?
        for c in id.utf8 {
            let v: UInt8 = c >= 0x61 ? c - 0x61 + 10 : c - 0x30
            if let h = high { out.append(h << 4 | v); high = nil } else { high = v }
        }
        return out
    }
    /// A full object id: 40 lowercase hex digits.
    static func isObjectID(_ id: String) -> Bool { id.utf8.count == 40 && id.utf8.allSatisfy { (0x30...0x39).contains($0) || (0x61...0x66).contains($0) } }

    /// The parts of a path, split at every `/` byte.
    static func components(_ path: String) -> [String] {
        path.utf8.split(separator: 0x2F, omittingEmptySubsequences: false).map { String(decoding: $0, as: UTF8.self) }
    }

    /// Refuses two paths where one needs to be a folder and the other a file of the same name (`a` and `a/b`): git rejects such a tree. Reports the
    /// shortest clashing folder path of the first offending file, in byte order, so the error is the same on every run.
    static func checkNoClash<S: Sequence>(_ paths: S) throws where S.Element == String {
        let all = Set(paths)
        for path in all.sorted(by: { Array($0.utf8).lexicographicallyPrecedes(Array($1.utf8)) }) {
            var prefix = ""
            for part in components(path).dropLast() {
                prefix += prefix.isEmpty ? part : "/" + part
                if all.contains(prefix) { throw MirrorError.pathClash(prefix) }
            }
        }
    }

    /// An author name or email ends up between fixed delimiters on the commit's author line (`name <email> time zone`), so it cannot hold a line break,
    /// a NUL, `<` or `>`.
    static func isValidIdentity(_ s: String) -> Bool { !s.unicodeScalars.contains { $0 == "\n" || $0 == "\r" || $0 == "\0" || $0 == "<" || $0 == ">" } }

    /// Git's commit time is seconds since 1970 and fsck rejects a negative one. The upper bound (year 9999) keeps the conversion to an integer safe.
    static func isValidDate(_ d: Date) -> Bool { let t = d.timeIntervalSince1970; return t.isFinite && t >= 0 && t < 253_402_300_800 }

    static func isSafePath(_ path: String) -> Bool {
        !path.utf8.contains(0) && components(path).allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." && !isDotGit($0) }
    }

    /// Whether some disk would open this name as a repository's own `.git` folder. `git fsck --strict` rejects such a name and a clone cannot check it out.
    /// The rules are git's own (`is_hfs_dotgit` and `is_ntfs_dotgit`): any mix of capitals, invisible characters the Mac's file system skips, the Windows
    /// short name `git~1`, and what Windows ignores at the end of a name.
    static func isDotGit(_ name: String) -> Bool {
        let visible = name.unicodeScalars.filter { s in
            !((0x200C...0x200F).contains(s.value) || (0x202A...0x202E).contains(s.value) || (0x206A...0x206F).contains(s.value) || s.value == 0xFEFF)
        }
        let bytes = String(String.UnicodeScalarView(visible)).utf8.map { (0x41...0x5A).contains($0) ? $0 + 0x20 : $0 }
        for stem in [Array(".git".utf8), Array("git~1".utf8)] where bytes.starts(with: stem) {
            let rest = bytes.dropFirst(stem.count).drop { $0 == 0x2E || $0 == 0x20 }          // dots and spaces at the end do not count
            if rest.isEmpty || rest.first == 0x5C || rest.first == 0x3A { return true }          // `\` and `:` end the name on Windows
        }
        return false
    }
}
