# Changelog

0.5.1 is the first public version. The versions before it were used in our own apps and can't be downloaded. Their entries stay because the reasons behind the code are in them.

## 0.5.1 (Dec 26, 2026)

- The first public version, under the Mozilla Public License 2.0.
- The code is the same as in 0.5.0, apart from the license notice at the top of each source file and script and the wording of a few comments.
- **The README's clone command could cost someone their history.** It was a plain `git clone`, and on the same disk git lets such a clone share the mirror's files. The next `erase` overwrote them with zeros, and the clone was broken. The command is now `git clone --no-local`, which gives the clone files of its own.
- The README's unpack steps end with `rm -rf`. In a terminal, `rm -r` asked about each write-protected pack file, and a "no" left the old history beside the mirror. The test `unpackRecovers` runs the same steps, so its script has the same change. No other test was changed, and none was removed.
- README: how to install the package, what it does not do, and the license. It asks for Swift 6.1, because the code did not compile with Swift 6.0.3 on Linux.
- Checked for this version, on a Linux copy with stand-ins for four Apple pieces: 92 tests, the kill tests five times under load, and the mutation check. `scripts/release-checks.sh` has not been run on a Mac for this version.

## 0.5.0 (Dec 22, 2026)

Fixes from a design review and a code review of 0.4.0.

### Breaking
- **Saving and erasing are two calls.** `commit` only ever adds. `erase(keeping:message:at:)` is the one way to lose history. `GitMirror.Deletions`, the `deletions:` parameters and `CommitResult.rebuilt` are gone. `erase` throws `nothingToKeep` for an empty set unless it is told `evenIfEmpty: true`, and its result says whether the old copy is really gone (`oldCopyIsGone`).
- **The folder must be the mirror's own.** `commit` and `erase` throw `notAMirror(found:)` for a folder that holds anything else. 0.4.0 wrote into any folder, and a purge erased whatever was in it.
- **`Mirror.old` and `Mirror.new` beside the mirror are left alone.** 0.4.0 erased any folders with those names at every commit. Rebuilds now use `<mirror>.gitmirror-rebuild-<uuid>`. If 0.4.0 or earlier was cut off in the middle of a purge, its `.old` or `.new` folder stays: an app that moves to this version removes them itself, once, if it knows that they are not the person's.
- **Reading.** `head()`, `paths()` and `data(_:)` replace `currentCommit()`, `pathsInHead()` and `dataInHead(_:)`. `head()` is nil when there is no commit yet; the error `noCommit` is gone. `CommitResult.commit` is no longer optional.
- **`MirrorError`.** `corrupt` is now `damaged(object:)`, which names what is damaged, or `noSuchCommit(id)` for an id the app passed in. New: `fileTooLarge`, `invalidMessage`, `nothingToKeep`, `notAMirror`, `busy`, `nestedSave`, `noMainBranch`.

### Moving an app from 0.3.0 or 0.4.0
```swift
// 0.4.0
let mirror = GitMirror(directory: dir, authorName: "…", authorEmail: "…", deletions: .purgeIfFilesAreGone)
try mirror.commit(files: files, message: message, at: date, deletions: idsGone ? .purge : nil)
// 0.5.0, same behavior
let mirror = GitMirror(directory: dir, authorName: "…", authorEmail: "…")
if try idsGone || !mirror.paths().isSubset(of: files.keys) {
    let erased = try mirror.erase(keeping: files, message: message, at: date)
    if !erased.oldCopyIsGone { /* tell the person */ }
} else {
    try mirror.commit(files: files, message: message, at: date)
}
```
A mirror written by an earlier version is read and continued as it is.

