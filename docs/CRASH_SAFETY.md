# Crash safety of GitMirror: what is tested, what is reasoned, what is not known

This page describes the code of 0.5.0 and 0.5.1, which is the same.

Every claim is marked **[tested]** (a test fails when the claim is removed from the code; see "Mutation check"), **[documented]** (stated in a manual page we read, named next to it), **[reasoned]** (follows from the code and the documented behavior) or **[unverified]**.

## What is promised

1. After a kill at any moment the mirror is a valid repository: exactly the last finished save, or exactly the new one. **[tested]**
2. The next save finishes the job: no temporary file, no rebuild folder, no journal is left. **[tested]**
3. Text of a save that never finished is in no file after the next save, unless the ref had already moved; then it is part of the history. **[tested]**
4. When `erase` returns with `oldCopyIsGone: true`, text it did not keep is in no file under the mirror or beside it. **[tested]**
5. After a power cut the same should hold for 1. **[reasoned]**, with the gaps listed at the end. No power cut was tested.

## Order of operations

### A save (`commit`)

| # | Step | Hook label | What it guarantees |
|---|------|-----------|--------------------|
| 1 | Check paths, names and date. Check that the folder is a mirror's own. Lock the folder (`flock`). Refuse a packed one | `commit.start` | A refused save has written nothing **[tested]**. The system drops the lock when the process ends, however it ends **[documented]** (flock(2)); a save works right after another process was killed in the middle of one **[tested]** |
| 2 | Clean up: rebuild folders beside the mirror (zeroed, then removed); the objects of a cut-off save, from its journal; `main.tmp-`, `HEAD.tmp-`, `config.tmp-<uuid>`; once per `GitMirror`, `objects/xx/tmp_<uuid>` | | Only these exact names are touched **[tested]** |
| 3 | Read the last commit's file list | | Damage stops the save **[tested]** |
| 4 | For each new object: create `objects/xx/tmp_<uuid>`, write, `fsync` | `object.<type>.tempWritten` | The bytes are with the drive before the object has a name **[tested]** (the call and its result; see "What the tests cannot see") |
| 5 | Write the journal, `gitmirror.saving`, and `fsync` it: the commit this save starts from, the commit it is making, and the new objects | `journal.written` | From here on a cut-off save can be undone **[tested]** |
| 6 | `rename(2)` each object to its name: blobs, then trees, then the commit | `object.<type>.renamed`, then `commit.objectsDone` | A name never refers to a partly written file **[tested]** |
| 7 | Write `main.tmp-<uuid>` beside `refs/`, `F_FULLFSYNC` it | `ref.tempWritten`, `ref.flushed` | Everything flushed before it is permanent when this returns **[documented]** (fcntl(2)). If it fails, the ref does not move **[reasoned]** |
| 8 | `rename(2)` it onto `refs/heads/main` | `ref.renamed` | The mirror goes from the old commit to the new one in one step **[tested]** |
| 9 | Remove the journal | `commit.done` | |

A save that throws between 4 and 8 removes its temporary files and undoes its objects before it returns. **[tested]**

**How a cut-off save is undone.** The next save compares the ref with the journal. If the ref still names the commit the save started from, the listed objects belong to nothing: they are overwritten and removed. If it names the new commit, the save was complete and only the journal is left. If it names a third commit, something else has written here and may use the objects: they stay, and the result says `leftoversRemain`. **[tested]**, all three. An object that replaced a damaged one is not in the journal, because an older commit needs it. **[tested]**

Not done: the folders that received new names are not flushed. So when `commit` returns, the new ref is with the file system and not necessarily on the drive. For a mirror that is harmless (a lost last commit is made again at the next save).

### An erase (`erase`)

| # | Step | Hook label | What it guarantees |
|---|------|-----------|--------------------|
| 1 | Check and lock as above. The old copy is not read, now or later | `erase.start` | Works on a damaged or packed mirror **[tested]** |
| 2 | Remove rebuild folders of an earlier cut-off erase | | |
| 3 | Build the whole new repository in `<mirror>.gitmirror-rebuild-<uuid>`, locked: layout, objects, ref, flushed as above. No journal: a cut-off rebuild is thrown away whole | `rebuild.freshBuilt` after | |
| 4 | Look at the old folder's names again | | A file put there meanwhile stops the erase **[tested]** |
| 5 | Exchange the two folders: `renamex_np`, `RENAME_SWAP` | `rebuild.swapped` | There is never no repository **[tested]**; one step **[documented]** (rename(2)). A volume that cannot do this gets two renames with a gap between them (`rebuild.oldMoved`, `rebuild.freshInPlace`) **[tested]** by pretending |
| 6 | `F_FULLFSYNC` on the parent folder | `rebuild.swapFlushed` | Asked for before anything old is overwritten **[tested]**; that it makes the exchange permanent is **[unverified]** |
| 7 | Overwrite every old file with zeros, `fsync` each, then one `F_FULLFSYNC` | `zero.file` per file, `zero.allZeroed`, `zero.flushed` | Every old file reads as zeros before the first is unlinked **[tested]**. Write-protected files and folders too **[tested]** |
| 8 | Remove the old folder, `F_FULLFSYNC` the parent | `zero.removed`, `rebuild.done` | If any of 7 or 8 failed, `oldCopyIsGone` is false **[tested]** for a folder that cannot be removed |

