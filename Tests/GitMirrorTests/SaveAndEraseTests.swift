// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

#if !os(iOS)      // needs git or a second process; PortableTests runs on an iPhone too
import Foundation
import Testing
@testable import GitMirror

/// What reviews of 0.4.0 found, and what 0.5.0 promises instead: a save never erases anything, an erase leaves nothing, the folder has to be
/// the mirror's own, and a damaged or unusual repository is reported or repaired, never mistaken for an empty one. Judged by the developer tools' real `git`.
@Suite("Saving and erasing")
struct SaveAndEraseTests {
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    let fm = FileManager.default
    func d(_ s: String) -> Data { Data(s.utf8) }

    func mirror(_ name: String = "Mirror") -> (GitMirror, URL) {
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("gm-save-\(UUID().uuidString)")
        try? fm.createDirectory(at: root, withIntermediateDirectories: true)
        let dir = root.appendingPathComponent(name)
        return (GitMirror(directory: dir), dir)
    }
    @discardableResult
    func git(_ dir: URL, _ args: [String]) throws -> String {
        let r = CrashTests.git(dir, args)
        guard r.status == 0 else { throw GitGCTests.Failure("git \(args.joined(separator: " ")): \(r.err)") }
        return String(decoding: r.out, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    func fsck(_ dir: URL) throws { try git(dir, ["fsck", "--full", "--strict"]) }
    func objectFile(_ dir: URL, _ id: String) -> URL { dir.appendingPathComponent("objects/\(id.prefix(2))/\(id.dropFirst(2))") }
    func overwrite(_ url: URL, with data: Data) throws { chmod(url.path, 0o644); try data.write(to: url) }
    /// Every file under the mirror's parent folder that holds the text, raw or deflated.
    func holding(_ text: String, _ dir: URL) -> [String] { CrashTests.filesHolding(text, under: dir.deletingLastPathComponent()) }
    struct Boom: Error {}

    // MARK: A save that does not finish

    @Test("A save that throws takes its text with it: nothing it wrote is left on disk")
    func aFailedSaveLeavesNothing() throws {
        let (m, dir) = mirror()
        try m.commit(files: ["a.md": d("a")], message: "1", at: t0)
        var files: [String: MirrorFile] = ["a.md": MirrorFile(d("a")), "unreadable.md": MirrorFile(stamp: nil) { throw Boom() }]
        for i in 0..<20 { files["secret\(i).md"] = MirrorFile(d("SECRET-THROW \(i)")) }          // a dictionary has no order: some are written before the unreadable one
        for _ in 0..<5 { #expect(throws: Boom.self) { try m.commit(files: files, message: { _ in "2" }, at: t0 + 1) } }
        #expect(holding("SECRET-THROW", dir).isEmpty)
        #expect(try git(dir, ["count-objects", "-v"]).contains("garbage: 0"))
        #expect(try git(dir, ["count-objects"]).hasPrefix("3 objects"))
        let r = try m.commit(files: ["a.md": d("a")], message: "3", at: t0 + 2)
        #expect(!r.committed && !r.leftoversRemain)
        try fsck(dir)
    }

    @Test("A save cut off after its objects have their names is undone by the next one, also in the same process")
    func aCutOffSaveIsUndone() throws {
        let (m, dir) = mirror()
        try m.commit(files: ["a.md": d("a")], message: "1", at: t0)
        for next in [m, GitMirror(directory: dir)] {
            m.simulateCrashBeforeRef = true
            #expect(throws: GitMirror.SimulatedCrash.self) { try m.commit(files: ["a.md": d("a"), "secret.md": d("SECRET-ORPHAN")], message: "2", at: t0 + 1) }
            m.simulateCrashBeforeRef = false
            #expect(!holding("SECRET-ORPHAN", dir).isEmpty, "the cut-off save's text is there until the next save")
            #expect(try !next.commit(files: ["a.md": d("a")], message: "3", at: t0 + 2).leftoversRemain)
            #expect(holding("SECRET-ORPHAN", dir).isEmpty)
            #expect(!fm.fileExists(atPath: next.journalURL.path))
        }
        // the text that was cut off can be saved after all
        try m.commit(files: ["a.md": d("a"), "secret.md": d("SECRET-ORPHAN")], message: "4", at: t0 + 3)
        #expect(try m.data("secret.md") == d("SECRET-ORPHAN"))
        try fsck(dir)
    }

    @Test("If something else has committed since a save was cut off, its objects may be in use: they stay, and the save says so")
    func aCutOffSaveIsNotUndoneOnceSomeoneElseCommitted() throws {
        let (m, dir) = mirror()
        try m.commit(files: ["a.md": d("a")], message: "1", at: t0)
        m.simulateCrashBeforeRef = true
        #expect(throws: GitMirror.SimulatedCrash.self) { try m.commit(files: ["a.md": d("a"), "b.md": d("used by the other commit")], message: "2", at: t0 + 1) }
        m.simulateCrashBeforeRef = false
        let journal = try String(contentsOf: m.journalURL, encoding: .utf8).split(separator: "\n")
        let cutOff = String(try #require(journal.first { $0.hasPrefix("commit ") }).dropFirst(7))
        let tree = try git(dir, ["rev-parse", "\(cutOff)^{tree}"])
        let other = try git(dir, ["-c", "user.name=O", "-c", "user.email=o@example.invalid", "commit-tree", tree, "-p", "main", "-m", "by hand"])
        try git(dir, ["update-ref", "refs/heads/main", other])
        let r = try m.commit(files: ["a.md": d("a2"), "b.md": d("used by the other commit")], message: "3", at: t0 + 2)
        #expect(r.committed && r.leftoversRemain)
        #expect(!fm.fileExists(atPath: m.journalURL.path))
        try fsck(dir)
        #expect(try m.history().map(\.message) == ["3", "by hand", "1"])
        #expect(try !m.commit(files: ["a.md": d("a3")], message: "4", at: t0 + 3).leftoversRemain)
    }

    // MARK: The folder

    @Test("A folder that holds anything but a mirror is refused by commit and by erase, and nothing in it changes")
    func someoneElsesFolder() throws {
        func check(_ label: String, found: String?, _ prepare: (URL) throws -> Void) throws {
            let (m, dir) = mirror()
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try prepare(dir)
            let before = try fm.subpathsOfDirectory(atPath: dir.path).sorted()
            func refused(_ body: () throws -> Void) {
                do { try body(); Issue.record("\(label): not refused") }
                catch let MirrorError.notAMirror(name) { if let found { #expect(name == found, Comment(rawValue: label)) } }
                catch { Issue.record("\(label): \(error)") }
            }
            refused { try m.commit(files: ["a.md": d("a")], message: "1", at: t0) }
            refused { try m.erase(keeping: ["a.md": d("a")], message: "1", at: t0) }
            #expect(try fm.subpathsOfDirectory(atPath: dir.path).sorted() == before, Comment(rawValue: label))
            #expect(GitMirror.rebuildFolders(beside: dir).isEmpty)
        }
        try check("a folder of documents", found: "my-novel.txt") { try d("mine").write(to: $0.appendingPathComponent("my-novel.txt")) }
        try check("a hidden file", found: ".env") { try d("mine").write(to: $0.appendingPathComponent(".env")) }
        try check("a file that happens to be called config", found: "config") { try d("mine").write(to: $0.appendingPathComponent("config")) }
        try check("a project with a repository", found: ".git") { _ = CrashTests.git($0, ["init", "-q", $0.path]); try fm.createDirectory(at: $0.appendingPathComponent(".git"), withIntermediateDirectories: true) }
        try check("someone's own bare repository", found: nil) { try git($0, ["init", "-q", "--bare", $0.path]) }
        try check("a file put into a mirror", found: "notes.txt") { try GitMirror(directory: $0).commit(files: ["a.md": d("a")], message: "0", at: t0); try d("mine").write(to: $0.appendingPathComponent("notes.txt")) }
    }

    @Test("What git and the Finder leave in a mirror does not make it someone else's; an empty folder is fine")
    func whatGitLeavesIsFine() throws {
        let (m, dir) = mirror()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        try d("").write(to: dir.appendingPathComponent(".DS_Store"))
        let first = try m.commit(files: ["a.md": d("a")], message: "1", at: t0).commit
        for name in ["info", "logs", "worktrees"] { try fm.createDirectory(at: dir.appendingPathComponent(name), withIntermediateDirectories: true) }
        for name in ["ORIG_HEAD", "FETCH_HEAD", "gc.log"] { try d("\(first)\n").write(to: dir.appendingPathComponent(name)) }
        #expect(try m.commit(files: ["a.md": d("b")], message: "2", at: t0 + 1).committed)
        #expect(try m.erase(keeping: ["a.md": d("b")], message: "3", at: t0 + 2).oldCopyIsGone)
        try fsck(dir)
    }

    @Test("A mirror behind a symbolic link: the link stays, and erase empties the real folder")
    func symbolicLink() throws {
        let (_, link) = mirror("Link")
        let real = link.deletingLastPathComponent().appendingPathComponent("Real/Mirror")
        try fm.createDirectory(at: real, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: link, withDestinationURL: real)
        let m = GitMirror(directory: link)
        try m.commit(files: ["a.md": d("a"), "s.md": d("SECRET-LINK")], message: "1", at: t0)
        #expect(try m.erase(keeping: ["a.md": d("a")], message: "2", at: t0 + 1).oldCopyIsGone)
        #expect(try fm.destinationOfSymbolicLink(atPath: link.path) == real.path)
        #expect(holding("SECRET-LINK", link).isEmpty)
        #expect(GitMirror.rebuildFolders(beside: real).isEmpty)
        #expect(try m.paths() == ["a.md"])
        try fsck(real)
    }

    // MARK: A repository that is not as this package left it

    @Test("A ref that is there and cannot be read, or holds something else, stops the save; the history is not orphaned")
    func unreadableRef() throws {
        let (m, dir) = mirror()
        try m.commit(files: ["a.md": d("one")], message: "1", at: t0)
        let second = try m.commit(files: ["a.md": d("two")], message: "2", at: t0 + 1).commit
        let ref = dir.appendingPathComponent("refs/heads/main")
        chmod(ref.path, 0)
        #expect(throws: MirrorError.damaged(object: "refs/heads/main")) { try m.commit(files: ["a.md": d("three")], message: "3", at: t0 + 2) }
        #expect(throws: MirrorError.damaged(object: "refs/heads/main")) { try m.history() }
        chmod(ref.path, 0o644)
        try d("").write(to: ref)
        #expect(throws: MirrorError.damaged(object: "refs/heads/main")) { try m.commit(files: ["a.md": d("three")], message: "3", at: t0 + 2) }
        try d("\(second)\n").write(to: ref)
        try m.commit(files: ["a.md": d("three")], message: "3", at: t0 + 2)
        #expect(try git(dir, ["rev-list", "--count", "main"]) == "3")
    }

    @Test("A branch someone renamed is named in the error, and no second history is started")
    func renamedBranch() throws {
        let (m, dir) = mirror()
        try m.commit(files: ["a.md": d("one")], message: "1", at: t0)
        try git(dir, ["branch", "-m", "main", "trunk"])
        #expect(throws: MirrorError.noMainBranch(found: "trunk")) { try m.commit(files: ["a.md": d("two")], message: "2", at: t0 + 1) }
        #expect(throws: MirrorError.noMainBranch(found: "trunk")) { try m.head() }
        #expect(!fm.fileExists(atPath: dir.appendingPathComponent("refs/heads/main").path))
        try git(dir, ["branch", "-m", "trunk", "main"])
        try m.commit(files: ["a.md": d("two")], message: "2", at: t0 + 1)
        #expect(try m.history().count == 2)
    }

    @Test("A damaged copy of a file the app still has is written again by the next save, even if nothing changed", arguments: [Data(), Data(repeating: 0, count: 40)])
    func damagedFileIsRepaired(bytes: Data) throws {
        for changed in [true, false] {
            let (m, dir) = mirror()
            try m.commit(files: ["a.md": d("the only copy"), "b.md": d("b")], message: "1", at: t0)
            let blob = try #require(try m.blobsInHead()["a.md"])
            try overwrite(objectFile(dir, blob), with: bytes)
            let relaunched = GitMirror(directory: dir)
            #expect(throws: MirrorError.damaged(object: blob)) { try relaunched.data("a.md") }
            let r = try relaunched.commit(files: ["a.md": d("the only copy"), "b.md": d(changed ? "b2" : "b")], message: "2", at: t0 + 1)
            #expect(r.committed == changed)
            #expect(try relaunched.data("a.md") == d("the only copy"))
            try fsck(dir)
        }
    }

    @Test("A repair is not undone with the save it was part of")
    func repairSurvivesACutOffSave() throws {
        let (m, dir) = mirror()
        let first = try m.commit(files: ["a.md": d("the only copy")], message: "1", at: t0).commit
        try overwrite(objectFile(dir, try #require(try m.blobsInHead()["a.md"])), with: Data())
        let relaunched = GitMirror(directory: dir)
        relaunched.simulateCrashBeforeRef = true
        #expect(throws: GitMirror.SimulatedCrash.self) { try relaunched.commit(files: ["a.md": d("the only copy"), "b.md": d("b")], message: "2", at: t0 + 1) }
        // the next save no longer has the file, so only the repair can have kept the first commit whole
        let next = GitMirror(directory: dir)
        try next.commit(files: ["c.md": d("c")], message: "3", at: t0 + 2)
        #expect(try next.data("a.md", at: first) == d("the only copy"))
        try fsck(dir)
    }

    // MARK: Erasing

    @Test("erase works where commit cannot: on a damaged mirror, a packed one, one with no main branch, and one that is not there yet")
    func eraseNeverReadsTheOldCopy() throws {
        func check(_ label: String, _ break_: (GitMirror, URL) throws -> Void) throws {
            let (m, dir) = mirror()
            try m.commit(files: ["a.md": d("a"), "s.md": d("SECRET-ERASE")], message: "1", at: t0)
            try break_(m, dir)
            let r = try GitMirror(directory: dir).erase(keeping: ["a.md": d("a")], message: "2", at: t0 + 1)
            #expect(r.oldCopyIsGone, Comment(rawValue: label))
            #expect(holding("SECRET-ERASE", dir).isEmpty, Comment(rawValue: label))
            #expect(try git(dir, ["log", "--format=%H %s"]) == "\(r.commit) 2", Comment(rawValue: label))
            try fsck(dir)
        }
        try check("damaged tree") { m, dir in try overwrite(objectFile(dir, try m.treeOf(commit: try #require(try m.head()).id)), with: Data()) }
        try check("every file zeroed, as a power cut in the middle of an erase could leave it") { m, dir in
            for name in try fm.subpathsOfDirectory(atPath: dir.path) {
                let url = dir.appendingPathComponent(name)
                if let size = (try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])), size.isRegularFile == true { try overwrite(url, with: Data(count: size.fileSize ?? 0)) }
            }
            #expect(throws: MirrorError.damaged(object: "refs/heads/main")) { try GitMirror(directory: dir).commit(files: ["a.md": d("a")], message: "x", at: t0) }
        }
        try check("packed") { _, dir in try git(dir, ["gc", "--quiet"]) }
        try check("no main branch") { _, dir in try git(dir, ["branch", "-m", "main", "trunk"]) }
        try check("cut-off save") { m, _ in m.simulateCrashBeforeRef = true; #expect(throws: GitMirror.SimulatedCrash.self) { try m.commit(files: ["s2.md": d("SECRET-ERASE 2")], message: "x", at: t0) } }
        try check("no mirror") { _, dir in try fm.removeItem(at: dir) }
    }

    @Test("erase overwrites write-protected files too: git's own objects, and folders nobody may write to")
    func eraseOverwritesWriteProtectedFiles() throws {
        let (m, dir) = mirror()
        try m.commit(files: ["a.md": d("a"), "s.md": d("SECRET-READONLY")], message: "1", at: t0)
        let object = objectFile(dir, try #require(try m.blobsInHead()["s.md"]))
        chmod(object.path, 0o444); chmod(object.deletingLastPathComponent().path, 0o555)
        let second = dir.deletingLastPathComponent().appendingPathComponent("second-name")          // a second name for the same bytes shows whether they were overwritten
        #expect(link(object.path, second.path) == 0)
        #expect(try m.erase(keeping: ["a.md": d("a")], message: "2", at: t0 + 1).oldCopyIsGone)
        #expect(try Data(contentsOf: second).allSatisfy { $0 == 0 })
        #expect(GitMirror.rebuildFolders(beside: dir).isEmpty)
    }

    @Test("erase with nothing to keep is refused unless the app says it means it")
    func nothingToKeep() throws {
        let (m, dir) = mirror()
        let first = try m.commit(files: ["a.md": d("a")], message: "1", at: t0).commit
        #expect(throws: MirrorError.nothingToKeep) { try m.erase(keeping: [String: Data](), message: "2", at: t0 + 1) }
        #expect(try m.head()?.id == first)
        #expect(try m.erase(keeping: [String: Data](), message: "3", at: t0 + 2, evenIfEmpty: true).oldCopyIsGone)
        #expect(try m.paths().isEmpty && m.history().map(\.message) == ["3"])
        try fsck(dir)
        try m.commit(files: ["b.md": d("b")], message: "4", at: t0 + 3)
        #expect(try m.paths() == ["b.md"])
        try fsck(dir)
    }

    @Test("An erase that fails changes nothing and leaves nothing beside the mirror")
    func failedErase() throws {
        let (m, dir) = mirror()
        let first = try m.commit(files: ["a.md": d("a"), "b.md": d("b")], message: "1", at: t0).commit
        #expect(throws: Boom.self) { try m.erase(keeping: ["a.md": MirrorFile(d("a")), "b.md": MirrorFile(stamp: nil) { throw Boom() }], message: "2", at: t0 + 1) }
        #expect(throws: MirrorError.invalidMessage) { try m.erase(keeping: ["a.md": d("a")], message: "a\0b", at: t0 + 1) }
        #expect(try m.head()?.id == first)
        #expect(GitMirror.rebuildFolders(beside: dir).isEmpty)
        try fsck(dir)
    }

    @Test("newObjects is what git counts, and the commit after an erase reads no file whose stamp is the same")
    func eraseCountsAndStamps() throws {
        let (m, dir) = mirror()
        try m.commit(files: ["a.md": d("a")], message: "1", at: t0)
        let r = try m.erase(keeping: ["x/a.md": d("same"), "x/b.md": d("same"), "y/c.md": d("c")], message: "2", at: t0 + 1)
        #expect(try git(dir, ["count-objects"]).hasPrefix("\(r.newObjects) objects"))
        let counter = GitMirrorTests.ReadCounter()
        let file = MirrorFile(stamp: "s") { counter.hit("z.md"); return (Data("z".utf8), "s") }
        try m.erase(keeping: ["z.md": file], message: "3", at: t0 + 2)
        #expect(counter.reads.count == 1)
        try m.commit(files: ["z.md": file, "q.md": MirrorFile(d("q"))], message: { _ in "4" }, at: t0 + 3)
        #expect(counter.reads.count == 1)
    }

    // MARK: What git accepts

    @Test("Names git would refuse are refused before anything is written; names that only look odd are saved and can be cloned")
    func namesGitRefuses() throws {
        for path in [".GIT/config", "notes/.Git/hooks/x", "git~1/x", ".git /x", ".git./x", ".g\u{200C}it/x", ".git::$INDEX_ALLOCATION/x", "../\u{301}x", "a//b", "/a", "a/", "", "a/./b", "nul\0.md"] {
            let (m, dir) = mirror()
            #expect(throws: MirrorError.unsafePath(path)) { try m.commit(files: [path: d("x")], message: "m", at: t0) }
            #expect(throws: MirrorError.unsafePath(path)) { try m.erase(keeping: [path: d("x")], message: "m", at: t0) }
            #expect(!fm.fileExists(atPath: dir.path))
        }
        let (m, dir) = mirror()
        let odd = ["notes/\u{301}tude.md", "notes/\u{FE0F}star.md", "notes/.gitignore", "git~10", ".github/x.md", "..a", "a..", "\u{200D}/x"]
        try m.commit(files: Dictionary(uniqueKeysWithValues: odd.map { ($0, d($0)) }), message: "m", at: t0)
        try fsck(dir)
        #expect(try m.paths() == Set(odd))
        for path in odd { #expect(try m.data(path) == d(path)) }
        try git(dir, ["clone", "-q", dir.path, dir.deletingLastPathComponent().path + "/clone"])
    }

    @Test("Any message without a NUL reads back as it was written", arguments: ["hello", "\u{301}hello", "\u{FE0F}hello", "\u{200D}hello", "hello\r", "", "\nhello", "a\n\nb\n"])
    func messages(message: String) throws {
        let (_, dir) = mirror()
        let m = GitMirror(directory: dir, authorName: "\u{301}Zoe", authorEmail: "z@example.invalid")
        try m.commit(files: ["a.md": d("a")], message: message, at: t0)
        try fsck(dir)
        let head = try #require(try m.head())
        #expect(Array(head.message.utf8) == Array(message.utf8) && Array(head.author.name.utf8) == Array("\u{301}Zoe".utf8))
    }

    @Test("A message with a NUL is refused, and the text of that save is not left behind")
    func messageWithNUL() throws {
        let (m, dir) = mirror()
        try m.commit(files: ["a.md": d("a")], message: "1", at: t0)
        #expect(throws: MirrorError.invalidMessage) { try m.commit(files: ["a.md": d("SECRET-NUL")], message: "a\0b", at: t0 + 1) }
        #expect(try m.history().count == 1)
        #expect(holding("SECRET-NUL", dir).isEmpty)
    }

    @Test("A file the package could not read back is refused by name; anything smaller is read back")
    func largeFiles() throws {
        let (m, dir) = mirror()
        #expect(throws: MirrorError.fileTooLarge("huge.bin")) { try m.commit(files: ["huge.bin": MirrorFile(stamp: nil) { (Data(count: GitMirror.largestObject), nil) }], message: { _ in "1" }, at: t0) }
        #expect(try m.head() == nil)
        try fsck(dir)
        let zeros = Data(count: 200 << 20)                         // 0.4.0 stopped at 128 MB
        #expect(GitMirror.inflate(try GitMirror.deflate(zeros))?.count == zeros.count)
    }

    // MARK: Two at a time

    @Test("The closures of a save may read the mirror and see the last finished save; a save inside a save is refused")
    func insideASave() throws {
        let (m, _) = mirror()
        try m.commit(files: ["a.md": d("one")], message: "1", at: t0)
        let read = MirrorFile(stamp: nil) { (try m.data("a.md")! + Data(" and two".utf8), nil) }
        try m.commit(files: ["a.md": read], message: { "\($0.count) file, \((try? m.history().count) ?? -1) save" }, at: t0 + 1)
        #expect(try m.head()?.message == "1 file, 1 save")
        #expect(try m.data("a.md") == d("one and two"))
        let nested = MirrorFile(stamp: nil) { try m.commit(files: [:], message: "x", at: Date(timeIntervalSince1970: 1)); return (Data(), nil) }
        #expect(throws: MirrorError.nestedSave) { try m.commit(files: ["a.md": nested], message: { _ in "3" }, at: t0 + 2) }
        #expect(throws: MirrorError.nestedSave) { try m.erase(keeping: ["a.md": nested], message: "3", at: t0 + 2) }
        #expect(try m.history().count == 2)
        try m.commit(files: ["a.md": d("three")], message: "3", at: t0 + 2)
    }

    @Test("While another process is saving, a save says busy and changes nothing; when it has finished, or was killed, the next one works")
    func anotherProcess() throws {
        let (m, dir) = mirror()
        try m.commit(files: ["a.md": d("one")], message: "1", at: t0)
        let files = dir.deletingLastPathComponent().appendingPathComponent("files")
        try CrashTests.write(["a.md": d("from the other process")], to: files)
        for mode in ["commit", "erase"] {
            for killed in [true, false] {
                let before = try m.head()
                let p = Process(); p.executableURL = try CrashTests.helperURL()
                p.arguments = [mode, dir.path, files.path, "other", "1800000100", "-3"]
                let out = Pipe(), inp = Pipe(); p.standardOutput = out; p.standardInput = inp
                try p.run()
                var text = ""
                while !text.contains("BLOCKED\n") { let bytes = out.fileHandleForReading.availableData; if bytes.isEmpty { break }; text += String(decoding: bytes, as: UTF8.self) }
                #expect(throws: MirrorError.busy) { try m.commit(files: ["a.md": d("two")], message: "2", at: t0 + 1) }
                #expect(throws: MirrorError.busy) { try m.erase(keeping: ["a.md": d("two")], message: "2", at: t0 + 1) }
                #expect(try m.head() == before, "reading does not wait")
                if killed { kill(p.processIdentifier, SIGKILL) } else { inp.fileHandleForWriting.write(Data("\n".utf8)) }
                p.waitUntilExit()
                if !killed { #expect(try m.data("a.md") == d("from the other process")) }
            }
        }
        #expect(try m.commit(files: ["a.md": d("two")], message: "2", at: t0 + 200).committed)
        try fsck(dir)
    }

    @Test("Reading from other threads while the mirror is saved and erased always sees one whole save")
    func readersDuringSaves() throws {
        let (m, dir) = mirror()
        func set(_ i: Int) -> [String: Data] { Dictionary(uniqueKeysWithValues: (0..<20).map { ("d\($0 % 4)/f\($0).md", d("v\(i) \($0)")) }) }
        try m.commit(files: set(0), message: "0", at: t0)
        final class Shared: @unchecked Sendable {
            let lock = NSLock(); var done = false, reads = 0, problems: [String] = []      // reads: finished while saves were running
            func with<T>(_ body: (Shared) -> T) -> T { lock.lock(); defer { lock.unlock() }; return body(self) }
        }
        let shared = Shared(), started = DispatchSemaphore(value: 0), group = DispatchGroup()
        for _ in 0..<2 {
            group.enter()
            // Threads of their own: on a busy machine a shared queue may not start them until the saves are over.
            Thread.detachNewThread {
                started.signal()
                while !shared.with({ $0.done }) {
                    do {
                        let count = try m.paths().count, text = try m.data("d0/f0.md")
                        shared.with { $0.reads += 1; if count != 20 || text == nil { $0.problems.append("\(count) files") } }
                    } catch { shared.with { $0.problems.append("\(error)") } }
                }
                group.leave()
            }
        }
        started.wait(); started.wait()
        var i = 0
        do {
            while i < 30 || (i < 300 && shared.with({ $0.reads < 20 })) {
                i += 1
                if i % 2 == 0 { try m.erase(keeping: set(i), message: "\(i)", at: t0 + Double(i)) } else { try m.commit(files: set(i), message: "\(i)", at: t0 + Double(i)) }
            }
        } catch { shared.with { $0.problems.append("save \(i): \(error)") } }
        shared.with { $0.done = true }
        group.wait()
        #expect(shared.problems.isEmpty, "\(shared.problems.prefix(3))")
        #expect(shared.reads >= 20, "\(shared.reads) reads during \(i) saves")
        try fsck(dir)
    }

    // MARK: Reading

    @Test("head and versions(of:): the newest save, and the saves in which one file changed")
    func headAndVersions() throws {
        let (m, _) = mirror()
        #expect(try m.head() == nil && m.versions(of: "a.md").isEmpty && m.paths().isEmpty && m.data("a.md") == nil)
        let saves: [[String: Data]] = [["a.md": d("1")], ["a.md": d("1"), "d/b.md": d("b")], ["a.md": d("2"), "d/b.md": d("b")], ["d/b.md": d("b")], ["a.md": d("2"), "d/b.md": d("b2")]]
        for (i, files) in saves.enumerated() { try m.commit(files: files, message: "\(i)", at: t0 + Double(i)) }
        #expect(try m.head()?.message == "4")
        #expect(try m.versions(of: "a.md").map(\.message) == ["4", "2", "0"], "save 3 only removed it, so it is not one of its versions")
        #expect(try m.versions(of: "a.md", limit: 2).map(\.message) == ["4", "2"])
        #expect(try m.versions(of: "a.md", limit: 0).isEmpty)
        #expect(try m.versions(of: "d/b.md").map(\.message) == ["4", "1"])
        #expect(try m.versions(of: "d").isEmpty && m.versions(of: "nothing.md").isEmpty)
        #expect(try m.data("d") == nil)
        #expect(try m.versions(of: "a.md").map { try m.data("a.md", at: $0.id) } == [d("2"), d("2"), d("1")])
    }

    @Test("Every error has words a person can read, the same in both places")
    func errorWords() {
        let all: [MirrorError] = [.unsafePath("p"), .pathClash("p"), .fileTooLarge("p"), .invalidAuthor, .invalidDate, .invalidMessage, .nothingToKeep, .notAMirror(found: "p"), .busy, .nestedSave,
                                  .noSuchCommit("p"), .noMainBranch(found: "p"), .packed, .damaged(object: "p")]
        for error in all { #expect((error as any Error).localizedDescription == error.description && error.description.hasSuffix(".")) }
        #expect(Set(all.map(\.description)).count == all.count)
    }
}
#endif
