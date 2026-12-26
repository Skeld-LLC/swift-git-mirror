# swift-git-mirror

A Swift package that keeps a plain-text copy of an app's content as a real Git repository, written directly in Git's own file format. The product and the module are called `GitMirror`.

There is no `git` binary, no libgit2 and no network: Foundation, Compression and CryptoKit only. The tests check with the real git that `git fsck --full --strict` accepts what it writes and that `git log` reads it.

It suits journaling, writing, notes and local-first apps that want:

- their content readable by desktop Git tools,
- every saved version kept,
- a copy that survives the app being killed at any moment,
- and, when the person deletes something for good, a way to take that text off the disk. This gives up the whole history, not only the history of the deleted text.

## What it does not do

- It is a writer, not a Git client: no remotes, no merge, no reading of other people's repositories, no pack files, one branch (`main`).
- It does not run on Linux or Windows.
- It does not encrypt anything. The mirror is plain text on the disk.
- It does not reach copies. A clone with files of its own, a backup or a synced folder keeps what was erased here.
- No power cut has been tested. `docs/CRASH_SAFETY.md` says what is tested and what is only reasoned.

## Install

Add it to your `Package.swift`:

```swift
platforms: [.macOS(.v13), .iOS(.v16)],
dependencies: [
    .package(url: "https://github.com/Skeld-LLC/swift-git-mirror", exact: "0.5.1"),
],
targets: [
    .target(name: "MyApp", dependencies: [.product(name: "GitMirror", package: "swift-git-mirror")]),
]
```

In Xcode: File, Add Package Dependencies, then the same address. Swift 6.1 or later, macOS 13 or iOS 16 or later.

## Platforms

Apple platforms only: it uses `renamex_np`, `F_FULLFSYNC`, Compression and CryptoKit. The whole test suite runs on macOS. On iOS, four tests that need no `git` run in a simulator: they check that an iPhone writes the same commit ids as Git, erases, and refuses a second writer. The kill tests have not run on iOS. It calls none of the functions Apple wants a written reason for, so it needs no privacy manifest.

## Before you start

- **Give the mirror a folder of its own.** `erase` replaces the whole folder. Both `commit` and `erase` refuse a folder that holds anything that is not part of a mirror (`notAMirror`).
- **Keep that folder out of iCloud Drive, Dropbox and the like.** They copy files one by one, so another computer can see half a save, and they keep old versions of what was erased.
- **Erasing reaches this folder only.** A clone made as shown below, a backup (Time Machine included) or a synced copy keeps the old text until it is replaced itself.
- **A save works on the calling thread** and waits for the drive. Call it from a background task, not from the main thread.
- **Spread many files over folders.** Every save writes a new list of each folder that changed, so 5,000 files in one folder cost a 200 KB list per save. `entries/2026-12/<id>.md` costs almost nothing.

## Use

```swift
import Foundation
import GitMirror

let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("MyApp/Mirror")
let mirror = GitMirror(directory: folder, authorName: "My App", authorEmail: "app@example.com")
let result = try mirror.commit(files: ["entries/a.md": Data("text".utf8)], message: "Updated: 1 entry", at: Date())
// result.committed, result.commit, result.newObjects, result.leftoversRemain
```

`commit` takes the whole current set of files (path to bytes; paths like `entries/<id>.md`) and writes a commit only if they differ from the last one. It never erases anything: a file that is missing from the set is left out of the new commit, and earlier commits still hold it.

A commit can name its own author, committer and time zone, for an app with more than one person or one that wants local times in `git log`. Without them it is the mirror's author, in UTC:

```swift
try mirror.commit(files: files, message: "Saved", at: Date(), timeZone: .current,
                  author: .init(name: "Ana", email: "ana@example.com"))
```

### Deleting for good

```swift
let result = try mirror.erase(keeping: files, message: "Saved", at: Date())
if !result.oldCopyIsGone { /* tell the person: something of the old copy is still on disk */ }
```

`erase` replaces the whole mirror with one fresh commit of `files`, then overwrites the old copy with zeros and removes it. Text that is not in `files` is in no file under the folder or beside it. Every earlier version is given up on purpose.

- Call it when the person deletes something for good. It is done when it returns. If the app is killed before that, call it again: until then the text may still be there.
- It never reads the old copy, so it also works on a mirror that is damaged or packed.
- With no files at all it throws `nothingToKeep`, because that is what an app passes when its database failed to load. Pass `evenIfEmpty: true` if it is meant.
- Zeros overwrite the file, not necessarily the same place on a solid-state drive. FileVault is what protects against someone taking the drive apart.

An app that does not keep track of deletions can compare with the last commit. `paths()` gives its file names, and `data(_:)` reads one file, such as an index of ids for text deleted from inside a file that is still there:

```swift
let gone = try !mirror.paths().isSubset(of: files.keys)
    || !ids(in: mirror.data("manifest.json")).isSubset(of: ids(in: files["manifest.json"]))
if gone { try mirror.erase(keeping: files, message: "Saved", at: Date()) } else { try mirror.commit(files: files, message: "Saved", at: Date()) }
```

### Reading the history back

```swift
for save in try mirror.versions(of: "entries/a.md", limit: 20) {     // the saves in which this file was new or changed, newest first
    let then = try mirror.data("entries/a.md", at: save.id)          // its bytes as they were
}
```

`history(limit:)` lists every save, `head()` is the newest one (nil if there is none yet), and `paths(at:)` and `data(_:at:)` read any of them. Without `at:` they read the newest.

### Files that need not be read