### Fixed
- **Text of a save that never finished could stay on disk for good.** A page written and deleted around a kill, or around a save that threw, stayed in a loose object that no commit named, so no purge looked for it. A save that throws now removes what it wrote, and the next save after a kill undoes the cut-off one from a small journal (`gitmirror.saving`).
- **A purge could leave text behind without saying so.** Write-protected objects (what `git unpack-objects` leaves) were not overwritten, a mirror behind a symbolic link kept its old folder, and a folder that could not be removed was not reported. All three are handled, and the result says what happened.
- **A purge was refused on a damaged or packed mirror**, just when it is needed. `erase` never reads the old copy.
- **An unreadable ref or a renamed branch was read as "no commit yet"**, and the next save started a second history. Now `damaged` or `noMainBranch`.
- **A damaged object was never repaired**, even when the app had the same bytes in hand: the file was there, so it was skipped. Existing objects are now checked once per `GitMirror` and written again if they are damaged.
- **Names git rejects** (`.GIT`, `git~1`, `.git` with invisible characters or trailing dots) are refused, and a name that starts with a combining accent no longer hides the slash before it. The same mistake in reading made some messages and author names unreadable (`history` threw).
- **A message with a NUL** is refused before anything is committed. Git rejects such a commit.
- **Files between 128 MB and 1 GB** could be written and not read back. Larger ones are now refused by name.
- **Two processes, or two `GitMirror`s, on one folder**: the second gets `busy` instead of overwriting the first one's work.
- A ref is no longer moved if it could not be flushed, and a drive that does not support `F_FULLFSYNC` gets `fsync` instead.
- The bounds check of a cut-short tree entry was one byte short.

### Added
- `versions(of:limit:)`: the saves in which one file was new or changed.
- `Commit` is `Identifiable` and `Hashable`, and every `MirrorError` has a sentence for the person.
- A save from inside the closures of a save is refused (`nestedSave`) instead of hanging. Reading there works.

### Not changed
- The bytes: the same files, message, date and author give the same commit id as in 0.4.0. No new flush except one for the journal.

### Tests
- 92 tests (61 before). New: `PortableTests`, which also run on an iPhone simulator, `SaveAndEraseTests`, a kill test for text of a save that never finished, and two tests of an erase that is disturbed.
- Changed, because the API did: tests of `.purge` and `.purgeIfFilesAreGone` call `erase`; `corrupt` became `damaged` or `noSuchCommit`; `noCommit` became `head() == nil`; the expected order of flushes has the journal between writing the objects and naming them; the test of leftovers uses the new folder name and checks that `.old` and `.new` stay; names that only look like ours are tested in `refs/heads`, because in the top folder they now mean "not a mirror". No test was removed.
- `scripts/mutations.py`: 68 rows (35 before), rewritten for the new code.
- The library no longer calls `lstat`, which Apple wants a written reason for in an app's privacy manifest.
- `scripts/release-checks.sh` now fails when a check fails. Before, it always ended with success, and a run that hung counted as a caught mutation.

## 0.4.0 (Dec 16, 2026)

### Added
- **Per-commit author, committer and time zone.** `commit(..., timeZone:author:committer:)`. Each defaults to the mirror's own author and UTC, so existing calls write the same bytes. An author alone is also the committer. The time zone only sets the offset git shows (`-0800`); the instant is `date`. Names are checked as before (`invalidAuthor`). A purge keeps the call's signature.
- **Reading the history.** `history(limit:)` lists the commits on `main`, newest first (id, parents, author, committer, date, offset, message). `data(_:at:)` and `paths(at:)` read any file as it was in any commit. Read only, checked like every read; a damaged commit throws `corrupt` and is never skipped.

### Checked
- The whole suite: 61 tests pass on macOS 15, and the library builds for iOS.
- The kill tests five times under load (every core busy plus a disk writer, load average 19 to 26): all pass. 33 to 39 of 48 arbitrary kills per run landed while a commit was still running.
- The mutation check, now a script (`scripts/mutations.py`, `scripts/release-checks.sh`, the `Release checks` workflow): all 24 crash-safety rows fail tests again on the split source. Ten of the 11 new rows for the signature and the history reader fail tests; the eleventh (a loop in the history) cannot be built without a SHA-1 collision and is listed in `docs/CRASH_SAFETY.md`.

