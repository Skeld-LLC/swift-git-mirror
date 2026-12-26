// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

#if !os(iOS)      // needs git or a second process; PortableTests runs on an iPhone too
import Foundation
import Testing
@testable import GitMirror

/// Four faults found in a review of 0.2.0 (each reproduced with real git before it was fixed). Each test failed on 0.2.0.
@Suite("Faults found in 0.2.0")
struct FaultTests {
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

    func mirror(name: String = "Test App", email: String = "app@example.invalid") -> (GitMirror, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("gm-\(UUID().uuidString)")
        let dir = root.appendingPathComponent("Mirror")
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return (GitMirror(directory: dir, authorName: name, authorEmail: email), dir)
    }
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    func count(_ dir: URL) throws -> String { try git(dir, ["rev-list", "--count", "main"]).trimmingCharacters(in: .whitespacesAndNewlines) }

    // MARK: git gc

    @Test("After `git gc`, the next commit refuses to write instead of starting a new history and orphaning the old one")
    func gcDoesNotLoseHistory() throws {
        let (m, dir) = mirror()
        try m.commit(files: ["a.md": Data("one".utf8)], message: "one", at: t0)
        try m.commit(files: ["a.md": Data("two".utf8)], message: "two", at: t0.addingTimeInterval(10))
        try git(dir, ["gc", "--quiet"])                    // packs the objects and moves refs/heads/main into packed-refs
        #expect(throws: MirrorError.packed) { try m.commit(files: ["a.md": Data("three".utf8)], message: "three", at: t0.addingTimeInterval(20)) }
        #expect(try count(dir) == "2", "both commits are still reachable from main")
        try git(dir, ["fsck", "--full", "--strict"])
        #expect(throws: MirrorError.packed) { try GitMirror(directory: dir, authorName: "A", authorEmail: "a@example.invalid").head() }
    }

    /// The recovery the README gives, word for word. Keep the two in step.
    static let unpackScript = """
    (
    set -e
    cd "$1"
    id=$(git --git-dir . rev-parse main)
    mkdir ../packs-moved-aside
    mv objects/pack/* ../packs-moved-aside/
    for p in ../packs-moved-aside/*.pack; do git --git-dir . unpack-objects -q < "$p"; done
    printf '%s\\n' "$id" > refs/heads/main
    rm -f packed-refs
    git --git-dir . fsck --strict
    rm -rf ../packs-moved-aside
    )
    """

    @Test("After the README's unpack steps, the mirror carries on from the same history")
    func unpackRecovers() throws {
        let (m, dir) = mirror()
        try m.commit(files: ["a.md": Data("one".utf8)], message: "one", at: t0)
        try m.commit(files: ["a.md": Data("two".utf8)], message: "two", at: t0.addingTimeInterval(10))
        try git(dir, ["gc", "--quiet"])
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/bin/sh"); p.arguments = ["-c", Self.unpackScript, "sh", dir.path]
        var env = ProcessInfo.processInfo.environment; env["GIT_CONFIG_NOSYSTEM"] = "1"; env["HOME"] = NSTemporaryDirectory(); p.environment = env
        try p.run(); p.waitUntilExit()
        #expect(p.terminationStatus == 0)
        let r = try m.commit(files: ["a.md": Data("three".utf8)], message: "three", at: t0.addingTimeInterval(20))
        #expect(r.committed)
        #expect(try count(dir) == "3")
        try git(dir, ["fsck", "--full", "--strict"])
    }

    @Test("Objects packed but the ref left loose (`git repack -a -d`) is refused the same way")
    func repackIsRefused() throws {
        let (m, dir) = mirror()
        try m.commit(files: ["a.md": Data("one".utf8)], message: "one", at: t0)
        try git(dir, ["repack", "-a", "-d", "-q"])
        #expect(throws: MirrorError.packed) { try m.commit(files: ["a.md": Data("two".utf8)], message: "two", at: t0.addingTimeInterval(10)) }
        #expect(try count(dir) == "1")
    }

    @Test("A new mirror turns off git's automatic gc, and an old mirror's config is brought up to date")
    func autoGCIsOff() throws {
        let (m, dir) = mirror()
        try m.commit(files: ["a.md": Data("one".utf8)], message: "one", at: t0)
        #expect(try git(dir, ["config", "gc.auto"]).trimmingCharacters(in: .whitespacesAndNewlines) == "0")
        // the config 0.2.0 wrote, byte for byte
        try Data("[core]\n\trepositoryformatversion = 0\n\tfilemode = false\n\tbare = true\n".utf8).write(to: dir.appendingPathComponent("config"))
        try GitMirror(directory: dir, authorName: "A", authorEmail: "a@example.invalid").commit(files: ["a.md": Data("two".utf8)], message: "two", at: t0.addingTimeInterval(10))
        #expect(try git(dir, ["config", "gc.auto"]).trimmingCharacters(in: .whitespacesAndNewlines) == "0")
        #expect(try git(dir, ["config", "core.bare"]).trimmingCharacters(in: .whitespacesAndNewlines) == "true")
    }

    @Test("A config someone edited by hand is left alone")
    func editedConfigIsKept() throws {
        let (m, dir) = mirror()
        try m.commit(files: ["a.md": Data("one".utf8)], message: "one", at: t0)
        let custom = Data("[core]\n\trepositoryformatversion = 0\n\tbare = true\n[user]\n\tname = Kept\n".utf8)
        try custom.write(to: dir.appendingPathComponent("config"))
        try GitMirror(directory: dir, authorName: "A", authorEmail: "a@example.invalid").commit(files: ["a.md": Data("two".utf8)], message: "two", at: t0.addingTimeInterval(10))
        #expect(try Data(contentsOf: dir.appendingPathComponent("config")) == custom)
    }