`commit(files: [String: MirrorFile], message:at:)` takes files whose bytes are read only if they changed. A `MirrorFile` has a `stamp` (anything that changes whenever the bytes would: a content hash, a version number, a row's changing columns) and a `read` closure. If the stamp is the one this `GitMirror` remembers for that path from its last successful save, and the last commit still holds that blob, `read` is never called.

```swift
let file = MirrorFile(stamp: listed.stamp) {
    let row = try store.readRow(id)                       // the bytes and ...
    return (Data(row.text.utf8), row.stamp)               // ... the stamp of that same read, made in the same store call
}
```

`read` returns the bytes **and the stamp that describes exactly those bytes**, and that returned stamp is what the mirror remembers, not the stamp the file was listed with. If the source is edited between the listing and the read and then edited back, the listing's stamp would match bytes the mirror does not hold. Return `nil` as the stamp to say "do not remember this one". Stamps live in memory only, so a new `GitMirror` reads everything at its first save, and checks each file it already has on disk once. `erase` reads every file it keeps.

The closures may read the mirror. A save from inside one is refused (`nestedSave`).

## Opening the mirror with desktop Git

The mirror is a **bare** repository (no working folder). Point Git at it, or clone it:

```bash
git --git-dir path/to/Mirror log --stat
git clone --no-local path/to/Mirror ~/Desktop/mirror-copy
```

Keep `--no-local`: it gives the clone files of its own, so `erase` does not reach them. Without it, git lets a clone on the same disk share the mirror's files. The next `erase` then overwrites them with zeros, and the clone is broken.

Do not commit into the mirror itself or rename its branch: this package is its only writer.

## If someone runs `git gc`

This package reads and writes loose objects and a loose ref only. `git gc` or `git repack` moves the history into a pack file (and `main` into `packed-refs`). The next `commit` then throws `MirrorError.packed` and writes nothing, so no history is lost. New mirrors set `gc.auto = 0`, so git does not pack them on its own.

To unpack a mirror and carry on, with the app closed. The round brackets matter: if a step fails, only the steps stop, not your Terminal window.

```bash
(
set -e
cd path/to/Mirror
id=$(git --git-dir . rev-parse main)
mkdir ../packs-moved-aside
mv objects/pack/* ../packs-moved-aside/
for p in ../packs-moved-aside/*.pack; do git --git-dir . unpack-objects -q < "$p"; done
printf '%s\n' "$id" > refs/heads/main
rm -f packed-refs
git --git-dir . fsck --strict
rm -rf ../packs-moved-aside
)
```

The test `unpackRecovers` runs exactly these lines.

## Behavior worth knowing

- **A kill at any moment leaves a valid repository.** Objects are written first and the ref is replaced last, in one step. An erase exchanges the new and the old repository in one step too (two steps with a gap between them on a volume that cannot). `docs/CRASH_SAFETY.md` says which of this is tested by killing a real process, which by checking every flush and rename, and which is only reasoned. **No power cut has been tested.**
- **A save that does not finish takes its text with it.** If a save throws, what it wrote is removed at once. If the process is killed, the next save removes it: a small file, `gitmirror.saving`, lists the new objects until the ref has moved.
- **Damage is reported or repaired, never taken for "empty".** Every object read back has its size, checksum and SHA-1 checked. If a damaged object is one the app is saving anyway, the save writes it again. If not, `damaged` names it, and nothing is built on top of it.
- **What a save cleans up.** Its own temporary files (`main.tmp-<uuid>`, `HEAD.tmp-<uuid>`, `config.tmp-<uuid>`, `objects/xx/tmp_<uuid>`) and its own rebuild folders beside the mirror (`<mirror>.gitmirror-rebuild-<uuid>`). Nothing that merely looks similar.
- **`committed: true` does not mean "on the drive".** The objects and the ref are flushed, the folder entries are not. A last commit lost to a power cut is made again at the next save.
- **One writer at a time.** Safe to call from any thread of one process. If another `GitMirror` or another process is saving to the same folder, a save throws `busy` and changes nothing.
- **It only grows.** Every version of every file is a file of its own, compressed, and at least 4 KB on disk. Nothing packs them. `erase` starts over.

## Limits

- Each file is held whole in memory while it is written, and can be at most 1 GB (`fileTooLarge`).
- Every file has mode 100644: no executable bit, no symbolic links.

## Errors

`MirrorError` has one case for each thing an app would do something different about, and each has a sentence a person can read (`localizedDescription`). Errors from the file system come through as `POSIXError` or `CocoaError`.

| Error | What to do |
|---|---|
| `unsafePath`, `pathClash`, `fileTooLarge`, `invalidAuthor`, `invalidDate`, `invalidMessage`, `nestedSave` | Fix the call. Nothing was written |
| `nothingToKeep` | Check that the app's data loaded |
| `notAMirror(found:)` | Choose another folder |
| `busy` | Try again later |
| `noSuchCommit` | That version is gone, for example after an erase |
| `packed`, `noMainBranch(found:)` | Tell the person: a git tool changed the mirror. The history is fine (above) |
| `damaged(object:)` | Tell the person. `erase` starts a fresh mirror from the app's own data |

## Tests

`swift test` on a Mac (it needs `/usr/bin/git` to judge the result; one to two minutes, most of it the kill tests, which run a helper process, `git-mirror-crash-helper`, and SIGKILL it at every step of a commit and an erase). The hooks they use are internal and cost one nil check per step.

Before a version, `scripts/release-checks.sh` runs the whole suite, the kill tests five times with every core busy, and the mutation check (`scripts/mutations.py`: each claim removed in turn; a test must fail). See `docs/RELEASING.md`.

## Changes

See `CHANGELOG.md`.

## License

Copyright Skeld LLC.

This package is under the Mozilla Public License 2.0. The full text is in `LICENSE`.