### Tests
- Added: a blob whose bytes are a commit's text is not read as a commit by `history`, `data(_:at:)` or `paths(at:)`. Three mutations of the reader survived without it. No test was changed or removed.

### Not changed
- The write path: the same flushes, renames and order as 0.3.0 (the flush-and-order tests and the kill tests pass unchanged). Default calls write the same bytes as 0.3.0.
- One module. Splitting it into a reader and a writer waits until an app needs the reader alone.

## 0.3.0 (Dec 12, 2026)

### Fixed
- **`git gc` no longer loses history.** After `git gc` or `git repack` on the mirror, 0.2.0 read the missing loose ref as "no commit yet" and started a second history, orphaning the first. Now `commit` and `currentCommit` throw `MirrorError.packed` and write nothing. New mirrors set `gc.auto = 0`; a 0.2.0 mirror whose config was never edited gets it at its next commit. The README gives the steps to unpack a mirror and carry on.
- **Damaged objects are caught.** Reads check the zlib header, the Adler-32, the size and the SHA-1 against the file's name. Errors reading the last commit now stop the commit; 0.2.0 swallowed them and could carry on from damaged data.
- **A file and a folder with the same name** (`a` and `a/b`) are refused with `pathClash` before anything is written. 0.2.0 wrote a tree git rejects.
- **Author and date are checked.** A name or email with a line break, NUL, `<` or `>` throws `invalidAuthor`; a date before 1970, not a number, or past the year 9999 throws `invalidDate`. 0.2.0 wrote commits git rejects, and trapped on a huge date.
- A ref file that is not a commit id is reported as `corrupt` instead of being read as "no commit yet".

### Changed (breaking)
- **Deletion is a choice.** `GitMirror.Deletions`: `.keepHistory` (the new default), `.purgeIfFilesAreGone` (0.2.0's behavior) and `.purge`. Set it in `init(directory:authorName:authorEmail:deletions:)` or per call with `commit(..., deletions:)`.
- **The `manifest.json` ids rule is gone.** It was one app's file format. Use `dataInHead(_:)` to read the last copy of an index file and pass `.purge` (see the README).
- `idsInHead()` is removed; `dataInHead(_:)` replaces it.
- `init` requires `authorName` and `authorEmail` (the old defaults named one app).
- `GitMirror.Result` is now `GitMirror.CommitResult` (it shadowed Swift's `Result`).
- `simulateCrashBeforeRef` and `MirrorError.simulatedCrash` are no longer public.
- New `MirrorError` cases: `packed`, `pathClash`, `invalidAuthor`, `invalidDate`.

### Moving an app from 0.2.0
```swift
// 0.2.0
let mirror = GitMirror(directory: dir)                     // purged when a file or a manifest id was gone
// 0.3.0, same behavior
let mirror = GitMirror(directory: dir, authorName: "…", authorEmail: "…", deletions: .purgeIfFilesAreGone)
let idsGone = !ids(try mirror.dataInHead("manifest.json")).isSubset(of: ids(files["manifest.json"]))
try mirror.commit(files: files, message: message, at: date, deletions: idsGone ? .purge : nil)
```
Catch `MirrorError.packed` and tell the user the mirror needs unpacking (README).

### Other
- New mirrors also set `maintenance.auto = false`, so `git maintenance` does not pack them either.
- The source is split into files by area (`GitMirror`, `Repository`, `Durability`, `Validation`, `Zlib`, `MirrorError`); no behavior change.
- README rewritten: platforms, opening the mirror with desktop Git, the gc recovery, limits, errors.

## 0.2.0
- Files that need not be read (`MirrorFile` with stamps); per-object `fsync`; flush and rename tests; kill tests for three crash windows.

## 0.1.0
- First version: loose objects, `refs/heads/main`, the delete-for-good rebuild.
