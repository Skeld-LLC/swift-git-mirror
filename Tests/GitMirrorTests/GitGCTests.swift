// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

#if !os(iOS)      // needs git or a second process; PortableTests runs on an iPhone too
import Foundation
import Testing
@testable import GitMirror

/// `git gc` on a mirror. Git moves `refs/heads/main` into `packed-refs` and every object into `objects/pack`; this package reads neither. Before 0.3.0 the
/// next commit then found "no commit", wrote a new root commit and orphaned the old history, and it could not see what had been deleted since the last commit.
/// Now it refuses, and new mirrors turn off Git's automatic gc. Judged by the developer tools' real `git`.
@Suite("GitMirror after git gc")
struct GitGCTests {
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    func mirror() -> (GitMirror, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("gm-gc-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let dir = root.appendingPathComponent("Mirror")
        return (GitMirror(directory: dir, authorName: "Test", authorEmail: "test@localhost"), dir)
    }

    @discardableResult
    func git(_ dir: URL, _ args: [String], input: Data? = nil) throws -> String {
        let r = CrashTests.git(dir, args, input: input)
        guard r.status == 0 else { throw Failure("git \(args.joined(separator: " ")): \(r.err)") }
        return String(decoding: r.out, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    struct Failure: Error, CustomStringConvertible { var description: String; init(_ d: String) { description = d } }

    /// Two commits, then the real `git gc`.
    func gcAfterTwoCommits() throws -> (GitMirror, URL, String) {
        let (m, dir) = mirror()
        try m.commit(files: ["a.md": Data("one".utf8), "secret.md": Data("SECRETWORDS-gc".utf8)], message: "one", at: t0)
        let second = try m.commit(files: ["a.md": Data("two".utf8), "secret.md": Data("SECRETWORDS-gc".utf8)], message: "two", at: t0.addingTimeInterval(10)).commit
        try git(dir, ["gc", "--quiet"])
        // what gc does to the layout this package writes
        #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("packed-refs").path))
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("refs/heads/main").path), "gc moved the ref into packed-refs")
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.appendingPathComponent("objects/pack").path).contains { $0.hasSuffix(".pack") })
        return (m, dir, second)
    }

    @Test("After git gc, a commit refuses instead of starting a new history, and writes nothing")
    func commitAfterGCRefuses() throws {
        let (m, dir, second) = try gcAfterTwoCommits()
        #expect(throws: MirrorError.packed) { try m.commit(files: ["a.md": Data("three".utf8), "secret.md": Data("SECRETWORDS-gc".utf8)], message: "three", at: t0.addingTimeInterval(20)) }
        // a deletion must not slip through either: before the fix it was not seen, because the last commit read as empty
        #expect(throws: MirrorError.packed) { try m.commit(files: ["a.md": Data("three".utf8)], message: "deleted", at: t0.addingTimeInterval(30)) }
        // a new GitMirror on the same folder (a relaunched app) refuses too
        #expect(throws: MirrorError.packed) { try GitMirror(directory: dir, authorName: "Test", authorEmail: "test@localhost").commit(files: ["a.md": Data("three".utf8)], message: "m", at: t0.addingTimeInterval(40)) }
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("refs/heads/main").path), "no loose ref was written over the packed one")
        #expect(try git(dir, ["rev-parse", "HEAD"]) == second)
        #expect(try git(dir, ["rev-list", "--count", "HEAD"]) == "2", "the history is whole")
        try git(dir, ["fsck", "--full", "--strict"])
    }

    @Test("After git gc, the readers refuse too, rather than answer 'no commit' or 'no files'")
    func readersRefuse() throws {
        let (m, _, _) = try gcAfterTwoCommits()
        #expect(throws: MirrorError.packed) { try m.head() }
        #expect(throws: MirrorError.packed) { try m.paths() }
        #expect(throws: MirrorError.packed) { try m.data("a.md") }
    }

    @Test("git pack-refs alone, or git repack alone, is refused the same way")
    func packRefsOrRepackAlone() throws {
        do {
            let (m, dir) = mirror()
            try m.commit(files: ["a.md": Data("one".utf8)], message: "one", at: t0)
            try git(dir, ["pack-refs", "--all", "--prune"])
            #expect(throws: MirrorError.packed) { try m.commit(files: ["a.md": Data("two".utf8)], message: "two", at: t0.addingTimeInterval(10)) }
        }
        do {
            let (m, dir) = mirror()
            let first = try m.commit(files: ["a.md": Data("one".utf8)], message: "one", at: t0).commit
            try git(dir, ["repack", "-a", "-d", "-q"])
            #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("refs/heads/main").path), "repack leaves the ref loose")
            #expect(throws: MirrorError.packed) { try m.paths() }
            #expect(throws: MirrorError.packed) { try m.history() }
            #expect(throws: MirrorError.packed) { try m.data("a.md", at: first) }
            #expect(throws: MirrorError.packed) { try m.commit(files: ["a.md": Data("two".utf8)], message: "two", at: t0.addingTimeInterval(10)) }
        }
    }

    @Test("A new mirror turns off Git's automatic gc and maintenance")
    func newMirrorTurnsOffAutoGC() throws {
        let (m, dir) = mirror()
        try m.commit(files: ["a.md": Data("one".utf8)], message: "one", at: t0)
        #expect(try git(dir, ["config", "--get", "gc.auto"]) == "0")
        #expect(try git(dir, ["config", "--get", "maintenance.auto"]) == "false")
        #expect(try git(dir, ["config", "--get", "core.bare"]) == "true")
        // and a rebuild's fresh repository has the same config
        try m.erase(keeping: ["b.md": Data("b".utf8)], message: "a.md deleted", at: t0.addingTimeInterval(10))
        #expect(try git(dir, ["config", "--get", "gc.auto"]) == "0")
        try git(dir, ["fsck", "--full", "--strict"])
    }

    @Test("The README's way back: unpack the objects and write the ref loose, and the next commit continues the same history")
    func unpackingRecovers() throws {
        let (m, dir, second) = try gcAfterTwoCommits()
        let fm = FileManager.default
        let packs = dir.deletingLastPathComponent().appendingPathComponent("packs")
        try fm.createDirectory(at: packs, withIntermediateDirectories: true)
        let packDir = dir.appendingPathComponent("objects/pack")
        for name in try fm.contentsOfDirectory(atPath: packDir.path) where name.hasPrefix("pack-") {
            try fm.moveItem(at: packDir.appendingPathComponent(name), to: packs.appendingPathComponent(name))
        }
        for name in try fm.contentsOfDirectory(atPath: packs.path) where name.hasSuffix(".pack") {
            try git(dir, ["unpack-objects", "-q"], input: try Data(contentsOf: packs.appendingPathComponent(name)))
        }
        let main = try git(dir, ["rev-parse", "refs/heads/main"])
        try Data("\(main)\n".utf8).write(to: dir.appendingPathComponent("refs/heads/main"))
        try fm.removeItem(at: dir.appendingPathComponent("packed-refs"))
        try fm.removeItem(at: packs)
        #expect(main == second)
        let third = try m.commit(files: ["a.md": Data("three".utf8), "secret.md": Data("SECRETWORDS-gc".utf8)], message: "three", at: t0.addingTimeInterval(20))
        #expect(third.committed)
        #expect(try git(dir, ["rev-list", "--count", "HEAD"]) == "3", "the old history continues")
        #expect(try git(dir, ["rev-parse", "HEAD~1"]) == second)
        // and a deletion is seen again, so the deleted words go
        #expect(try m.save(files: ["a.md": Data("three".utf8)], message: "secret deleted", at: t0.addingTimeInterval(30)).erased)
        #expect(!(try git(dir, ["cat-file", "--batch-all-objects", "--batch"])).contains("SECRETWORDS-gc"))
        try git(dir, ["fsck", "--full", "--strict"])
    }
}
#endif
