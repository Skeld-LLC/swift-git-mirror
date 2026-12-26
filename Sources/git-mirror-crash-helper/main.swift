// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

// Test-only child process for the crash tests (Tests/GitMirrorTests/CrashTests.swift). It saves a folder of files into a mirror, and can stop at the Nth
// step (see GitMirror.crashHook) and wait there to be killed with SIGKILL, so the kill lands at a known step instead of at a lucky moment.
//
//   git-mirror-crash-helper commit|erase <mirror dir> <folder of files> <message> <unix seconds> <kill at>
//     kill at >= 0: print "POINT <n> <label>" at every step; at step n print "BLOCKED" and wait forever
//     kill at  -1 : print every step, run to the end
//     kill at  -2 : print "READY" just before saving, then nothing; run to the end (the parent kills it after a delay)
//     kill at  -3 : print "BLOCKED" at the first step and wait for a line on standard input, then run to the end (the lock tests)
// Prints "RESULT <commit>" and "DONE" at the end, or "ERROR <error>". Debug builds only (it reaches into the package with @testable).
#if DEBUG
import Foundation
@testable import GitMirror

final class StepCounter: @unchecked Sendable { var next = 0 }

let args = CommandLine.arguments
guard args.count == 7, ["commit", "erase"].contains(args[1]) else { FileHandle.standardError.write(Data("usage: see the top of main.swift\n".utf8)); exit(64) }
let mirrorDir = URL(fileURLWithPath: args[2]), filesDir = URL(fileURLWithPath: args[3])
let message = args[4], date = Date(timeIntervalSince1970: TimeInterval(args[5]) ?? 0), killAt = Int(args[6]) ?? -1

var files: [String: Data] = [:]
let filesRoot = filesDir.resolvingSymlinksInPath().path            // /var and /private/var are the same folder; compare like with like
if let walker = FileManager.default.enumerator(at: filesDir.resolvingSymlinksInPath(), includingPropertiesForKeys: [.isRegularFileKey]) {
    for case let url as URL in walker where (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
        files[String(url.resolvingSymlinksInPath().path.dropFirst(filesRoot.count + 1))] = try Data(contentsOf: url)
    }
}

if killAt == -2 { print("READY"); fflush(nil) } else {
    let counter = StepCounter()
    GitMirror.crashHook = { label in
        let n = counter.next; counter.next += 1
        if killAt == -3 { if n == 0 { print("BLOCKED"); fflush(nil); _ = readLine() }; return }
        print("POINT \(n) \(label)"); fflush(nil)
        if n == killAt { print("BLOCKED"); fflush(nil); while true { sleep(1000) } }
    }
}
let mirror = GitMirror(directory: mirrorDir, authorName: "Mirror Tests", authorEmail: "tests@example.invalid")
do {
    let commit = args[1] == "erase" ? try mirror.erase(keeping: files, message: message, at: date).commit : try mirror.commit(files: files, message: message, at: date).commit
    print("RESULT \(commit)")
} catch { print("ERROR \(error)") }
print("DONE"); fflush(nil)
#else
print("The crash helper is for debug builds only.")
#endif
