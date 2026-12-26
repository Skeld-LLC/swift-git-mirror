// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

#if !os(iOS)      // needs git or a second process; PortableTests runs on an iPhone too
import Foundation
import Testing
@testable import GitMirror

/// What the kill tests cannot see: the flushes (`fsync`, `F_FULLFSYNC`) and the renames the crash-safety argument rests on (docs/CRASH_SAFETY.md). A kill test
/// only lands where a labelled step is, so a fix that removed a flush, or put a rename back where a gap opens, passes it. Here the commit runs in this process
/// with both hooks installed (`GitMirror.crashHook` for the labelled steps, `GitMirror.fsHook` for every flush and every rename, called before a rename and
/// after a flush with the system call's result) and the test looks at the order of what happened, and at the disk at the moment of each event.
///
/// The hooks are process-wide, so a recorder only keeps events from the thread that installed it (other suites commit in parallel), and the tests that install
/// one run one at a time (`.serialized`).
@Suite("GitMirror flushes and renames: which, in what order, with what on the disk", .serialized)
struct FlushAndOrderTests {
    final class Recorder: @unchecked Sendable {
        let owner = pthread_self()
        var events: [String] = []
        var observe: ((String) -> Void)?
        func add(_ event: String) {
            guard pthread_equal(pthread_self(), owner) != 0 else { return }
            events.append(event)
            observe?(event)
        }
    }

    /// Runs `body` with a recorder installed and returns what it recorded. `observe` is called at each event, on this thread, before the next system call.
    static func recording(observe: ((String) -> Void)? = nil, _ body: () throws -> Void) rethrows -> [String] {
        let rec = Recorder()
        rec.observe = observe
        GitMirror.crashHook = { rec.add("point:" + $0) }
        GitMirror.fsHook = { rec.add("fs:" + $0) }
        defer { GitMirror.crashHook = nil; GitMirror.fsHook = nil }
        try body()
        return rec.events
    }

