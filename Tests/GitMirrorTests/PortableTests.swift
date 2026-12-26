// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
import Testing
@testable import GitMirror

/// The tests that need neither `git` nor a second process, so they also run on an iPhone simulator (docs/RELEASING.md, step 4). There the rest of this
/// folder is left out. The commit ids below are what real Git calls the same content: on a Mac the first test asks it.
@Suite("On every platform")
struct PortableTests {
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    func d(_ s: String) -> Data { Data(s.utf8) }
    struct Boom: Error {}

    func mirror() -> (GitMirror, URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("gm-portable-\(UUID().uuidString)/Mirror")
        return (GitMirror(directory: dir, authorName: "Ana Ruiz", authorEmail: "ana@example.com"), dir)
    }

    @Test("A save, a second save and an erase give the commit ids that Git gives")
    func sameIdsAsGit() throws {
        let (m, dir) = mirror()
        let one = try m.commit(files: ["entries/a.md": d("one\n"), "b.txt": d("ünï\n")], message: "First", at: t0)
        #expect(one.commit == "588d767316d61300d60321df1ffaa74b9fb10697")
        let two = try m.commit(files: ["entries/a.md": d("two\n"), "b.txt": d("ünï\n")], message: "Second", at: t0 + 60, timeZone: TimeZone(secondsFromGMT: -8 * 3600)!)
        #expect(two.commit == "8c617451e9ceba806f1ff7058a67e785574207b2")
        #expect(try m.history().map(\.message) == ["Second", "First"])
        #expect(try m.data("entries/a.md") == d("two\n") && m.data("entries/a.md", at: one.commit) == d("one\n"))
        #expect(try m.versions(of: "b.txt").map(\.id) == [one.commit])
        #if !os(iOS)
        #expect(CrashTests.git(dir, ["fsck", "--full", "--strict"]).status == 0)
        #expect(String(decoding: CrashTests.git(dir, ["rev-list", "HEAD"]).out, as: UTF8.self) == "\(two.commit)\n\(one.commit)\n")
        #endif
        let erased = try m.erase(keeping: ["b.txt": d("ünï\n")], message: "Erased", at: t0 + 120)
        #expect(erased.commit == "0a21505cb01e7ed9a76cd61ab9556edd7e77436f" && erased.oldCopyIsGone)
        #expect(try m.history().count == 1 && m.paths() == ["b.txt"])
        #expect(throws: MirrorError.noSuchCommit(one.commit)) { try m.paths(at: one.commit) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.deletingLastPathComponent().path) == ["Mirror"])
    }

    @Test("An unchanged save writes nothing, also with many files")
    func unchanged() throws {
        let (m, dir) = mirror()
        let files = Dictionary(uniqueKeysWithValues: (0..<300).map { ("d\($0 % 7)/\($0).md", d("text \($0)")) })
        let first = try m.commit(files: files, message: "1", at: t0)
        let again = try GitMirror(directory: dir, authorName: "Ana Ruiz", authorEmail: "ana@example.com").commit(files: files, message: "2", at: t0 + 1)
        #expect(first.committed && !again.committed && again.newObjects == 0 && again.commit == first.commit)
    }

    @Test("A save that throws leaves the last one as it was, and the next one works")
    func failedSave() throws {
        let (m, dir) = mirror()
        let one = try m.commit(files: ["a.md": d("a")], message: "1", at: t0)
        func count() throws -> Int { try FileManager.default.subpathsOfDirectory(atPath: dir.appendingPathComponent("objects").path).filter { $0.count == 41 }.count }
        let before = try count()
        let files = ["a.md": MirrorFile(d("b")), "b.md": MirrorFile(stamp: nil) { throw Boom() }]
        #expect(throws: Boom.self) { try m.commit(files: files, message: { _ in "2" }, at: t0 + 1) }
        #expect(try count() == before && m.head()?.id == one.commit)
        #expect(try m.commit(files: ["a.md": d("b")], message: "2", at: t0 + 2).committed)
    }

    @Test("A second mirror on the folder is told to wait; a folder with something else in it is refused")
    func otherWriters() throws {
        let (m, dir) = mirror()
        let other = GitMirror(directory: dir, authorName: "B", authorEmail: "b@example.com"), t0 = t0
        let file = MirrorFile(stamp: nil) {
            #expect(throws: MirrorError.busy) { try other.commit(files: [:], message: "x", at: t0) }
            return (Data("a".utf8), nil)
        }
        try m.commit(files: ["a.md": file], message: { _ in "1" }, at: t0)
        #expect(try other.commit(files: ["a.md": d("b")], message: "2", at: t0 + 1).committed)

        let theirs = dir.deletingLastPathComponent().appendingPathComponent("Theirs")
        try FileManager.default.createDirectory(at: theirs, withIntermediateDirectories: true)
        try d("keep").write(to: theirs.appendingPathComponent("photos.db"))
        let wrong = GitMirror(directory: theirs, authorName: "B", authorEmail: "b@example.com")
        #expect(throws: MirrorError.self) { try wrong.commit(files: ["a.md": d("a")], message: "1", at: t0) }
        #expect(throws: MirrorError.self) { try wrong.erase(keeping: ["a.md": d("a")], message: "1", at: t0) }
        #expect(try Data(contentsOf: theirs.appendingPathComponent("photos.db")) == d("keep"))
    }
}
