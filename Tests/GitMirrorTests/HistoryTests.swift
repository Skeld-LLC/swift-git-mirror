// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

#if !os(iOS)      // needs git or a second process; PortableTests runs on an iPhone too
import Foundation
import Testing
@testable import GitMirror

/// Reading the history. In the GitMirror suite, for its `mirror()`, `git` and `t0`.
extension GitMirrorTests {
    @Test("history lists the commits newest first, with what git itself reports")
    func historyMatchesGit() throws {
        let (m, dir) = mirror()
        #expect(try m.history().isEmpty)
        let ana = GitMirror.Identity(name: "Ana Writer", email: "ana@example.invalid")
        let pacific = try #require(TimeZone(identifier: "America/Los_Angeles"))
        try m.commit(files: ["a.md": Data("one".utf8)], message: "first", at: t0)
        try m.commit(files: ["a.md": Data("two".utf8), "d/b.md": Data("b".utf8)], message: "second\n\nwith a body", at: t0.addingTimeInterval(60), timeZone: pacific, author: ana)
        try m.commit(files: ["a.md": Data("two".utf8), "d/b.md": Data("b".utf8)], message: "unchanged, no commit", at: t0.addingTimeInterval(120))
        let h = try m.history()
        #expect(h.map { $0.message } == ["second\n\nwith a body", "first"])
        #expect(h.map { $0.id }.joined(separator: "\n") + "\n" == (try git(dir, ["log", "--format=%H"])))
        #expect(h[0].parents == [h[1].id] && h[1].parents.isEmpty)
        #expect(h[0].author == ana && h[1].author.name == "Mirror Tests")
        #expect(h[0].date == t0.addingTimeInterval(60))
        #expect(h[0].secondsFromGMT == pacific.secondsFromGMT(for: t0) && h[1].secondsFromGMT == 0)
        #expect(try m.history(limit: 1).map { $0.message } == ["second\n\nwith a body"])
    }

    @Test("A file as it was in an older commit; nil where that commit lacked it")
    func fileAtCommit() throws {
        let (m, _) = mirror()
        let first = try m.commit(files: ["a.md": Data("one".utf8)], message: "1", at: t0).commit
        let second = try m.commit(files: ["a.md": Data("two".utf8), "d/b.md": Data("b".utf8)], message: "2", at: t0.addingTimeInterval(1)).commit
        #expect(try m.data("a.md", at: first) == Data("one".utf8))
        #expect(try m.data("a.md", at: second) == Data("two".utf8))
        #expect(try m.data("d/b.md", at: first) == nil)
        #expect(try m.paths(at: second) == ["a.md", "d/b.md"])
        let missing = String(repeating: "0", count: 40)
        #expect(throws: MirrorError.noSuchCommit(missing)) { try m.data("a.md", at: missing) }
        #expect(throws: MirrorError.noSuchCommit("not an id")) { try m.data("a.md", at: "not an id") }
        let short = String(first.prefix(8))
        #expect(throws: MirrorError.noSuchCommit(short)) { try m.paths(at: short) }
        let tree = try m.treeOf(commit: second)
        #expect(throws: MirrorError.noSuchCommit(tree)) { try m.paths(at: tree) }          // a tree id is not a commit
    }

    @Test("After an erase the history is the one new commit, and the old text cannot be read")
    func historyAfterErase() throws {
        let (m, _) = mirror()
        let old = try m.commit(files: ["secret.md": Data("gone".utf8)], message: "1", at: t0).commit
        try m.erase(keeping: ["a.md": Data("kept".utf8)], message: "purged", at: t0.addingTimeInterval(1))
        #expect(try m.history().map { $0.message } == ["purged"])
        #expect(throws: MirrorError.noSuchCommit(old)) { try m.data("secret.md", at: old) }
    }

    @Test("A damaged commit in the middle is reported, never skipped")
    func damagedHistory() throws {
        let (m, dir) = mirror()
        let first = try m.commit(files: ["a.md": Data("1".utf8)], message: "1", at: t0).commit
        try m.commit(files: ["a.md": Data("2".utf8)], message: "2", at: t0.addingTimeInterval(1))
        let url = dir.appendingPathComponent("objects/\(first.prefix(2))/\(first.dropFirst(2))")
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
        var bytes = try Data(contentsOf: url); bytes[bytes.count - 1] ^= 0xFF; try bytes.write(to: url)
        #expect(throws: MirrorError.damaged(object: first)) { try m.history() }
        #expect(try m.history(limit: 1).count == 1)
    }

    @Test("A blob whose bytes are a commit's text is not read as a commit")
    func blobShapedLikeACommit() throws {
        let (m, dir) = mirror()
        let real = try m.commit(files: ["a.md": Data("text".utf8)], message: "1", at: t0).commit
        let body = try m.readObject(real).content                     // "tree …\nauthor …": a commit's text, naming a real tree
        try m.commit(files: ["a.md": Data("text".utf8), "note.txt": body], message: "2", at: t0.addingTimeInterval(1))
        let blob = try #require(try m.blobsInHead()["note.txt"])
        #expect(throws: MirrorError.damaged(object: blob)) { try m.readCommit(blob) }
        #expect(throws: MirrorError.noSuchCommit(blob)) { try m.data("a.md", at: blob) }
        #expect(throws: MirrorError.noSuchCommit(blob)) { try m.paths(at: blob) }
        // and if the ref itself is made to name it
        try Data("\(blob)\n".utf8).write(to: dir.appendingPathComponent("refs/heads/main"))
        #expect(throws: MirrorError.damaged(object: blob)) { try m.paths() }
        #expect(throws: MirrorError.damaged(object: blob)) { try m.commit(files: ["a.md": Data("text".utf8)], message: "3", at: t0.addingTimeInterval(2)) }
    }

    @Test("Parsing git's person line")
    func personLine() {
        func person(_ line: String) -> (GitMirror.Identity, Int, Int)? { GitMirror.person(Array(line.utf8)[...]) }
        let p = person("Ana W <ana@example.invalid> 1767225600 +0530")
        #expect(p?.0 == .init(name: "Ana W", email: "ana@example.invalid") && p?.1 == 1_767_225_600 && p?.2 == 19_800)
        #expect(person("Ana <a@x> 1 -0330")?.2 == -12_600)
        #expect(person("<a@x> 1 +0000")?.0.name == "")
        #expect(person("no email 1 +0000") == nil)
        #expect(person("Ana <a@x> 1 0000") == nil)
    }
}
#endif