A kill between 5 and 8 leaves the old text in the rebuild folder. The next save or erase removes it. A kill before 5 leaves the mirror as it was, so the app has to ask again: an erase is done when it returns.

## Three kinds of test

1. **Kill tests** (`CrashTests`). A child process is stopped at each labelled step and killed (SIGKILL), one run per step: 15 + 17 + 37 + 64 kill points over four scenarios (one entry edited; a record added; the first save into an empty folder; an erase), then git judges what is on disk, the next save runs, and git judges again. Two more kill a save at each step and then check that text is gone: once with an erase after it, once with a plain save that no longer has the text. 48 kills at arbitrary moments are extra coverage; how many land inside a save depends on the machine and is printed, not asserted.
2. **Flush and rename tests** (`FlushAndOrderTests`). The save runs in the test's process with a hook on every flush and every rename. The tests check the exact sequence and look at the disk at the moment of each. This catches a flush that was removed, which a kill cannot show.
3. **Everything else** checks one promise at a time with the real git (`git fsck --full --strict`, `git log`, `git cat-file`).

### What the tests cannot see
SIGKILL is not a power cut. After a kill the system still holds everything the process had written; a power cut can lose what the system had accepted and not yet sent to the drive, and the drive may keep later writes while losing earlier ones (fsync(2)). The hooks see that a flush was called and returned 0, not that the drive obeyed.

## What the calls promise (from the manual pages, macOS 15.8.3 and git 2.50.1)

- `fsync(2)`: the data moves to the drive, but "the drive itself may not physically write the data to the platters for quite some time and it may be written in an out-of-order sequence".
- `fcntl(F_FULLFSYNC)`: does the same, "then asks the drive to flush all buffered data to the permanent storage device"; "data that had been fsync'd on the same device before is guaranteed to be persisted when this call returns". HFS, FAT, UDF and APFS. Some external drives ignore it. If a drive refuses it, this package uses `fsync`.
- `rename(2)`: "guarantees that an instance of new will always exist, even if the system should crash in the middle of the operation". It does not say that the rename is on the drive when it returns. `RENAME_SWAP`: "atomically swapped" on file systems that support it.
- git's `core.fsyncMethod=batch` uses the same pattern as steps 4 and 7 of a save (flush each file, then one full flush as the barrier) and "is expected to be as safe as fsync on macOS for repos stored on HFS+ or APFS" (`man git-config`).

## What could differ after a power cut (reasoned, not tested)

- **Folder entries.** Nothing we read says that `fsync` or `F_FULLFSYNC` makes the rename of another file permanent. If the drive kept the ref's rename and lost an object's, the last commit would name a missing object. The next save reports `damaged`; `erase` starts over from the app's data. Whether APFS keeps such steps in order is **[unverified]**.
- **The journal.** For the same reason a power cut could keep an object's name and lose the journal. That object's text would stay until the next erase.
- **The exchange in an erase.** If the zeros were kept and the exchange lost, the mirror would be the old repository with zeroed files. Reads and saves then report `damaged` and never build on it, and `erase` starts over **[tested]** with zeroed files.
- **Zeroing** overwrites the file through the file system. APFS or a solid-state drive may keep the old blocks (**[unverified]**). FileVault is what protects those.

## Mutation check

`scripts/mutations.py` holds 68 mutations. Each removes or reverses one claim of this page, of the README or of a check in the code; a test must fail. On Dec 26, 2026 all 68 were run on a Linux copy of the package with stand-ins for the four Apple pieces (Compression, CryptoKit, `renamex_np`, `F_FULLFSYNC`): 67 were caught, every one by the quick suites. The run on macOS belongs to the release checks and has not been made for this code.

One survives: **H11**, the guard against a loop in the history. No test can build a loop: a commit names its parent by the SHA-1 of the parent's bytes, and every object read is checked against its name, so a loop needs a SHA-1 collision. The guard stays as a defense. **[reasoned]**

The rows, by letter: C the ref, the exchange and the layout files; L leftovers; S stamps; F flushes; H signatures and the history reader; N what is new in 0.5.0 (the journal, the folder checks, the lock, damaged and unusual repositories, erase, names and messages).

## Unverified, in one list

1. Power-cut behavior of any step (never produced).
2. Whether APFS keeps metadata steps (renames, creates) in order with the data of other files.
3. Whether `F_FULLFSYNC` on a folder makes the folder's entries permanent on APFS.
4. Whether zeros overwrite the same physical blocks.
5. A volume that really cannot `RENAME_SWAP`, or that has no `flock` (some network drives; the mirror is then used without a lock).
6. A flush that fails: the code handles it, and no test makes one fail.
7. The cost of a save on a drive other than the internal one of the Mac it was first measured on. There, with about 2,000 objects, a first save or an erase took 1 to 2 seconds, one changed entry about 70 ms, and the flush per object cost between nothing measurable and 10 percent (measured on 0.2.0; the check of existing objects at a `GitMirror`'s first save is new since then and was not measured).