    static let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    static func newDirectory() -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("gm-order-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root.appendingPathComponent("Mirror")
    }
    static func base() -> [String: Data] {
        ["entries/a.md": Data("Chapter one. The lamplighter climbed the ladder.\n".utf8), "entries/b.md": Data("Chapter two.\n".utf8), "records/r.md": Data("# Ines\n".utf8),
         "manifest.json": Data("{\"ids\":[\"n1\"]}".utf8)]
    }
    static func ref(_ dir: URL) -> String? {
        (try? String(contentsOf: dir.appendingPathComponent("refs/heads/main"), encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    static func regularFiles(under dir: URL) -> Int {
        var n = 0
        if let w = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: [.isRegularFileKey]) {
            for case let url as URL in w where (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true { n += 1 }
        }
        return n
    }

    /// An event with the paths dropped: `fs:rename:ref /x/main.tmp-1 -> /x/refs/heads/main` becomes `rename:ref`, `fs:fsync:object rc=0` becomes `fsync:object`.
    /// A flush whose result was not 0 keeps its `rc=` so the comparison fails.
    static func token(_ event: String) -> String {
        if event.hasPrefix("point:") { return String(event.dropFirst(6)) }
        var e = String(event.dropFirst(3))
        if e.hasSuffix(" rc=0") { e = String(e.dropLast(5)) }
        if let space = e.firstIndex(of: " "), !e.contains("rc=") { e = String(e[..<space]) }
        return e
    }

    /// The objects of a save, as the events show them: each flushed under a temporary name; then the journal, flushed; then each gets its name.
    static func objects(_ types: [String], journal: Bool) -> [String] {
        types.flatMap { ["fsync:object", "object.\($0).tempWritten"] } + (journal ? ["fsync:journal", "journal.written"] : []) + types.flatMap { ["rename:object", "object.\($0).renamed"] }
    }
    /// The ref: written, flushed, then moved in one rename.
    static let refSteps = ["ref.tempWritten", "fullfsync:ref", "ref.flushed", "rename:ref", "ref.renamed"]
    static let layoutSteps = ["fsync:layout", "rename:layout", "fsync:layout", "rename:layout"]          // HEAD, then config

    /// The run of objects that starts at `start`: their types, and where it ends. No types if the run is not exactly what `objects` says.
    static func objectRun(in tokens: [String], from start: Int, journal: Bool = true) -> (types: [String], end: Int) {
        var i = start, types: [String] = []
        while i + 1 < tokens.count, tokens[i] == "fsync:object", tokens[i + 1].hasPrefix("object."), tokens[i + 1].hasSuffix(".tempWritten") {
            types.append(String(tokens[i + 1].dropFirst(7).dropLast(12)))
            i += 2
        }
        let expected = objects(types, journal: journal)
        guard tokens[start...].starts(with: expected) else { return ([], start) }
        return (types, start + expected.count)
    }

    // MARK: Fix 1 and 2: the ref moves in one rename, and its temporary file is not in refs/heads

    @Test("An ordinary commit: the ref is there at every event, moves in exactly one rename onto refs/heads/main, and its temporary file is beside refs/, not in it")
    func refMovesInOneRenameAndItsTempFileIsNotInRefsHeads() throws {
        let dir = Self.newDirectory()
        let m = GitMirror(directory: dir)
        let old = try m.commit(files: Self.base(), message: "one", at: Self.t0).commit
        var edited = Self.base(); edited["entries/a.md"] = Data("Chapter one, edited.\n".utf8)
        var seen: [(event: String, ref: String?)] = []
        var problems: [String] = []
        var refRenames = 0
        let events = try Self.recording(observe: { event in
            seen.append((event, Self.ref(dir)))
            guard event.hasPrefix("fs:rename:ref ") else { return }
            refRenames += 1
            // the moment before the move: what is in refs/heads and where the temporary file is
            let parts = event.dropFirst("fs:rename:ref ".count).components(separatedBy: " -> ")
            let from = URL(fileURLWithPath: parts[0]), to = URL(fileURLWithPath: parts[1])
            if to.path != dir.appendingPathComponent("refs/heads/main").path { problems.append("the ref was moved onto \(to.path)") }
            if from.deletingLastPathComponent().path != dir.path { problems.append("the temporary ref file is in \(from.deletingLastPathComponent().path), not beside refs/") }
            if !GitMirror.isTempFileName(from.lastPathComponent) { problems.append("the temporary ref file is called \(from.lastPathComponent)") }
            if !FileManager.default.fileExists(atPath: from.path) { problems.append("the temporary ref file does not exist at the moment of the rename") }
            let inHeads = ((try? FileManager.default.contentsOfDirectory(atPath: dir.appendingPathComponent("refs/heads").path)) ?? []).sorted()
            if inHeads != ["main"] { problems.append("refs/heads holds \(inHeads) when the ref is about to move") }
            if Self.ref(dir) != old { problems.append("the old ref is not in place when the new one is about to be renamed onto it: \(Self.ref(dir) ?? "absent")") }
        }) { try m.commit(files: edited, message: "two", at: Self.t0.addingTimeInterval(10)) }
        let new = try #require(Self.ref(dir))
        #expect(new != old)
        #expect(refRenames == 1, "the ref must move in exactly one rename(2); events: \(events.map(Self.token))")
        #expect(problems.isEmpty, Comment(rawValue: problems.joined(separator: "\n")))
        #expect(!seen.isEmpty && seen.allSatisfy { $0.ref == old || $0.ref == new }, "at some event the ref was absent or neither old nor new: \(seen.filter { $0.ref != old && $0.ref != new }.map(\.event))")
        #expect(seen.first { $0.event == "point:ref.renamed" }?.ref == new)
        #expect(seen.last { $0.event.hasPrefix("fs:rename:ref") }?.ref == old)
    }

    @Test("The first commit: the temporary ref file is beside refs/ and refs/heads is empty until the ref arrives")
    func firstCommitRefTemp() throws {
        let dir = Self.newDirectory()
        var problems: [String] = []
        let events = try Self.recording(observe: { event in
            guard event.hasPrefix("fs:rename:ref ") else { return }
            let from = URL(fileURLWithPath: String(event.dropFirst("fs:rename:ref ".count).components(separatedBy: " -> ")[0]))
            if from.deletingLastPathComponent().path != dir.path { problems.append("temporary ref file in \(from.deletingLastPathComponent().path)") }
            let inHeads = (try? FileManager.default.contentsOfDirectory(atPath: dir.appendingPathComponent("refs/heads").path)) ?? []
            if !inHeads.isEmpty { problems.append("refs/heads holds \(inHeads) before the first ref exists") }
        }) { try GitMirror(directory: dir).commit(files: Self.base(), message: "one", at: Self.t0) }
        #expect(events.filter { $0.hasPrefix("fs:rename:ref ") }.count == 1)
        #expect(problems.isEmpty, Comment(rawValue: problems.joined(separator: "\n")))
    }

    // MARK: Fix 3: a rebuild swaps in one step

    @Test("A rebuild: the live folder holds a repository with a ref at every event, the swap is one exchange (not two renames), and the ref is the old one until the swap and the new one after")
    func rebuildSwapsInOneStep() throws {
        let dir = Self.newDirectory()
        let m = GitMirror(directory: dir)
        var withSecret = Self.base(); withSecret["entries/secret.md"] = Data("SECRET".utf8)
        let old = try m.commit(files: withSecret, message: "one", at: Self.t0).commit
        var seen: [(event: String, ref: String?, exists: Bool)] = []
        let events = try Self.recording(observe: { seen.append(($0, Self.ref(dir), FileManager.default.fileExists(atPath: dir.path))) }) {
            let r = try m.erase(keeping: Self.base(), message: "purged", at: Self.t0.addingTimeInterval(10))
            #expect(r.oldCopyIsGone)
        }
        let new = try #require(Self.ref(dir))
        #expect(new != old)
        #expect(seen.allSatisfy { $0.exists && ($0.ref == old || $0.ref == new) }, "at some event the mirror had no repository, or a ref that was neither old nor new: \(seen.filter { !$0.exists || ($0.ref != old && $0.ref != new) }.map(\.event))")
        let swap = try #require(seen.firstIndex { $0.event.hasPrefix("fs:swap:rebuild ") }, "the rebuild did not use the one-step exchange; events: \(events.map(Self.token))")
        #expect(seen[..<swap].allSatisfy { $0.ref == old }, "the ref changed before the swap")
        #expect(seen[swap...].dropFirst().allSatisfy { $0.ref == new }, "the ref was not the new one after the swap")
        #expect(!events.contains { $0.hasPrefix("fs:rename:folder") }, "a rebuild that swaps must not also rename folders")
    }

    @Test("Where the volume cannot swap: the two-rename fallback ends in the same state, and the gap between its renames is the documented one")
    func rebuildFallbackWithoutSwap() throws {
        let dir = Self.newDirectory()
        let m = GitMirror(directory: dir)
        m.swapUnavailable = true
        var withSecret = Self.base(); withSecret["entries/secret.md"] = Data("SECRET-FALLBACK".utf8)
        try m.commit(files: withSecret, message: "one", at: Self.t0)
        var gap: Bool?
        var rebuilt = false
        let events = try Self.recording(observe: { if $0 == "point:rebuild.oldMoved" { gap = !FileManager.default.fileExists(atPath: dir.path) } }) {
            rebuilt = try m.erase(keeping: Self.base(), message: "purged", at: Self.t0.addingTimeInterval(10)).oldCopyIsGone
        }
        #expect(rebuilt)
        #expect(gap == true, "between the two renames there is no folder at the mirror's path (documented in docs/CRASH_SAFETY.md)")
        let tokens = events.map(Self.token)
        let fresh = try #require(tokens.firstIndex(of: "rebuild.freshBuilt"))
        #expect(Array(tokens[(fresh + 1)...].prefix(6)) == ["rename:folder", "rebuild.oldMoved", "rename:folder", "rebuild.freshInPlace", "fullfsync:dir.swap", "fsync:zero.file"], "\(tokens[(fresh + 1)...])")
        #expect(!tokens.contains("swap:rebuild"))
        #expect(Self.ref(dir) != nil)
        #expect(GitMirror.rebuildFolders(beside: dir).isEmpty)
        #expect(CrashTests.filesHolding("SECRET-FALLBACK", under: dir.deletingLastPathComponent()).isEmpty)
        let fsck = CrashTests.git(dir, ["fsck", "--full", "--strict"])
        #expect(fsck.status == 0, Comment(rawValue: fsck.err))
    }

    @Test("An erase whose old copy cannot be removed says so, and the next save removes it")
    func eraseThatCannotRemoveTheOldCopy() throws {
        let dir = Self.newDirectory(), parent = dir.deletingLastPathComponent()
        let m = GitMirror(directory: dir)
        try m.commit(files: Self.base(), message: "one", at: Self.t0)
        defer { chmod(parent.path, 0o755) }
        var result: GitMirror.EraseResult?
        _ = try Self.recording(observe: { if $0 == "point:rebuild.swapFlushed" { chmod(parent.path, 0o555) } }) {          // from here on nothing in the parent folder can be removed
            result = try m.erase(keeping: Self.base(), message: "erased", at: Self.t0.addingTimeInterval(10))
        }
        #expect(result?.oldCopyIsGone == false)
        #expect(Self.ref(dir) == result?.commit, "the mirror itself is the new one either way")
        #expect(GitMirror.rebuildFolders(beside: dir).count == 1)
        #expect(try m.commit(files: Self.base(), message: "two", at: Self.t0.addingTimeInterval(20)).leftoversRemain)
        chmod(parent.path, 0o755)
        #expect(try !m.commit(files: Self.base(), message: "two", at: Self.t0.addingTimeInterval(20)).leftoversRemain)
        #expect(GitMirror.rebuildFolders(beside: dir).isEmpty)
    }

    @Test("Something put into the folder while an erase is building is not erased with it")
    func aFileThatArrivesDuringAnErase() throws {
        let dir = Self.newDirectory()
        let m = GitMirror(directory: dir)
        let first = try m.commit(files: Self.base(), message: "one", at: Self.t0).commit
        let note = dir.appendingPathComponent("note.txt")
        _ = Self.recording(observe: { if $0 == "point:rebuild.freshBuilt" { try? Data("mine".utf8).write(to: note) } }) {
            #expect(throws: MirrorError.notAMirror(found: "note.txt")) { try m.erase(keeping: Self.base(), message: "erased", at: Self.t0.addingTimeInterval(10)) }
        }
        #expect(FileManager.default.fileExists(atPath: note.path) && Self.ref(dir) == first)
        #expect(GitMirror.rebuildFolders(beside: dir).isEmpty)
    }

    // MARK: Fix: HEAD and config are written by temporary file and rename

    @Test("HEAD and config are written to a temporary file, flushed, and renamed (never in place); a commit into an existing mirror writes neither")
    func layoutFilesAreWrittenAtomically() throws {
        let dir = Self.newDirectory()
        let m = GitMirror(directory: dir)
        var named: [String] = []
        let events = try Self.recording(observe: { event in
            guard event.hasPrefix("fs:rename:layout ") else { return }
            let parts = event.dropFirst("fs:rename:layout ".count).components(separatedBy: " -> ")
            named.append(URL(fileURLWithPath: parts[1]).lastPathComponent)
            if !GitMirror.isTempFileName(URL(fileURLWithPath: parts[0]).lastPathComponent) { named.append("temp file called \(parts[0])") }
        }) { try m.commit(files: Self.base(), message: "one", at: Self.t0) }
        #expect(named == ["HEAD", "config"], "\(named)")
        let tokens = events.map(Self.token)
        let first = try #require(tokens.firstIndex(of: "fsync:layout"))
        #expect(Array(tokens[first...].prefix(4)) == Self.layoutSteps, "each of HEAD and config is flushed before it is renamed into place: \(tokens)")
        var edited = Self.base(); edited["entries/a.md"] = Data("edited\n".utf8)
        let again = try Self.recording { try m.commit(files: edited, message: "two", at: Self.t0.addingTimeInterval(10)) }
        #expect(!again.contains { $0.contains("layout") })
    }

    // MARK: Item 2: the flushes are made where docs/CRASH_SAFETY.md says

    @Test("An ordinary commit flushes each object and the journal before any object gets its name, and the ref before it is moved, and makes no other flush")
    func ordinaryCommitFlushesAtTheDocumentedPoints() throws {
        let dir = Self.newDirectory()
        let m = GitMirror(directory: dir)
        try m.commit(files: Self.base(), message: "one", at: Self.t0)
        var edited = Self.base(); edited["entries/a.md"] = Data("Chapter one, edited.\n".utf8)
        let tokens = try Self.recording { try m.commit(files: edited, message: "two", at: Self.t0.addingTimeInterval(10)) }.map(Self.token)
        #expect(tokens.first == "commit.start")
        let run = Self.objectRun(in: tokens, from: 1)
        #expect(run.types == ["blob", "tree", "tree", "commit"], "a blob, the tree it sits in, the root tree, the commit: \(tokens)")
        #expect(Array(tokens[run.end...]) == ["commit.objectsDone"] + Self.refSteps + ["commit.done"], "the ref is written, flushed, then moved, after every object: \(tokens[run.end...])")
    }

    @Test("The first commit into an empty folder: layout files flushed and renamed, every object flushed before its name, then the ref")
    func firstCommitFlushesAtTheDocumentedPoints() throws {
        let tokens = try Self.recording { try GitMirror(directory: Self.newDirectory()).commit(files: Self.base(), message: "one", at: Self.t0) }.map(Self.token)
        #expect(Array(tokens.prefix(5)) == ["commit.start"] + Self.layoutSteps, "\(tokens.prefix(8))")
        let run = Self.objectRun(in: tokens, from: 5)
        #expect(run.types.count >= 5 && run.types.last == "commit" && run.types.filter { $0 == "blob" }.count == 4)
        #expect(Array(tokens[run.end...]) == ["commit.objectsDone"] + Self.refSteps + ["commit.done"])
    }

    @Test("A rebuild: the new repository is flushed and complete, then swapped, the swap flushed, every old file zeroed and fsynced, one full flush, the folder removed and its parent flushed")
    func rebuildFlushesAtTheDocumentedPoints() throws {
        let dir = Self.newDirectory()
        let m = GitMirror(directory: dir)
        var withSecret = Self.base(); withSecret["entries/secret.md"] = Data("SECRET".utf8)
        try m.commit(files: withSecret, message: "one", at: Self.t0)
        let oldFiles = Self.regularFiles(under: dir)
        var rebuilt = false
        let tokens = try Self.recording { rebuilt = try m.erase(keeping: Self.base(), message: "purged", at: Self.t0.addingTimeInterval(10)).oldCopyIsGone }.map(Self.token)
        #expect(rebuilt)
        #expect(tokens.first == "erase.start")
        // the fresh repository: layout, objects (a blob per file, trees, the commit), the ref
        #expect(Array(tokens[1...4]) == Self.layoutSteps)
        let run = Self.objectRun(in: tokens, from: 5, journal: false)
        #expect(run.types.filter { $0 == "blob" }.count == Self.base().count && run.types.last == "commit")
        #expect(Array(tokens[run.end...].prefix(Self.refSteps.count)) == Self.refSteps)
        // then the swap, its flush, and the zeroing of the old copy, one fsync per file
        let rest = Array(tokens[(run.end + Self.refSteps.count)...])
        let zeroing = Array(repeating: ["fsync:zero.file", "zero.file"], count: oldFiles).flatMap { $0 }
        let expected = ["rebuild.freshBuilt", "swap:rebuild", "rebuild.swapped", "fullfsync:dir.swap", "rebuild.swapFlushed"] + zeroing
            + ["zero.allZeroed", "fullfsync:zero.all", "zero.flushed", "zero.removed", "fullfsync:dir.zeroRemoved", "rebuild.done"]
        #expect(rest == expected, "old copy had \(oldFiles) files; got \(rest)")
    }
}
#endif
