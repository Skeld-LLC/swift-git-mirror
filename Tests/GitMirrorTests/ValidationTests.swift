// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

#if !os(iOS)      // needs git or a second process; PortableTests runs on an iPhone too
import Foundation
import Testing
@testable import GitMirror

/// What used to write a repository Git rejects, or read a damaged one without complaint. Judged by the developer tools' real `git`.
@Suite("GitMirror refuses what Git would reject, and checks what it reads")
struct ValidationTests {
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    func mirror(name: String = "Test", email: String = "test@localhost") -> (GitMirror, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("gm-valid-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let dir = root.appendingPathComponent("Mirror")
        return (GitMirror(directory: dir, authorName: name, authorEmail: email), dir)
    }

    @discardableResult
    func git(_ dir: URL, _ args: [String]) throws -> String {
        let r = CrashTests.git(dir, args)
        guard r.status == 0 else { throw GitGCTests.Failure("git \(args.joined(separator: " ")): \(r.err)") }
        return String(decoding: r.out, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func objectFile(_ dir: URL, _ id: String) -> URL { dir.appendingPathComponent("objects/\(id.prefix(2))/\(id.dropFirst(2))") }

    // MARK: Paths

    @Test("A file and a folder with the same name are refused, and nothing is written")
    func fileAndFolderWithOneName() throws {
        let (m, dir) = mirror()
        #expect(throws: MirrorError.pathClash("notes")) { try m.commit(files: ["notes": Data("a".utf8), "notes/today": Data("b".utf8)], message: "m", at: t0) }
        #expect(throws: MirrorError.pathClash("a/b")) { try m.commit(files: ["a/b": Data("a".utf8), "a/b/c/d.md": Data("b".utf8), "x.md": Data("x".utf8)], message: "m", at: t0) }
        #expect(!FileManager.default.fileExists(atPath: dir.path), "a refused commit writes nothing, not even the layout")
        // names that only look alike are fine
        try m.commit(files: ["notes.md": Data("a".utf8), "notes/today.md": Data("b".utf8), "note": Data("c".utf8), "notes-old/x.md": Data("d".utf8)], message: "m", at: t0)
        try git(dir, ["fsck", "--full", "--strict"])
    }

    @Test("checkNoClash finds a file that is a folder of another at any depth")
    func clashDetection() throws {
        #expect(throws: MirrorError.pathClash("a")) { try GitMirror.checkNoClash(["a", "a/b"]) }
        #expect(throws: MirrorError.pathClash("x/y")) { try GitMirror.checkNoClash(["x/y/z/w", "x/y"]) }
        try GitMirror.checkNoClash(["a/b", "a/c", "ab/c", "a.md"])
        try GitMirror.checkNoClash([String]())
    }

    // MARK: Author and date

    @Test("An author name or email Git would reject is refused")
    func badAuthor() throws {
        for (name, email) in [("Two\nLines", "a@b"), ("Angle <bracket", "a@b"), ("Close >", "a@b"), ("Fine", "a<b"), ("Fine", "a>b"), ("Fine", "a\nb"), ("Nul\0", "a@b")] {
            let (m, dir) = mirror(name: name, email: email)
            #expect(throws: MirrorError.invalidAuthor, Comment(rawValue: "\(name.debugDescription) \(email.debugDescription)")) {
                try m.commit(files: ["a.md": Data("a".utf8)], message: "m", at: t0)
            }
            #expect(!FileManager.default.fileExists(atPath: dir.path))
        }
        // what Git accepts: an empty name, an empty email, unicode, quotes
        for (name, email) in [("", "a@b"), ("Inés \"Ink\" O'Neil", ""), ("名前", "x@y.invalid")] {
            let (m, dir) = mirror(name: name, email: email)
            try m.commit(files: ["a.md": Data("a".utf8)], message: "m", at: t0)
            try git(dir, ["fsck", "--full", "--strict"])
        }
    }

    @Test("A time before 1970, after 9999, or not a number is refused; 1970 itself and 9999 are fine")
    func badDate() throws {
        for t in [-1.0, -86_400 * 365.0, 253_402_300_800, .infinity, .nan] {
            let (m, _) = mirror()
            #expect(throws: MirrorError.invalidDate, Comment(rawValue: "\(t)")) { try m.commit(files: ["a.md": Data("a".utf8)], message: "m", at: Date(timeIntervalSince1970: t)) }
        }
        let (m, dir) = mirror()
        try m.commit(files: ["a.md": Data("a".utf8)], message: "m", at: Date(timeIntervalSince1970: 0))
        try m.commit(files: ["a.md": Data("b".utf8)], message: "m", at: Date(timeIntervalSince1970: 253_402_300_799))
        try git(dir, ["fsck", "--full", "--strict"])
    }

    // MARK: Reading back

    @Test("A tree swapped for another valid tree is caught by its SHA-1, so a deletion is never missed")
    func swappedTreeIsCaught() throws {
        let (m, dir) = mirror()
        try m.commit(files: ["x.md": Data("x".utf8)], message: "one", at: t0)
        let oldTree = try git(dir, ["rev-parse", "HEAD^{tree}"])
        try m.commit(files: ["x.md": Data("x".utf8), "secret.md": Data("SECRETWORDS-tree".utf8)], message: "two", at: t0.addingTimeInterval(10))
        let newTree = try git(dir, ["rev-parse", "HEAD^{tree}"])
        // the last commit's tree file now holds the first tree: valid zlib, valid Adler-32, a tree without secret.md
        let file = objectFile(dir, newTree)
        try FileManager.default.removeItem(at: file)
        try FileManager.default.copyItem(at: objectFile(dir, oldTree), to: file)
        #expect(throws: MirrorError.damaged(object: newTree)) { try m.paths() }
        // deleting secret.md must not look like "nothing was deleted" (which would keep the secret in history)
        #expect(throws: MirrorError.damaged(object: newTree)) { try m.commit(files: ["x.md": Data("x".utf8)], message: "secret deleted", at: t0.addingTimeInterval(20)) }
    }

    @Test("A damaged Adler-32, a bad zlib header and a cut-off file are each caught")
    func damagedObjectIsCaught() throws {
        let (m, dir) = mirror()
        try m.commit(files: ["dir/x.md": Data("x".utf8)], message: "one", at: t0)
        let tree = try git(dir, ["rev-parse", "HEAD^{tree}"])
        let file = objectFile(dir, tree)
        let good = try Data(contentsOf: file)
        func damaged(_ change: (inout Data) -> Void) throws {
            var bytes = good
            change(&bytes)
            try FileManager.default.removeItem(at: file)
            try bytes.write(to: file)
            #expect(throws: MirrorError.damaged(object: tree)) { try m.paths() }
        }
        try damaged { $0[$0.count - 1] ^= 0x01 }                       // the Adler-32
        try damaged { $0[0] = 0x79 }                                   // not deflate
        try damaged { $0 = $0.prefix($0.count - 3) }                   // cut off
        try FileManager.default.removeItem(at: file)
        try good.write(to: file)
        #expect(try m.paths() == ["dir/x.md"], "the undamaged file reads back")
    }

    @Test("A tree whose last entry is cut short throws instead of crashing when it is read")
    func truncatedTreeEntry() throws {
        let (m, dir) = mirror()
        try m.commit(files: ["manifest.json": Data(#"{"ids":["a"]}"#.utf8)], message: "one", at: t0)
        let tree = try git(dir, ["rev-parse", "HEAD^{tree}"])
        // a tree object whose entry has only 10 of its 20 id bytes, written under the real tree's name with a correct zlib stream
        var content = Data("100644 manifest.json\0".utf8); content.append(Data(repeating: 0xAB, count: 10))
        var framed = Data("tree \(content.count)\0".utf8); framed.append(content)
        var out = Data([0x78, 0x01]); out.append(try GitMirror.deflate(framed))
        var adler = GitMirror.adler32(framed).bigEndian; out.append(Data(bytes: &adler, count: 4))
        let file = objectFile(dir, tree)
        try FileManager.default.removeItem(at: file)
        try out.write(to: file)
        #expect(throws: MirrorError.damaged(object: tree)) { try m.paths() }
    }
}
#endif
