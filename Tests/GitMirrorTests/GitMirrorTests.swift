// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

#if !os(iOS)      // needs git or a second process; PortableTests runs on an iPhone too
import Foundation
import Testing
@testable import GitMirror

/// Judged by the developer tools' real `git`: the package itself never runs git.
@Suite("GitMirror")
struct GitMirrorTests {
    @discardableResult
    func git(_ dir: URL, _ args: [String]) throws -> String {
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        p.arguments = ["--git-dir", dir.path] + args
        var env = ProcessInfo.processInfo.environment; env["GIT_CONFIG_NOSYSTEM"] = "1"; env["HOME"] = NSTemporaryDirectory(); p.environment = env
        let out = Pipe(), err = Pipe(); p.standardOutput = out; p.standardError = err
        try p.run(); p.waitUntilExit()
        let o = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self), e = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        guard p.terminationStatus == 0 else { throw TestError.git(args.joined(separator: " "), e) }
        return o
    }
    enum TestError: Error { case git(String, String) }

    func mirror(author: Bool = false) -> (GitMirror, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("gm-\(UUID().uuidString)")
        let dir = root.appendingPathComponent("Mirror")
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return (author ? GitMirror(directory: dir, authorName: "Someone Else", authorEmail: "else@example.invalid") : GitMirror(directory: dir), dir)
    }
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    @Test("git accepts the repository: fsck is clean, log works, and every file reads back byte for byte")
    func gitAcceptsIt() throws {
        let (m, dir) = mirror()
        let files: [String: Data] = ["entries/a.md": Data("Ines lit the first lamp.\n\nWith \"quotes\", ‘curly’ ones and ünïcode.".utf8), "notes/b.md": Data("b".utf8), "top.md": Data("top".utf8)]
        let r = try m.commit(files: files, message: "Updated: 3 files", at: t0)
        #expect(r.committed && r.commit.count == 40 && !r.leftoversRemain)
        try git(dir, ["fsck", "--full", "--strict"])
        #expect(try git(dir, ["log", "--format=%an|%ae|%s"]).hasPrefix("Mirror Tests|tests@example.invalid|Updated: 3 files"))
        for (path, data) in files { #expect(try git(dir, ["show", "HEAD:\(path)"]) == String(decoding: data, as: UTF8.self), Comment(rawValue: path)) }
    }

    @Test("The author is the one the caller names")
    func authorIsConfigurable() throws {
        let (m, dir) = mirror(author: true)
        try m.commit(files: ["a.md": Data("a".utf8)], message: "m", at: t0)
        #expect(try git(dir, ["log", "--format=%an|%ae"]).hasPrefix("Someone Else|else@example.invalid"))
        try m.commit(files: ["a.md": Data("a".utf8), "gone.md": Data("x".utf8)], message: "m2", at: t0.addingTimeInterval(10))
        try m.erase(keeping: ["a.md": Data("a".utf8)], message: "rebuilt", at: t0.addingTimeInterval(20))     // the author must survive a rebuild
        #expect(try git(dir, ["log", "--format=%an|%ae"]).hasPrefix("Someone Else|else@example.invalid"))
    }

    @Test("A commit can name its own author, committer and time zone; git reads them back")
    func perCommitSignature() throws {
        let (m, dir) = mirror()
        let ana = GitMirror.Identity(name: "Ana Writer", email: "ana@example.invalid")
        let bot = GitMirror.Identity(name: "Sync Bot", email: "bot@example.invalid")
        let pacific = try #require(TimeZone(identifier: "America/Los_Angeles"))
        try m.commit(files: ["a.md": Data("a".utf8)], message: "one", at: t0, timeZone: pacific, author: ana, committer: bot)
        try git(dir, ["fsck", "--full", "--strict"])
        let offset = GitMirror.offset(pacific, at: t0)
        #expect(offset == "-0800" || offset == "-0700")
        #expect(try git(dir, ["log", "-1", "--format=%an|%ae|%cn|%ce|%at|%ad", "--date=format:%z"]) == "Ana Writer|ana@example.invalid|Sync Bot|bot@example.invalid|\(Int(t0.timeIntervalSince1970))|\(offset)\n")
        // An author alone is also the committer; with neither, the mirror's own author and UTC.
        try m.commit(files: ["a.md": Data("b".utf8)], message: "two", at: t0.addingTimeInterval(10), author: ana)
        #expect(try git(dir, ["log", "-1", "--format=%an|%cn|%ad", "--date=format:%z"]) == "Ana Writer|Ana Writer|+0000\n")
        try m.commit(files: ["a.md": Data("c".utf8)], message: "three", at: t0.addingTimeInterval(20))
        #expect(try git(dir, ["log", "-1", "--format=%an|%cn"]) == "Mirror Tests|Mirror Tests\n")
        // A rebuild keeps the commit's own signature.
        try m.erase(keeping: ["b.md": Data("d".utf8)], message: "rebuilt", at: t0.addingTimeInterval(30), author: ana)
        #expect(try git(dir, ["log", "--format=%an|%s"]) == "Ana Writer|rebuilt\n")
    }

    @Test("A bad per-commit name is refused before anything is written")
    func perCommitSignatureIsChecked() throws {
        let (m, dir) = mirror()
        #expect(throws: MirrorError.invalidAuthor) {
            try m.commit(files: ["a.md": Data("a".utf8)], message: "m", at: t0, committer: .init(name: "Bad <name>", email: "x@example.invalid"))
        }
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("objects").path))
    }

    @Test("Git's zone offsets: east, west, half hours, and daylight saving")
    func zoneOffsets() throws {
        let jan = Date(timeIntervalSince1970: 1_767_225_600), jul = Date(timeIntervalSince1970: 1_782_864_000)   // 2026-01-01, 2026-07-01 UTC
        #expect(GitMirror.offset(TimeZone(secondsFromGMT: 0)!, at: jan) == "+0000")
        #expect(GitMirror.offset(try #require(TimeZone(identifier: "Asia/Kolkata")), at: jan) == "+0530")
        #expect(GitMirror.offset(try #require(TimeZone(identifier: "America/St_Johns")), at: jan) == "-0330")
        #expect(GitMirror.offset(try #require(TimeZone(identifier: "America/Los_Angeles")), at: jan) == "-0800")
        #expect(GitMirror.offset(try #require(TimeZone(identifier: "America/Los_Angeles")), at: jul) == "-0700")
    }

    @Test("An unchanged set makes no new commit; a change writes only the changed file's objects")
    func incremental() throws {
        let (m, dir) = mirror()
        var files: [String: Data] = ["a.md": Data("one".utf8), "dir/b.md": Data("two".utf8)]
        let first = try m.commit(files: files, message: "first", at: t0)
        let again = try m.commit(files: files, message: "again", at: t0.addingTimeInterval(100))
        #expect(!again.committed && again.commit == first.commit)
        files["a.md"] = Data("one, changed".utf8)
        let next = try m.commit(files: files, message: "next", at: t0.addingTimeInterval(200))
        #expect(next.committed && next.newObjects <= 3, "a blob and the tree it sits in, and the root tree: \(next.newObjects)")
        #expect(try git(dir, ["rev-list", "--count", "HEAD"]).trimmingCharacters(in: .whitespacesAndNewlines) == "2")
        try git(dir, ["fsck", "--full", "--strict"])
    }

    @Test("erase rebuilds the mirror as one fresh commit, so the deleted words are in no object")
    func purgeLeavesNothing() throws {
        let (m, dir) = mirror()
        try m.commit(files: ["keep.md": Data("keeper".utf8), "secret.md": Data("SECRETWORDS-12345".utf8)], message: "one", at: t0)
        try m.commit(files: ["keep.md": Data("keeper, edited".utf8), "secret.md": Data("SECRETWORDS-12345".utf8)], message: "two", at: t0.addingTimeInterval(50))
        #expect(try git(dir, ["cat-file", "--batch-all-objects", "--batch"]).contains("SECRETWORDS-12345"))
        let r = try m.erase(keeping: ["keep.md": Data("keeper, edited".utf8)], message: "purged", at: t0.addingTimeInterval(100))
        #expect(r.oldCopyIsGone && r.newObjects == 3, "a blob, a tree, a commit: \(r)")
        #expect(try git(dir, ["rev-list", "--count", "HEAD"]).trimmingCharacters(in: .whitespacesAndNewlines) == "1", "history before the purge is given up on purpose")
        #expect(!(try git(dir, ["cat-file", "--batch-all-objects", "--batch"]).contains("SECRETWORDS-12345")))
        // and in no file on disk, in the repository or beside it
        let all = FileManager.default.enumerator(at: dir.deletingLastPathComponent(), includingPropertiesForKeys: nil)!
        for case let url as URL in all where (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
            #expect(!(try Data(contentsOf: url)).contains(Data("SECRETWORDS-12345".utf8)), Comment(rawValue: url.path))
        }
        try git(dir, ["fsck", "--full", "--strict"])
    }

    @Test("An app's own deletion rule: read its index file back, and erase when something inside a shared file is gone")
    func appRuleWithErase() throws {
        // Before 0.3.0 the package itself treated a missing id in manifest.json as a deletion. That rule belongs to the app; this is how an app keeps it.
        let (m, dir) = mirror()
        func manifest(_ ids: [String]) -> Data { try! JSONSerialization.data(withJSONObject: ["ids": ids]) }
        func ids(_ data: Data?) -> Set<String> { Set(((try? JSONSerialization.jsonObject(with: data ?? Data())) as? [String: [String]])?["ids"] ?? []) }
        func save(_ files: [String: Data], _ message: String, _ t: TimeInterval) throws -> Int {
            let gone = !ids(try m.data("manifest.json")).isSubset(of: ids(files["manifest.json"]))
            if gone { try m.erase(keeping: files, message: message, at: t0.addingTimeInterval(t)) } else { try m.commit(files: files, message: message, at: t0.addingTimeInterval(t)) }
            return try m.history().count
        }
        #expect(try m.data("manifest.json") == nil)
        #expect(try save(["manifest.json": manifest(["a", "b"]), "shared.md": Data("a SECRET-B".utf8)], "one", 0) == 1)
        #expect(try m.data("manifest.json") == manifest(["a", "b"]))
        #expect(try m.data("nothing.md") == nil)
        #expect(try save(["manifest.json": manifest(["a", "b"]), "shared.md": Data("a SECRET-B c".utf8)], "two", 10) == 2)
        #expect(try save(["manifest.json": manifest(["a"]), "shared.md": Data("a".utf8)], "three", 20) == 1)
        #expect(!(try git(dir, ["cat-file", "--batch-all-objects", "--batch"]).contains("SECRET-B")))
    }

    @Test("commit never erases: a missing file is left out of the next commit and history keeps it")
    func commitKeepsHistory() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("gm-\(UUID().uuidString)")
        let dir = root.appendingPathComponent("Mirror")
        let m = GitMirror(directory: dir, authorName: "A", authorEmail: "a@example.invalid")
        try m.commit(files: ["a.md": Data("a".utf8), "b.md": Data("old words".utf8)], message: "one", at: t0)
        let r = try m.commit(files: ["a.md": Data("a".utf8)], message: "b removed", at: t0.addingTimeInterval(10))
        #expect(r.committed)
        #expect(try m.paths() == ["a.md"])
        #expect(try git(dir, ["rev-list", "--count", "HEAD"]).trimmingCharacters(in: .whitespacesAndNewlines) == "2")
        #expect(try git(dir, ["show", "HEAD~1:b.md"]) == "old words")
        // erase works on the same files too: it is the history that goes
        try m.erase(keeping: ["a.md": Data("a".utf8)], message: "purged", at: t0.addingTimeInterval(20))
        #expect(try m.history().map(\.message) == ["purged"])
        #expect(!(try git(dir, ["cat-file", "--batch-all-objects", "--batch"]).contains("old words")))
        try git(dir, ["fsck", "--full", "--strict"])
    }

    @Test("A kill between writing objects and moving the ref leaves a valid repository that still points at the last good commit")
    func crashSafety() throws {
        let (m, dir) = mirror()
        let good = try m.commit(files: ["a.md": Data("first".utf8)], message: "one", at: t0)
        m.simulateCrashBeforeRef = true
        #expect(throws: GitMirror.SimulatedCrash.self) { try m.commit(files: ["a.md": Data("second".utf8)], message: "two", at: t0.addingTimeInterval(100)) }
        try git(dir, ["fsck", "--full"])
        #expect(try git(dir, ["rev-parse", "HEAD"]).trimmingCharacters(in: .whitespacesAndNewlines) == good.commit)
        #expect(try git(dir, ["show", "HEAD:a.md"]) == "first")
        #expect(FileManager.default.fileExists(atPath: m.journalURL.path), "the journal names what the cut-off save wrote")
        m.simulateCrashBeforeRef = false
        #expect(try m.commit(files: ["a.md": Data("second".utf8)], message: "two", at: t0.addingTimeInterval(200)).committed)
        #expect(try git(dir, ["show", "HEAD:a.md"]) == "second")
        try git(dir, ["fsck", "--full", "--strict"])
    }

    @Test("A path that leaves the repository is refused; an empty file and a large file both survive")
    func formatEdges() throws {
        let (m, dir) = mirror()
        #expect(throws: MirrorError.self) { try m.commit(files: ["../escape.md": Data("x".utf8)], message: "m", at: Date()) }
        #expect(throws: MirrorError.self) { try m.commit(files: [".git/config": Data("x".utf8)], message: "m", at: Date()) }
        let big = Data((0..<3_000_000).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ $0 >> 8) })
        try m.commit(files: ["entries/empty.md": Data(), "entries/big.md": big, "entries/a b.md": Data("space".utf8), "z.md": Data("z".utf8), "entries.md": Data("sorts before the folder".utf8)], message: "edges", at: t0)
        try git(dir, ["fsck", "--full", "--strict"])
        #expect(try git(dir, ["cat-file", "-s", "HEAD:entries/big.md"]).trimmingCharacters(in: .whitespacesAndNewlines) == "3000000")
        #expect(try git(dir, ["cat-file", "-s", "HEAD:entries/empty.md"]).trimmingCharacters(in: .whitespacesAndNewlines) == "0")
    }

    @Test("A rebuild that was cut off leaves nothing behind: its folder is removed before the next commit, and nothing else beside the mirror is")
    func leftoversRemoved() throws {
        let (m, dir) = mirror()
        let fm = FileManager.default
        try m.commit(files: ["a.md": Data("keeper".utf8)], message: "one", at: t0)
        func beside(_ suffix: String, holding file: String) throws -> URL {
            let url = URL(fileURLWithPath: dir.path + suffix)
            try fm.createDirectory(at: url.appendingPathComponent("objects/aa"), withIntermediateDirectories: true)
            try Data("LEFTOVER-TEXT".utf8).write(to: url.appendingPathComponent(file))
            return url
        }
        let ours = try [beside(".gitmirror-rebuild-\(UUID().uuidString)", holding: "objects/aa/x"), beside(".gitmirror-rebuild-\(UUID().uuidString)", holding: "HEAD")]
        // a person's own folders: 0.4.0 erased anything called Mirror.old or Mirror.new
        let theirs = try [beside(".old", holding: "notes.txt"), beside(".new", holding: "notes.txt"), beside(".gitmirror-rebuild-mine", holding: "HEAD")]
        let r = try m.commit(files: ["a.md": Data("keeper".utf8), "b.md": Data("another".utf8)], message: "two", at: t0.addingTimeInterval(100))
        #expect(!r.leftoversRemain)
        for url in ours { #expect(!fm.fileExists(atPath: url.path)) }
        for url in theirs { #expect(fm.fileExists(atPath: url.path), Comment(rawValue: "\(url.lastPathComponent) was removed")) }
        // our name, and something in it that no mirror holds: left alone, and said so
        let odd = try beside(".gitmirror-rebuild-\(UUID().uuidString)", holding: "novel.txt")
        #expect(try m.commit(files: ["a.md": Data("3".utf8)], message: "three", at: t0.addingTimeInterval(110)).leftoversRemain)
        #expect(fm.fileExists(atPath: odd.appendingPathComponent("novel.txt").path))
    }

    @Test("Every temporary file this package leaves when a commit is cut off is removed at the next commit, and nothing else is touched")
    func everyTempLeftoverIsRemoved() throws {
        let (m, dir) = mirror()
        let first = try m.commit(files: ["a.md": Data("keeper".utf8)], message: "one", at: t0).commit
        let fm = FileManager.default
        func uuid() -> String { UUID().uuidString }
        // what a cut-off commit leaves: the ref's temporary file (beside refs/, or in refs/heads as older versions wrote it), and HEAD's and config's
        let objectFolder = "objects/\(first.prefix(2))"
        let leftovers = ["main.tmp-\(uuid())", "HEAD.tmp-\(uuid())", "config.tmp-\(uuid())", "refs/heads/main.tmp-\(uuid())", "refs/heads/HEAD.tmp-\(uuid())", "\(objectFolder)/tmp_\(uuid())"]
        for name in leftovers { try Data().write(to: dir.appendingPathComponent(name)) }        // zero bytes: a kill in the middle of a write
        // what is not ours and must stay: names that only look similar, another branch, a tag, a folder with a temp-like name
        let others: [String: Data] = ["refs/heads/main.tmp-not-a-uuid": Data("\(first)\n".utf8), "refs/heads/xmain.tmp-\(uuid())": Data("\(first)\n".utf8), "refs/heads/feature": Data("\(first)\n".utf8),
                                      "refs/tags/v1": Data("\(first)\n".utf8), "refs/heads/feature.tmp-keep": Data("\(first)\n".utf8),
                                      "\(objectFolder)/tmp_not-a-uuid": Data("mine".utf8), "\(objectFolder)/xtmp_\(uuid())": Data("mine".utf8)]
        for (name, data) in others { try data.write(to: dir.appendingPathComponent(name)) }
        let before = CrashTests.git(dir, ["fsck", "--full", "--strict"])
        #expect(before.status != 0 && before.err.contains("tmp-"), "before the commit, git objects to the stray temporary refs in refs/heads: \(before.err.prefix(200))")
        #expect(CrashTests.git(dir, ["count-objects", "-v"]).out.contains(Data("garbage: 3".utf8)), "and calls the stray temporary object garbage, with the two look-alikes this test keeps")
        let reopened = GitMirror(directory: dir)           // a leftover can only have come from a process that is gone, so the objects' ones are swept when a mirror is opened
        try reopened.commit(files: ["a.md": Data("keeper, edited".utf8)], message: "two", at: t0.addingTimeInterval(10))
        for name in leftovers { #expect(!fm.fileExists(atPath: dir.appendingPathComponent(name).path), Comment(rawValue: "\(name) is still there")) }
        for (name, data) in others { #expect((try? Data(contentsOf: dir.appendingPathComponent(name))) == data, Comment(rawValue: "\(name) was touched")) }
        #expect(try git(dir, ["show", "HEAD:a.md"]) == "keeper, edited")
        try git(dir, ["fsck", "--full", "--strict"])
        #expect(CrashTests.git(dir, ["count-objects", "-v"]).out.contains(Data("garbage: 2".utf8)), "only the two look-alikes are left")
    }

    @Test("overwriteAndRemoveTree zeroes every file, then removes the tree, and does nothing for a missing one")
    func overwriteAndRemove() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("gm-tree-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("sub"), withIntermediateDirectories: true)
        let file = root.appendingPathComponent("sub/f.txt"); try Data("TOP-SECRET".utf8).write(to: file)
        let link = root.appendingPathComponent("hard.txt"); try FileManager.default.linkItem(at: file, to: link)
        let handle = try FileHandle(forReadingFrom: link)          // a second name for the same bytes: after zeroing, reading through it shows zeros
        GitMirror.overwriteAndRemoveTree(root)
        let after = try handle.readToEnd() ?? Data()
        #expect(!after.contains(Data("TOP-SECRET".utf8)))
        #expect(!FileManager.default.fileExists(atPath: root.path))
        GitMirror.overwriteAndRemoveTree(root.appendingPathComponent("nothing-here"))
    }

    // MARK: Files that need not be read (MirrorFile stamps)

    final class ReadCounter: @unchecked Sendable { var reads: [String] = []; let lock = NSLock(); func hit(_ p: String) { lock.lock(); reads.append(p); lock.unlock() } }

    func stamped(_ contents: [String: String], stamps: [String: String], counter: ReadCounter) -> [String: MirrorFile] {
        var out: [String: MirrorFile] = [:]
        for (path, text) in contents { out[path] = MirrorFile(stamp: stamps[path]) { counter.hit(path); return (Data(text.utf8), stamps[path]) } }
        return out
    }

    @Test("A file whose stamp has not changed is not read, and the repository is the one a plain commit makes")
    func unchangedStampIsNotRead() throws {
        let (m, dir) = mirror(), (plain, plainDir) = mirror()
        let counter = ReadCounter()
        var texts = ["sources/a.md": "alpha", "sources/b.md": "beta", "entries/c.md": "gamma"]
        var stamps = ["sources/a.md": "a1", "sources/b.md": "b1"]                 // entries/c.md has no stamp: always read
        try m.commit(files: stamped(texts, stamps: stamps, counter: counter), message: { _ in "one" }, at: t0)
        #expect(Set(counter.reads) == Set(texts.keys), "the first commit reads everything")
        counter.reads = []
        texts["entries/c.md"] = "gamma, edited"
        let r = try m.commit(files: stamped(texts, stamps: stamps, counter: counter), message: { _ in "two" }, at: t0.addingTimeInterval(10))
        #expect(r.committed)
        #expect(counter.reads == ["entries/c.md"], "only the unstamped file is read: \(counter.reads)")
        counter.reads = []
        texts["sources/b.md"] = "beta, cleaned up"; stamps["sources/b.md"] = "b2"           // a new stamp: read again
        try m.commit(files: stamped(texts, stamps: stamps, counter: counter), message: { _ in "three" }, at: t0.addingTimeInterval(20))
        #expect(Set(counter.reads) == ["entries/c.md", "sources/b.md"])
        // the same three commits made without stamps give the same commit ids and a clean repository
        let all = [["sources/a.md": "alpha", "sources/b.md": "beta", "entries/c.md": "gamma"], ["sources/a.md": "alpha", "sources/b.md": "beta", "entries/c.md": "gamma, edited"],
                   ["sources/a.md": "alpha", "sources/b.md": "beta, cleaned up", "entries/c.md": "gamma, edited"]]
        for (i, t) in all.enumerated() { try plain.commit(files: t.mapValues { Data($0.utf8) }, message: ["one", "two", "three"][i], at: t0.addingTimeInterval(Double(i) * 10)) }
        #expect(try git(dir, ["rev-parse", "HEAD"]) == git(plainDir, ["rev-parse", "HEAD"]))
        try git(dir, ["fsck", "--full", "--strict"])
        #expect(try git(dir, ["show", "HEAD:sources/b.md"]) == "beta, cleaned up")
    }

    @Test("A stamp is trusted only while the last commit still holds that blob and the object is on disk")
    func stampIsCheckedAgainstTheRepository() throws {
        let (m, dir) = mirror()
        let counter = ReadCounter()
        let texts = ["sources/a.md": "alpha", "x.md": "x"]
        let stamps = ["sources/a.md": "a1"]
        try m.commit(files: stamped(texts, stamps: stamps, counter: counter), message: { _ in "one" }, at: t0)
        // 1. someone else moves the branch (another writer of the same repository): the remembered blob is no longer what HEAD holds for a different file set
        counter.reads = []
        let other = GitMirror(directory: dir)
        try other.commit(files: ["sources/a.md": Data("changed behind our back".utf8), "x.md": Data("x".utf8)], message: "other", at: t0.addingTimeInterval(5))
        try m.commit(files: stamped(texts, stamps: stamps, counter: counter), message: { _ in "two" }, at: t0.addingTimeInterval(10))
        #expect(counter.reads.contains("sources/a.md"), "HEAD holds another blob for the path, so the stamp is not trusted")
        #expect(try git(dir, ["show", "HEAD:sources/a.md"]) == "alpha")
        // 2. the object file is gone from disk: it is written again rather than trusted
        counter.reads = []
        let blob = try git(dir, ["rev-parse", "HEAD:sources/a.md"]).trimmingCharacters(in: .whitespacesAndNewlines)
        try FileManager.default.removeItem(at: dir.appendingPathComponent("objects/\(blob.prefix(2))/\(blob.dropFirst(2))"))
        try m.commit(files: stamped(texts, stamps: stamps, counter: counter), message: { _ in "three" }, at: t0.addingTimeInterval(20))
        #expect(counter.reads.contains("sources/a.md"))
        try git(dir, ["fsck", "--full", "--strict"])
        #expect(try git(dir, ["show", "HEAD:sources/a.md"]) == "alpha")
    }

    @Test("erase reads every file whatever its stamp, and a file that cannot be read stops the commit instead of looking deleted")
    func rebuildAndReadFailure() throws {
        let (m, dir) = mirror()
        let counter = ReadCounter()
        var texts = ["sources/a.md": "alpha", "sources/gone.md": "SECRETWORDS-777"]
        var stamps = ["sources/a.md": "a1", "sources/gone.md": "g1"]
        try m.commit(files: stamped(texts, stamps: stamps, counter: counter), message: { _ in "one" }, at: t0)
        counter.reads = []
        texts["sources/gone.md"] = nil; stamps["sources/gone.md"] = nil
        try m.erase(keeping: stamped(texts, stamps: stamps, counter: counter), message: "purged", at: t0.addingTimeInterval(10))
        #expect(counter.reads == ["sources/a.md"], "a rebuild reads every file it keeps: \(counter.reads)")
        counter.reads = []
        try m.commit(files: stamped(texts, stamps: stamps, counter: counter).merging(["entries/new.md": MirrorFile(Data("n".utf8))]) { $1 }, message: { _ in "next" }, at: t0.addingTimeInterval(20))
        #expect(counter.reads.isEmpty, "after the rebuild the stamps were learned again")
        struct Unreadable: Error {}
        var failing = stamped(texts, stamps: ["sources/a.md": "a2"], counter: counter)
        failing["sources/a.md"] = MirrorFile(stamp: "a2") { throw Unreadable() }
        failing["entries/new.md"] = MirrorFile(Data("n".utf8))
        #expect(throws: Unreadable.self) { try m.commit(files: failing, message: { _ in "x" }, at: t0.addingTimeInterval(30)) }
        #expect(try git(dir, ["show", "HEAD:sources/a.md"]) == "alpha", "nothing was deleted by the failed commit")
        try git(dir, ["fsck", "--full", "--strict"])
    }

    @Test("The message callback is given the paths of the last commit, and nothing on the first")
    func messageSeesPreviousPaths() throws {
        let (m, dir) = mirror()
        var seen: [Set<String>] = []
        try m.commit(files: ["a.md": MirrorFile(Data("a".utf8))], message: { seen.append($0); return "first" }, at: t0)
        try m.commit(files: ["a.md": MirrorFile(Data("a".utf8)), "b.md": MirrorFile(Data("b".utf8))], message: { seen.append($0); return "second" }, at: t0.addingTimeInterval(1))
        #expect(seen == [[], ["a.md"]])
        #expect(try git(dir, ["log", "--format=%s"]) == "second\nfirst\n")
    }

    @Test("A stamp that was stale when the file was read is never remembered: the mirror remembers the stamp the read returned, so an edit that is reverted before the next commit is not missed")
    func aStampThatWasStaleWhenReadIsNeverRemembered() throws {
        let (m, dir) = mirror()
        // The listing says "text A" (stamp A). Before the file is read the source is edited to B, and the read says so: bytes B, stamp B.
        let raced = MirrorFile(stamp: "A") { (Data("text B".utf8), "B") }
        try m.commit(files: ["sources/s.md": raced, "keep.md": MirrorFile(Data("k".utf8))], message: { _ in "one" }, at: t0)
        #expect(try git(dir, ["show", "HEAD:sources/s.md"]) == "text B")
        // Then the edit is reverted: the next listing says stamp A again. The mirror holds B, so A must be read.
        let counter = ReadCounter()
        let reverted = MirrorFile(stamp: "A") { counter.hit("sources/s.md"); return (Data("text A".utf8), "A") }
        try m.commit(files: ["sources/s.md": reverted, "keep.md": MirrorFile(Data("k".utf8))], message: { _ in "two" }, at: t0.addingTimeInterval(10))
        #expect(counter.reads == ["sources/s.md"], "the stamp A was never of the bytes the mirror holds, so it must not match")
        #expect(try git(dir, ["show", "HEAD:sources/s.md"]) == "text A", "the mirror kept the stale blob under a matching stamp")
        // And a file whose read returns no stamp is never remembered, so it is read at every commit even though it is listed with a stamp.
        counter.reads = []
        let unremembered = MirrorFile(stamp: "N") { counter.hit("sources/n.md"); return (Data("text N".utf8), nil) }
        try m.commit(files: ["sources/s.md": reverted, "keep.md": MirrorFile(Data("k".utf8)), "sources/n.md": unremembered], message: { _ in "three" }, at: t0.addingTimeInterval(20))
        try m.commit(files: ["sources/s.md": reverted, "keep.md": MirrorFile(Data("k".utf8)), "sources/n.md": unremembered], message: { _ in "four" }, at: t0.addingTimeInterval(30))
        #expect(counter.reads == ["sources/n.md", "sources/n.md"], "\(counter.reads)")
        try git(dir, ["fsck", "--full", "--strict"])
    }

    @Test("The same, through a rebuild: what a rebuild remembers is the stamp the read returned")
    func aStampThatWasStaleWhenReadIsNotRememberedAfterARebuild() throws {
        let (m, dir) = mirror()
        try m.commit(files: ["sources/s.md": MirrorFile(Data("text A".utf8)), "gone.md": MirrorFile(Data("x".utf8))], message: { _ in "one" }, at: t0)
        let raced = MirrorFile(stamp: "A") { (Data("text B".utf8), "B") }
        try m.erase(keeping: ["sources/s.md": raced], message: "purged", at: t0.addingTimeInterval(10))
        let counter = ReadCounter()
        try m.commit(files: ["sources/s.md": MirrorFile(stamp: "A") { counter.hit("s"); return (Data("text A".utf8), "A") }], message: { _ in "two" }, at: t0.addingTimeInterval(20))
        #expect(counter.reads == ["s"])
        #expect(try git(dir, ["show", "HEAD:sources/s.md"]) == "text A")
    }
}
#endif
