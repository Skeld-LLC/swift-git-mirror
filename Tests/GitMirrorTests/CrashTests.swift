// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

#if !os(iOS)      // needs git or a second process; PortableTests runs on an iPhone too
import Compression
import Foundation
import Testing
@testable import GitMirror

/// Kill tests for the commit and the delete-for-good rebuild. Real power loss cannot be produced here, so these test what a dead process leaves behind:
/// the commit (or the rebuild) runs in a child process (`git-mirror-crash-helper`) that stops at one named step (`GitMirror.crashHook`) and is killed with
/// SIGKILL there, one run for every step. Then the real `/usr/bin/git` is asked whether what is on disk is exactly the old state or exactly the new one, and a
/// later commit (the next timer tick) is run to check that the mirror comes back to the new state with nothing deleted left behind.
/// What a kill cannot show: anything the operating system had accepted but not yet written to the drive (that is the power-cut case; see docs/CRASH_SAFETY.md).
@Suite("GitMirror crash and kill", .serialized)
struct CrashTests {
    // MARK: Fixture (an invented story: synthetic text only)

    static let secret = "SECRET-LAMPLIGHTER-MARKER-7731: Ines hid the ledger under the third lamp of Tallow Street."
    static func base() -> [String: Data] {
        var f: [String: Data] = [:]
        for i in 1...4 { f["entries/e\(i).md"] = Data("Chapter \(i). The lamplighter climbed the ladder and lit lamp number \(i).\n\n\(String(repeating: "Smoke rose over Tallow Street. ", count: 20))".utf8) }
        for i in 1...3 { f["sources/s\(i).md"] = Data("---\nsource_id: s\(i)\n---\n\nNotes on the ledger, part \(i).\n".utf8) }
        f["records/r1.md"] = Data("---\nrecord_id: r1\n---\n\n# Ines\n\nThe lamplighter.\n".utf8)
        f["outline.md"] = Data("# Outline\n\n- chapter: One (n1)\n  - entry e1\n".utf8)
        f["manifest.json"] = try! JSONSerialization.data(withJSONObject: ["ids": ["n1", "t1"]], options: [.sortedKeys])
        return f
    }
    static func withSecret(_ f: [String: Data]) -> [String: Data] { var g = f; g["entries/secret.md"] = Data(secret.utf8); return g }

    struct Scenario {
        var name: String
        var oldCommits: [[String: Data]]       // built in this process, no kill; empty = nothing committed yet
        var new: [String: Data]
        var rebuilds: Bool                     // true when the new state deletes something for good (an `erase`)
        var mode: String { rebuilds ? "erase" : "commit" }
        var oldFiles: [String: Data]? { oldCommits.last }
        var keepsHistory: Bool { !rebuilds && !oldCommits.isEmpty }
    }
    static let t0 = 1_800_000_000
    static func scenarios() -> [Scenario] {
        var edited = base(); edited["entries/e1.md"] = Data("Chapter 1, edited.\n".utf8)
        var added = base(); added["records/r2.md"] = Data("# Wick\n".utf8); added["outline.md"] = Data("# Outline\n\n- chapter: One (n1)\n  - entry e1\n  - entry e2\n".utf8)
        var secretEdited = withSecret(base()); secretEdited["entries/e2.md"] = Data("Chapter 2, edited later.\n".utf8)
        return [
            Scenario(name: "one entry changes", oldCommits: [base()], new: edited, rebuilds: false),
            Scenario(name: "a record is added and the outline changes", oldCommits: [base()], new: added, rebuilds: false),
            Scenario(name: "the first commit into an empty folder", oldCommits: [], new: base(), rebuilds: false),
            Scenario(name: "delete for good (rebuild)", oldCommits: [withSecret(base()), secretEdited], new: base(), rebuilds: true),
        ]
    }

    // MARK: Running things

    static let testRoot = FileManager.default.temporaryDirectory.appendingPathComponent("gm-crash-\(ProcessInfo.processInfo.processIdentifier)-\(UUID().uuidString.prefix(8))")