    // MARK: paths

    @Test("A file and a folder with the same name (`a` and `a/b`) are refused before anything is written")
    func pathClashIsRefused() throws {
        let (m, dir) = mirror()
        #expect(throws: MirrorError.pathClash("a")) { try m.commit(files: ["a": Data("x".utf8), "a/b": Data("y".utf8)], message: "m", at: t0) }
        #expect(throws: MirrorError.pathClash("x/y")) { try m.commit(files: ["x/y/z.md": Data("x".utf8), "x/y": Data("y".utf8), "ok.md": Data("k".utf8)], message: "m", at: t0) }
        #expect(try m.head() == nil)
        // a name that only starts the same is fine
        try m.commit(files: ["a": Data("x".utf8), "ab/c": Data("y".utf8), "a.b/c": Data("z".utf8)], message: "m", at: t0)
        try git(dir, ["fsck", "--full", "--strict"])
    }

    // MARK: author and date

    @Test("An author name or email git would reject is refused", arguments: [
        ("Line\nBreak", "a@example.invalid"), ("Angle <bracket", "a@example.invalid"), ("Angle bracket>", "a@example.invalid"),
        ("Fine", "a>b@example.invalid"), ("Fine", "a\nb@example.invalid"), ("Fine", "a<b@example.invalid"), ("Nul\0", "a@example.invalid"),
    ])
    func badAuthorIsRefused(name: String, email: String) throws {
        let (m, _) = mirror(name: name, email: email)
        #expect(throws: MirrorError.invalidAuthor) { try m.commit(files: ["a.md": Data("x".utf8)], message: "m", at: t0) }
        #expect(try m.head() == nil)
    }

    @Test("Names git accepts still work: accents, spaces, an empty email")
    func goodAuthorsWork() throws {
        for (name, email) in [("Zoë Ångström", "zoe@example.invalid"), ("Two  Spaces", ""), ("O'Brien-Smith", "ob@example.invalid")] {
            let (m, dir) = mirror(name: name, email: email)
            try m.commit(files: ["a.md": Data("x".utf8)], message: "m", at: t0)
            try git(dir, ["fsck", "--full", "--strict"])
            #expect(try git(dir, ["log", "--format=%an|%ae"]).trimmingCharacters(in: .newlines) == "\(name)|\(email)")
        }
    }

    @Test("A date before 1970 is refused; 1970 itself is fine")
    func earlyDateIsRefused() throws {
        let (m, dir) = mirror()
        #expect(throws: MirrorError.invalidDate) { try m.commit(files: ["a.md": Data("x".utf8)], message: "m", at: Date(timeIntervalSince1970: -1)) }
        #expect(throws: MirrorError.invalidDate) { try m.commit(files: ["a.md": Data("x".utf8)], message: "m", at: Date(timeIntervalSince1970: .nan)) }
        #expect(throws: MirrorError.invalidDate) { try m.commit(files: ["a.md": Data("x".utf8)], message: "m", at: Date(timeIntervalSince1970: 1e300)) }   // 0.2.0 trapped here
        try m.commit(files: ["a.md": Data("x".utf8)], message: "m", at: Date(timeIntervalSince1970: 0))
        try git(dir, ["fsck", "--full", "--strict"])
    }

    // MARK: damaged objects

    func objectFile(_ dir: URL, _ id: String) -> URL { dir.appendingPathComponent("objects/\(id.prefix(2))/\(id.dropFirst(2))") }

    @Test("An object whose Adler-32 trailer is damaged is reported, not trusted")
    func badAdlerIsCaught() throws {
        let (m, dir) = mirror()
        let r = try m.commit(files: ["a.md": Data("one".utf8), "secret.md": Data("delete me".utf8)], message: "one", at: t0)
        let url = objectFile(dir, r.commit)
        var bytes = try Data(contentsOf: url); bytes[bytes.count - 1] ^= 0xFF; try bytes.write(to: url)
        let fresh = GitMirror(directory: dir, authorName: "A", authorEmail: "a@example.invalid")
        #expect(throws: MirrorError.damaged(object: r.commit)) { try fresh.paths() }
        // 0.2.0 read the damaged commit without complaint and went on to rebuild from it.
        #expect(throws: MirrorError.damaged(object: r.commit)) { try fresh.commit(files: ["a.md": Data("one".utf8)], message: "delete", at: t0.addingTimeInterval(10)) }
    }

    @Test("An object file that holds a different object (a valid stream, the wrong id) is reported, not trusted")
    func wrongObjectIsCaught() throws {
        let (m, dir) = mirror()
        let first = try m.commit(files: ["a.md": Data("one".utf8), "secret.md": Data("delete me".utf8)], message: "one", at: t0).commit
        let second = try m.commit(files: ["a.md": Data("two".utf8), "secret.md": Data("delete me".utf8)], message: "two", at: t0.addingTimeInterval(10)).commit
        let target = objectFile(dir, second)
        try FileManager.default.removeItem(at: target)
        try FileManager.default.copyItem(at: objectFile(dir, first), to: target)
        let fresh = GitMirror(directory: dir, authorName: "A", authorEmail: "a@example.invalid")
        #expect(throws: MirrorError.damaged(object: second)) { try fresh.paths() }
        #expect(throws: MirrorError.damaged(object: second)) { try fresh.commit(files: ["a.md": Data("three".utf8)], message: "three", at: t0.addingTimeInterval(20)) }
    }
}
#endif