    /// The helper is built next to the test bundle. Found through the loaded images (the bundle's own path), then `GIT_MIRROR_CRASH_HELPER` if set.
    static func helperURL() throws -> URL {
        var candidates: [URL] = []
        if let override = ProcessInfo.processInfo.environment["GIT_MIRROR_CRASH_HELPER"] { candidates.append(URL(fileURLWithPath: override)) }
        for i in 0..<_dyld_image_count() {
            guard let cname = _dyld_get_image_name(i) else { continue }
            var url = URL(fileURLWithPath: String(cString: cname))
            guard url.path.contains(".xctest/") else { continue }
            while url.pathExtension != "xctest" && url.path != "/" { url.deleteLastPathComponent() }
            candidates.append(url.deletingLastPathComponent().appendingPathComponent("git-mirror-crash-helper"))
        }
        guard let url = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0.path) }) else { throw Failure("crash helper not built; looked in \(candidates.map(\.path))") }
        return url
    }
    struct Failure: Error, CustomStringConvertible { var description: String; init(_ d: String) { description = d } }

    static func write(_ files: [String: Data], to dir: URL) throws {
        for (path, data) in files {
            let url = dir.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url)
        }
    }

    @discardableResult
    static func git(_ dir: URL, _ args: [String], input: Data? = nil) -> (status: Int32, out: Data, err: String) {
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        p.arguments = ["--git-dir", dir.path] + args
        var env = ProcessInfo.processInfo.environment; env["GIT_CONFIG_NOSYSTEM"] = "1"; env["HOME"] = NSTemporaryDirectory(); p.environment = env
        let out = Pipe(), err = Pipe(), inp = Pipe()
        p.standardOutput = out; p.standardError = err; p.standardInput = input == nil ? FileHandle.nullDevice : inp
        do { try p.run() } catch { return (-1, Data(), "\(error)") }
        if let input { inp.fileHandleForWriting.write(input); try? inp.fileHandleForWriting.close() }
        let o = out.fileHandleForReading.readDataToEndOfFile(), e = err.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, o, String(decoding: e, as: UTF8.self))
    }

    /// What the helper printed, and how it ended.
    struct ChildRun { var points: [String]; var killedAt: String?; var result: String?; var diedBySIGKILL: Bool }

    /// Runs the helper. `killAt` is the step to stop and kill at (-1: run to the end and list the steps).
    static func runHelper(_ mode: String, mirror: URL, files: URL, message: String, killAt: Int, whileBlocked: ((String) -> Void)? = nil) throws -> ChildRun {
        let p = Process(); p.executableURL = try helperURL()
        p.arguments = [mode, mirror.path, files.path, message, String(t0 + 100), String(killAt)]
        var env = ProcessInfo.processInfo.environment; env["SWIFT_DETERMINISTIC_HASHING"] = "1"; p.environment = env
        let out = Pipe(); p.standardOutput = out; p.standardError = FileHandle.nullDevice
        try p.run()
        let watchdog = DispatchWorkItem { kill(p.processIdentifier, SIGKILL) }
        DispatchQueue.global().asyncAfter(deadline: .now() + 60, execute: watchdog)
        defer { watchdog.cancel() }
        var text = ""
        var blocked = false
        while true {
            let d = out.fileHandleForReading.availableData
            if d.isEmpty { break }
            text += String(decoding: d, as: UTF8.self)
            if text.contains("BLOCKED\n") { blocked = true; break }
        }
        var killedAt: String?
        if blocked {
            killedAt = text.split(separator: "\n").last { $0.hasPrefix("POINT") }.map { String($0.split(separator: " ").dropFirst(2).joined(separator: " ")) }
            whileBlocked?(killedAt ?? "")
            kill(p.processIdentifier, SIGKILL)
            text += String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        }
        p.waitUntilExit()
        let lines = text.split(separator: "\n").map(String.init)
        return ChildRun(points: lines.filter { $0.hasPrefix("POINT") }.map { $0.split(separator: " ").dropFirst(2).joined(separator: " ") }, killedAt: killedAt,
                        result: lines.first { $0.hasPrefix("RESULT") }, diedBySIGKILL: p.terminationReason == .uncaughtSignal && p.terminationStatus == SIGKILL)
    }

    /// Starts the helper without steps and kills it `delayMicroseconds` after it says READY. Returns true if it was still running when killed.
    static func runHelperAndKillAfter(_ mode: String, mirror: URL, files: URL, message: String, delayMicroseconds: UInt32) throws -> Bool {
        let p = Process(); p.executableURL = try helperURL()
        p.arguments = [mode, mirror.path, files.path, message, String(t0 + 100), "-2"]
        let out = Pipe(); p.standardOutput = out; p.standardError = FileHandle.nullDevice
        try p.run()
        let watchdog = DispatchWorkItem { kill(p.processIdentifier, SIGKILL) }
        DispatchQueue.global().asyncAfter(deadline: .now() + 60, execute: watchdog)
        defer { watchdog.cancel() }
        var text = ""
        while !text.contains("READY\n") { let d = out.fileHandleForReading.availableData; if d.isEmpty { break }; text += String(decoding: d, as: UTF8.self) }
        usleep(delayMicroseconds)
        let stillRunning = p.isRunning
        if stillRunning { kill(p.processIdentifier, SIGKILL) }
        p.waitUntilExit()
        return stillRunning && p.terminationReason == .uncaughtSignal
    }

    // MARK: Looking at what a kill left

    enum Observed: Equatable { case old, new, absent, noRef, bad(String) }

    /// Asks git what is in `dir`. `.old` and `.new` mean the repository passes `fsck --strict`, HEAD is that state's commit, the commit chain is that state's,
    /// and every file at HEAD is there and equal to what that state says (and no other file is).
    static func observe(_ dir: URL, _ s: Scenario, newCommit: String?) -> Observed {
        let fm = FileManager.default
        guard fm.fileExists(atPath: dir.path) else { return .absent }
        guard fm.fileExists(atPath: dir.appendingPathComponent("refs/heads/main").path) else { return .noRef }
        let fsck = git(dir, ["fsck", "--full", "--strict"])
        let fsckText = String(decoding: fsck.out, as: UTF8.self) + fsck.err
        let bad = ["error", "missing", "broken", "corrupt", "fatal", "invalid"].filter { fsckText.lowercased().contains($0) }
        if fsck.status != 0 || !bad.isEmpty { return .bad("fsck: status \(fsck.status) \(fsckText.prefix(300))") }
        let log = git(dir, ["log", "--format=%H"])
        guard log.status == 0 else { return .bad("git log failed: \(log.err.prefix(200))") }
        let chain = String(decoding: log.out, as: UTF8.self).split(separator: "\n").map(String.init)
        guard let head = chain.first else { return .bad("HEAD resolves to nothing") }
        func filesMatch(_ expected: [String: Data]) -> String? {
            let ls = git(dir, ["ls-tree", "-r", "-z", "--name-only", "HEAD"])
            guard ls.status == 0 else { return "ls-tree failed: \(ls.err.prefix(200))" }
            let paths = Set(String(decoding: ls.out, as: UTF8.self).split(separator: "\0").map(String.init))
            if paths != Set(expected.keys) { return "paths differ: extra \(paths.subtracting(expected.keys).sorted()) missing \(Set(expected.keys).subtracting(paths).sorted())" }
            let order = expected.keys.sorted()
            let batch = git(dir, ["cat-file", "--batch"], input: Data(order.map { "HEAD:\($0)\n" }.joined().utf8))
            guard batch.status == 0 else { return "cat-file failed: \(batch.err.prefix(200))" }
            var rest = batch.out[...]
            for path in order {
                guard let nl = rest.firstIndex(of: 0x0A) else { return "cat-file output ended early at \(path)" }
                let header = String(decoding: rest[rest.startIndex..<nl], as: UTF8.self).split(separator: " ")
                guard header.count == 3, header[1] == "blob", let size = Int(header[2]) else { return "cat-file said '\(header.joined(separator: " "))' for \(path)" }
                let start = rest.index(after: nl), end = rest.index(start, offsetBy: size)
                if Data(rest[start..<end]) != expected[path] { return "content of \(path) differs" }
                rest = rest[rest.index(after: end)...]
            }
            return nil
        }
        let oldChain = oldChains[s.name] ?? []
        if let oldFiles = s.oldFiles, chain == oldChain { return filesMatch(oldFiles).map { .bad("old state: \($0)") } ?? .old }
        let expectedChain = s.keepsHistory ? [newCommit ?? ""] + oldChain : [newCommit ?? ""]
        if newCommit != nil && chain == expectedChain { return filesMatch(s.new).map { .bad("new state: \($0)") } ?? .new }
        return .bad("HEAD \(head.prefix(8)) with a chain of \(chain.count) is neither the old nor the new state")
    }
    /// The commits of each scenario's old state, newest first (filled in by `prepare`; the suite runs one test at a time).
    nonisolated(unsafe) static var oldChains: [String: [String]] = [:]

    /// Every file under `root` (the mirror and anything beside it) that holds `marker`, raw or deflated.
    static func filesHolding(_ marker: String, under root: URL) -> [String] {
        let needle = Data(marker.utf8)
        var hits: [String] = []
        guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey]) else { return hits }
        for case let url as URL in walker where (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
            guard let data = try? Data(contentsOf: url) else { continue }
            if data.range(of: needle) != nil { hits.append(url.path); continue }
            if data.count > 6 {
                let body = Data(data.dropFirst(2))
                var capacity = max(4096, body.count * 16)
                while capacity <= (1 << 26) {
                    let dst = UnsafeMutablePointer<UInt8>.allocate(capacity: capacity); defer { dst.deallocate() }
                    let n = body.withUnsafeBytes { raw -> Int in compression_decode_buffer(dst, capacity, raw.bindMemory(to: UInt8.self).baseAddress!, body.count, nil, COMPRESSION_ZLIB) }
                    if n > 0 && n < capacity { if Data(bytes: dst, count: n).range(of: needle) != nil { hits.append(url.path) }; break }
                    if n == 0 { break }
                    capacity *= 4
                }
            }
        }
        return hits
    }

    // MARK: Per-scenario preparation

    struct Prepared { var s: Scenario; var pristine: URL; var newFiles: URL; var newCommit: String; var steps: [String]; var message: String }

    static func prepare(_ s: Scenario) throws -> Prepared {
        let root = testRoot.appendingPathComponent(s.name.replacingOccurrences(of: " ", with: "-"))
        let pristine = root.appendingPathComponent("pristine/Mirror"), newFiles = root.appendingPathComponent("new-files")
        try FileManager.default.createDirectory(at: pristine.deletingLastPathComponent(), withIntermediateDirectories: true)
        try write(s.new, to: newFiles)
        let m = GitMirror(directory: pristine)
        oldChains[s.name] = []
        for (i, files) in s.oldCommits.enumerated() { oldChains[s.name]!.insert(try m.commit(files: files, message: "old \(i)", at: Date(timeIntervalSince1970: TimeInterval(t0 + i))).commit, at: 0) }
        // a complete run of the helper, to learn the steps and the new commit's id
        let trial = root.appendingPathComponent("trial/Mirror")
        try FileManager.default.createDirectory(at: trial.deletingLastPathComponent(), withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: pristine.path) { try FileManager.default.copyItem(at: pristine, to: trial) }
        let message = "new state"
        let run = try runHelper(s.mode, mirror: trial, files: newFiles, message: message, killAt: -1)
        guard let result = run.result, let commit = result.split(separator: " ").dropFirst().first else { throw Failure("the complete helper run printed no commit: \(run)") }
        return Prepared(s: s, pristine: pristine, newFiles: newFiles, newCommit: String(commit), steps: run.points, message: message)
    }

    /// Fresh copy of the old state for one kill.
    static func freshRun(_ p: Prepared, _ tag: String) throws -> (root: URL, mirror: URL) {
        let root = testRoot.appendingPathComponent(p.s.name.replacingOccurrences(of: " ", with: "-")).appendingPathComponent("run-\(tag)")
        try? FileManager.default.removeItem(at: root)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let mirror = root.appendingPathComponent("Mirror")
        if FileManager.default.fileExists(atPath: p.pristine.path) { try FileManager.default.copyItem(at: p.pristine, to: mirror) }
        return (root, mirror)
    }

    /// The next timer tick after a kill: the same commit again, in this process. Then the mirror must be the new state and hold nothing that was deleted.
    static func recoverAndCheck(_ p: Prepared, root: URL, mirror: URL) throws -> [String] {
        var problems: [String] = []
        let date = Date(timeIntervalSince1970: TimeInterval(t0 + 100))
        let m = GitMirror(directory: mirror)
        if p.s.rebuilds { try m.erase(keeping: p.s.new, message: p.message, at: date) } else { try m.commit(files: p.s.new, message: p.message, at: date) }
        let final = observe(mirror, p.s, newCommit: p.newCommit)
        if final != .new { problems.append("after the next commit the mirror is \(final), not the new state") }
        for name in GitMirror.rebuildFolders(beside: mirror) { problems.append("\(name) is still there after the next save") }
        if FileManager.default.fileExists(atPath: mirror.appendingPathComponent(GitMirror.journalName).path) { problems.append("the journal is still there after the next save") }
        // a kill during an object's write leaves `objects/xx/tmp_<uuid>`, which git calls garbage; the next commit (by a new process, as here) removes it
        let counts = String(decoding: git(mirror, ["count-objects", "-v"]).out, as: UTF8.self)
        if !counts.contains("garbage: 0") { problems.append("git finds garbage in the objects after the next commit: \(counts.split(separator: "\n").filter { $0.contains("garbage") })") }
        if p.s.rebuilds {
            let holders = filesHolding(secret, under: root)
            if !holders.isEmpty { problems.append("deleted text is still on disk after the next commit: \(holders.map { String($0.dropFirst(root.path.count)) })") }
        }
        return problems
    }

    // MARK: The tests

    @Test("Killed at every step of a commit or a rebuild, the mirror is exactly the old state or exactly the new one, and the next commit finishes the job")
    func killAtEveryStep() throws {
        defer { try? FileManager.default.removeItem(at: Self.testRoot) }
        var report: [String] = []
        var failures: [String] = []
        for s in Self.scenarios() {
            let p = try Self.prepare(s)
            #expect(p.steps.count >= 10, "the helper listed only \(p.steps.count) steps for \(s.name)")
            var seen: [String: Int] = [:]
            for k in 0..<p.steps.count {
                let (root, mirror) = try Self.freshRun(p, "k\(k)")
                var zeroProblem: String?
                let run = try Self.runHelper(s.mode, mirror: mirror, files: p.newFiles, message: p.message, killAt: k) { label in
                    guard label == "zero.allZeroed" else { return }
                    // the old copy must be all zeros here, before the full flush and long before the folder is removed
                    let beside = GitMirror.rebuildFolders(beside: mirror)
                    guard beside.count == 1 else { zeroProblem = "at zero.allZeroed the folders beside the mirror are \(beside)"; return }
                    let old = root.appendingPathComponent(beside[0])
                    var nonZero = 0, total = 0
                    if let w = FileManager.default.enumerator(at: old, includingPropertiesForKeys: [.isRegularFileKey]) {
                        for case let url as URL in w where (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
                            total += 1
                            if let d = try? Data(contentsOf: url), d.contains(where: { $0 != 0 }) { nonZero += 1 }
                        }
                    }
                    if total == 0 || nonZero > 0 { zeroProblem = "at zero.allZeroed \(nonZero) of \(total) old files still hold bytes" }
                }
                guard run.diedBySIGKILL, let label = run.killedAt else { failures.append("\(s.name) step \(k): the helper was not killed at a step (\(run))"); continue }
                seen[label, default: 0] += 1
                if let zeroProblem { failures.append("\(s.name) step \(k) \(label): \(zeroProblem)") }
                let observed = Self.observe(mirror, s, newCommit: p.newCommit)
                switch observed {
                case .new: break
                case .old: break
                case .absent where s.oldCommits.isEmpty, .noRef where s.oldCommits.isEmpty: break      // nothing was committed before, and nothing has been yet
                case .absent, .noRef: failures.append("\(s.name) step \(k) \(label): the mirror is \(observed)")
                case .bad(let why): failures.append("\(s.name) step \(k) \(label): not old, not new: \(why)")
                }
                let problems = try Self.recoverAndCheck(p, root: root, mirror: mirror)
                for pr in problems { failures.append("\(s.name) step \(k) \(label): \(pr)") }
                try? FileManager.default.removeItem(at: root)
            }
            report.append("\(s.name): \(p.steps.count) kill points, labels \(seen.sorted { $0.key < $1.key }.map { "\($0.key) x\($0.value)" }.joined(separator: ", "))")
        }
        print(report.joined(separator: "\n"))
        #expect(failures.isEmpty, Comment(rawValue: "\(failures.count) problems, first 12:\n" + failures.prefix(12).joined(separator: "\n")))
    }

    /// Extra coverage, not the guard: where a kill lands depends on how busy the machine is, so how many trials land in the middle of a commit is only
    /// reported. The pass/fail assertion is the invariant, which must hold wherever the kill lands, so a different spread cannot make this test fail by itself.
    /// The guard is `killAtEveryStep`, which kills at every labelled step deterministically.
    @Test("Killed at arbitrary moments (not at named steps), the same holds")
    func killAtArbitraryMoments() throws {
        defer { try? FileManager.default.removeItem(at: Self.testRoot) }
        var failures: [String] = []
        var killedRunning = 0, trials = 0                       // informational only: printed, never asserted
        let delays: [UInt32] = [0, 100, 300, 600, 1000, 1500, 2200, 3000, 4000, 5500, 7500, 10_000, 14_000, 20_000, 30_000, 45_000]
        for s in [Self.scenarios()[0], Self.scenarios()[2], Self.scenarios()[3]] {
            let p = try Self.prepare(s)
            for (i, delay) in delays.enumerated() {
                let (root, mirror) = try Self.freshRun(p, "t\(i)")
                trials += 1
                if try Self.runHelperAndKillAfter(s.mode, mirror: mirror, files: p.newFiles, message: p.message, delayMicroseconds: delay) { killedRunning += 1 }
                let observed = Self.observe(mirror, s, newCommit: p.newCommit)
                switch observed {
                case .old, .new: break
                case .absent where s.oldCommits.isEmpty, .noRef where s.oldCommits.isEmpty: break
                case .absent, .noRef: failures.append("\(s.name) delay \(delay) us: the mirror is \(observed)")
                case .bad(let why): failures.append("\(s.name) delay \(delay) us: not old, not new: \(why)")
                }
                for pr in try Self.recoverAndCheck(p, root: root, mirror: mirror) { failures.append("\(s.name) delay \(delay) us: \(pr)") }
                try? FileManager.default.removeItem(at: root)
            }
        }
        print("arbitrary-moment kills: \(trials) trials, \(killedRunning) killed while the commit was still running (informational: depends on machine load)")
        #expect(failures.isEmpty, Comment(rawValue: "\(failures.count) problems, first 12:\n" + failures.prefix(12).joined(separator: "\n")))
    }

    @Test("A commit killed at any step does not stop a later erase from removing the text from every file")
    func eraseAfterKilledCommit() throws {
        defer { try? FileManager.default.removeItem(at: Self.testRoot) }
        // Old state holds the text that will be deleted. An ordinary commit (one entry edited) is killed at each of its steps; then the entry is deleted for good.
        var edited = Self.withSecret(Self.base()); edited["entries/e1.md"] = Data("Chapter 1, edited.\n".utf8)
        let s = Scenario(name: "ordinary commit, then a purge", oldCommits: [Self.withSecret(Self.base())], new: edited, rebuilds: false)
        let p = try Self.prepare(s)
        let purged = Self.base()
        var failures: [String] = []
        for k in 0..<p.steps.count {
            let (root, mirror) = try Self.freshRun(p, "k\(k)")
            let run = try Self.runHelper("commit", mirror: mirror, files: p.newFiles, message: p.message, killAt: k)
            guard run.diedBySIGKILL, let label = run.killedAt else { failures.append("step \(k): the helper was not killed at a step"); continue }
            try GitMirror(directory: mirror).erase(keeping: purged, message: "purged", at: Date(timeIntervalSince1970: TimeInterval(Self.t0 + 200)))
            let holders = Self.filesHolding(Self.secret, under: root)
            if !holders.isEmpty { failures.append("killed at \(label) (step \(k)): the deleted text is still in \(holders.map { String($0.dropFirst(root.path.count)) })") }
            let log = Self.git(mirror, ["log", "--format=%H"]), fsck = Self.git(mirror, ["fsck", "--full", "--strict"])
            if log.status != 0 || String(decoding: log.out, as: UTF8.self).split(separator: "\n").count != 1 { failures.append("killed at \(label) (step \(k)): after the purge the mirror is not one commit") }
            if fsck.status != 0 { failures.append("killed at \(label) (step \(k)): fsck after the purge: \(fsck.err.prefix(200))") }
            for name in GitMirror.rebuildFolders(beside: mirror) { failures.append("killed at \(label): \(name) left behind") }
            try? FileManager.default.removeItem(at: root)
        }
        #expect(failures.isEmpty, Comment(rawValue: "\(failures.count) problems, first 12:\n" + failures.prefix(12).joined(separator: "\n")))
    }

    @Test("Text that was new in a killed save, and deleted before the next one, is in no file after that next save, wherever the kill landed")
    func textOfAKilledSaveDoesNotStay() throws {
        defer { try? FileManager.default.removeItem(at: Self.testRoot) }
        // The person writes a page, the save is killed, they delete the page, and the app saves again. No commit ever held the page unless the ref moved.
        let s = Scenario(name: "a page that is written and deleted", oldCommits: [Self.base()], new: Self.withSecret(Self.base()), rebuilds: false)
        let p = try Self.prepare(s)
        var failures: [String] = [], landed = 0
        for k in 0..<p.steps.count {
            let (root, mirror) = try Self.freshRun(p, "k\(k)")
            let run = try Self.runHelper("commit", mirror: mirror, files: p.newFiles, message: p.message, killAt: k)
            guard run.diedBySIGKILL, let label = run.killedAt else { failures.append("step \(k): the helper was not killed at a step"); continue }
            // an app that never deletes for good
            let r = try GitMirror(directory: mirror).commit(files: Self.base(), message: "next", at: Date(timeIntervalSince1970: TimeInterval(Self.t0 + 200)))
            if r.committed { landed += 1; continue }                             // the ref had moved: the page is part of the history, as it should be
            let holders = Self.filesHolding(Self.secret, under: root)
            if !holders.isEmpty { failures.append("killed at \(label) (step \(k)): the page is still in \(holders.map { String($0.dropFirst(root.path.count)) })") }
            if r.leftoversRemain { failures.append("killed at \(label) (step \(k)): the next save says something is left") }
            if Self.observe(mirror, s, newCommit: p.newCommit) != .old { failures.append("killed at \(label) (step \(k)): the mirror is not as it was") }
            try? FileManager.default.removeItem(at: root)
        }
        #expect(landed == 2, "only a kill after the ref moved (ref.renamed, commit.done) leaves the page in the history; got \(landed)")
        #expect(failures.isEmpty, Comment(rawValue: "\(failures.count) problems, first 12:\n" + failures.prefix(12).joined(separator: "\n")))
    }

    /// Checks the order of the labelled steps only (what `crashHook` reports). That the flushes happen between them, and that each rename is the single
    /// `rename(2)` the documentation says, is checked in `FlushAndOrderTests`, which sees every flush and every rename.
    @Test("The labelled steps come in the order docs/CRASH_SAFETY.md lists them (labels only; the flushes are checked in FlushAndOrderTests)")
    func labelledStepsAreInTheListedOrder() throws {
        defer { try? FileManager.default.removeItem(at: Self.testRoot) }
        func first(_ steps: [String], _ label: String) -> Int? { steps.firstIndex(of: label) }
        func last(_ steps: [String], _ label: String) -> Int? { steps.lastIndex(of: label) }
        for s in Self.scenarios() {
            let steps = try Self.prepare(s).steps
            // every object is written whole under a temporary name before any gets its own, and the journal is written between the two
            let written = steps.filter { $0.hasPrefix("object.") && $0.hasSuffix(".tempWritten") }, named = steps.filter { $0.hasPrefix("object.") && $0.hasSuffix(".renamed") }
            #expect(!written.isEmpty && written.count == named.count, Comment(rawValue: s.name))
            let lastWritten = try #require(steps.lastIndex { $0.hasSuffix(".tempWritten") && $0.hasPrefix("object.") }), firstNamed = try #require(steps.firstIndex { $0.hasSuffix(".renamed") && $0.hasPrefix("object.") })
            #expect(lastWritten < firstNamed, "\(s.name): an object got its name before every object was written")
            if s.rebuilds { #expect(first(steps, "journal.written") == nil) } else { let journal = try #require(first(steps, "journal.written")); #expect(lastWritten < journal && journal < firstNamed, Comment(rawValue: s.name)) }
            #expect(steps.first == "\(s.mode).start", Comment(rawValue: s.name))
            if !s.rebuilds {
                let lastObject = try #require(last(steps, "object.commit.renamed")), objectsDone = try #require(first(steps, "commit.objectsDone"))
                let refTemp = try #require(first(steps, "ref.tempWritten")), flushed = try #require(first(steps, "ref.flushed")), moved = try #require(first(steps, "ref.renamed"))
                #expect(lastObject < objectsDone && objectsDone < refTemp && refTemp < flushed && flushed < moved, "\(s.name): objects, then the ref written, flushed, moved: \(steps)")
                #expect(Array(steps.suffix(2)) == ["ref.renamed", "commit.done"], Comment(rawValue: s.name))
            } else {
                let moved = try #require(first(steps, "ref.renamed")), built = try #require(first(steps, "rebuild.freshBuilt")), swapped = try #require(first(steps, "rebuild.swapped"))
                let swapFlushed = try #require(first(steps, "rebuild.swapFlushed")), firstZero = try #require(first(steps, "zero.file")), allZeroed = try #require(first(steps, "zero.allZeroed"))
                let flushed = try #require(first(steps, "zero.flushed")), removed = try #require(first(steps, "zero.removed")), done = try #require(first(steps, "rebuild.done"))
                #expect(moved < built && built < swapped && swapped < swapFlushed && swapFlushed < firstZero, "\(s.name): the new repository is complete and swapped in (and flushed) before anything old is overwritten: \(steps)")
                #expect(firstZero < allZeroed && allZeroed < flushed && flushed < removed && removed < done, "\(s.name): every old file zeroed, then flushed, then removed")
            }
        }
    }
}
#endif
