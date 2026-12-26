#!/usr/bin/env python3
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

"""The mutation check (docs/CRASH_SAFETY.md, "Mutation check").

Each mutation removes or reverses one claim the docs make, by exact text replacement in the source. `apply <id>` edits the
working tree and exits non-zero if any edit's text is not found exactly once (the source moved: fix the mutation, never skip it).
`list` prints the ids. `check` tries every edit without writing anything. Restore with `git checkout -- Sources`.

Rows C, L, S and F are the crash-safety rows (first run 2026-12-08 on 0.2.0, rewritten for the save and erase of 0.5.0).
Rows H are the per-commit signature and the history reader (0.4.0). Rows N are new in 0.5.0.
"""
import sys
from pathlib import Path

G = "Sources/GitMirror/GitMirror.swift"
O = "Sources/GitMirror/Folder.swift"
R = "Sources/GitMirror/Repository.swift"
D = "Sources/GitMirror/Durability.swift"
H = "Sources/GitMirror/History.swift"
V = "Sources/GitMirror/Validation.swift"
Z = "Sources/GitMirror/Zlib.swift"

REF_MOVE = '        try Self.replace(temp, with: root.appendingPathComponent("refs/heads/main"), why: "ref")'
REF = 'let headRef = root.appendingPathComponent("refs/heads/main"); '
REF_FLUSH = ('        let fd = open(temp.path, O_RDONLY | O_CLOEXEC)\n        guard fd >= 0 else { throw Self.lastPOSIXError() }\n        let rc = Self.fullSyncFile(fd, "ref")\n        close(fd)\n'
             '        guard rc == 0 else { try? fm.removeItem(at: temp); throw POSIXError(.EIO) }          // not on the drive: the ref must not name what may not be there\n'
             '        Self.point("ref.flushed")\n')
SWAP_FLUSH = '                Self.flushDirectory(parent, "dir.swap")          // the swap is on the drive before the old copy\'s bytes are overwritten\n'
FALLBACK_FLUSH = '        Self.point("rebuild.freshInPlace")\n        Self.flushDirectory(parent, "dir.swap")\n'
SWEEP = 'for folder in [root, root.appendingPathComponent("refs/heads")] {'
STAMP = "            if let readStamp { remembered[path] = (readStamp, id) }          // the stamp"
RENAME_LOOP = ('        for object in pending {\n            try Self.replace(object.temp, with: objectURL(object.id), why: "object")')

MUTATIONS = {
    # The ref
    "C1": ("ref temp file inside refs/heads",
           [(R, 'let temp = root.appendingPathComponent("main.tmp-\\(UUID().uuidString)")',
                'let temp = root.appendingPathComponent("refs/heads/main.tmp-\\(UUID().uuidString)")')]),
    "C2a": ("ref: remove, label, FileManager.moveItem (the 0.1.0 code)",
            [(R, REF_MOVE, '        ' + REF + 'try? fm.removeItem(at: headRef); Self.point("ref.removed"); try fm.moveItem(at: temp, to: headRef)')]),
    "C2b": ("ref: remove then moveItem, no label",
            [(R, REF_MOVE, '        ' + REF + 'try? fm.removeItem(at: headRef); try fm.moveItem(at: temp, to: headRef)')]),
    "C2c": ("ref: remove then rename(2)",
            [(R, REF_MOVE, '        ' + REF + 'try? fm.removeItem(at: headRef);' + REF_MOVE.lstrip(' '))]),
    # The swap of an erase
    "C3a": ("erase: no exchange, the two-rename fallback always",
            [(G, "        if !swapUnavailable {", "        if false && !swapUnavailable {")]),
    "C3b": ("erase: two FileManager.moveItem calls (the 0.1.0 code)",
            [(G, "        if !swapUnavailable {", "        if false && !swapUnavailable {"),
             (G, "        try Self.moveFolder(root, to: old)", "        try fm.moveItem(at: root, to: old)"),
             (G, "do { try Self.moveFolder(fresh, to: root) }", "do { try fm.moveItem(at: fresh, to: root) }")]),
    "C4": ("HEAD and config written in place",
           [(D, '        let temp = url.deletingLastPathComponent().appendingPathComponent(url.lastPathComponent + ".tmp-\\(UUID().uuidString)")\n'
                '        try writeFlushed(data, to: temp, why: "layout")\n        try replace(temp, with: url, why: "layout")',
                '        try data.write(to: url)')]),
    # Leftovers
    "L1": ("only main.tmp-* removed",
           [(G, 'static let tempFilePrefixes = ["main.tmp-", "HEAD.tmp-", "config.tmp-"]', 'static let tempFilePrefixes = ["main.tmp-"]')]),
    "L2": ("temp names not required to end in a UUID",
           [(G, "for prefix in tempFilePrefixes where name.hasPrefix(prefix) { return UUID(uuidString: String(name.dropFirst(prefix.count))) != nil }",
                "for prefix in tempFilePrefixes where name.hasPrefix(prefix) { return true }")]),
    "L3": ("refs/heads not swept", [(G, SWEEP, "for folder in [root] {")]),
    "L4": ("objects tmp_ never swept", [(G, "        if !objectTempsSwept {", "        if false {")]),
    "L5": ("rebuild folders not removed by the next save", [(G, "        var clean = removeRebuildFolders()\n", "        var clean = true\n")]),
    "L6": ("a rebuild folder's name need not end in a UUID", [(G, " && UUID(uuidString: String(name.dropFirst(prefix.count))) != nil {\n            let url = parent", " {\n            let url = parent")]),
    "L7": ("a rebuild folder is removed whatever it holds", [(G, ", names.allSatisfy(Self.isMirrorFileName) else { clean = false; continue }", ", !names.isEmpty else { clean = false; continue }")]),
    # Stamps
    "S1": ("the listing's stamp is remembered, not the read's",
           [(G, STAMP, "            if let s = file.stamp { _ = readStamp; remembered[path] = (s, id) }          // the stamp")]),
    "S2": ("a stamp is trusted whatever the last commit holds", [(G, "k.stamp == stamp, head[path] == k.blob, objectExists(k.blob) {", "k.stamp == stamp, objectExists(k.blob) {")]),
    "S3": ("a stamp is trusted though the object is gone", [(G, "head[path] == k.blob, objectExists(k.blob) {", "head[path] == k.blob {")]),
    "S4": ("an erase does not remember stamps", [(G, "            known = remembered\n            checked = builder.checked\n", "            known = [:]; _ = remembered\n            checked = builder.checked\n")]),
    # Flushes
    "F1": ("object fsync removed",
           [(D, "        guard syncFile(fd, why) == 0 else", '        guard (why == "object" ? 0 : syncFile(fd, why)) == 0 else')]),
    "F1b": ("layout (HEAD/config) fsync removed",
            [(D, "        guard syncFile(fd, why) == 0 else", '        guard (why == "layout" ? 0 : syncFile(fd, why)) == 0 else')]),
    "F1c": ("journal fsync removed",
            [(D, "        guard syncFile(fd, why) == 0 else", '        guard (why == "journal" ? 0 : syncFile(fd, why)) == 0 else')]),
    "F2": ("ref F_FULLFSYNC removed", [(R, 'let rc = Self.fullSyncFile(fd, "ref")', "let rc: Int32 = 0")]),
    "F3": ("folder flush after the swap removed", [(G, SWAP_FLUSH, "")]),
    "F3b": ("folder flush after the fallback renames removed", [(G, FALLBACK_FLUSH, '        Self.point("rebuild.freshInPlace")\n')]),
    "F4": ("fsync of each zeroed file removed", [(D, '            if syncFile(fd, "zero.file") != 0 { complete = false }\n', "")]),
    "F5": ("F_FULLFSYNC after zeroing removed", [(D, '        if lastFD >= 0, fullSyncFile(lastFD, "zero.all") != 0 { complete = false }', "       ")]),
    "F6": ("parent folder flush after removing the old tree removed",
           [(D, '            flushDirectory(root.deletingLastPathComponent(), "dir.zeroRemoved")\n'.replace("            ", "        "), "")]),
    "F7": ("the old copy is overwritten before the swap is flushed",
           [(G, SWAP_FLUSH, "                Self.zero([fresh.appendingPathComponent(\"HEAD\")])\n" + SWAP_FLUSH)]),
    "F8": ("ref flushed after it is moved",
           [(R, REF_FLUSH + REF_MOVE, '        Self.point("ref.flushed")\n' + REF_MOVE + '\n        let fd = open(root.path + "/refs/heads/main", O_RDONLY); _ = Self.fullSyncFile(fd, "ref"); close(fd)')]),
    # 0.4.0: per-commit signature
    "H1": ("committer written as the author",
           [(R, 'let committer = "\\(signature.committer.name) <\\(signature.committer.email)>"',
                'let committer = "\\(signature.author.name) <\\(signature.author.email)>"')]),
    "H2": ("time zone ignored (always +0000)",
           [(R, "Self.offset(signature.timeZone, at: date)", "Self.offset(TimeZone(secondsFromGMT: 0)!, at: date)")]),
    "H3": ("committer's name not checked",
           [(G, "for who in [signature.author, signature.committer] {", "for who in [signature.author] {")]),
    "H4": ("an author alone is not also the committer",
           [(G, "committer: committer ?? author ?? own,", "committer: committer ?? own,")]),
    # 0.4.0: the history reader
    "H5": ("history ignores the limit", [(H, "out.append($0); return out.count < limit }", "out.append($0); return true }")]),
    "H6": ("an id that is not a commit is accepted",
           [(H, '        guard try readObject(id).type == "commit" else { throw MirrorError.noSuchCommit(id) }\n', "")]),
    "H7": ("treeOf accepts any object type", [(R, 'guard raw.type == "commit", line.hasPrefix("tree ")', 'guard line.hasPrefix("tree ")')]),
    "H8": ("readCommit accepts any object type", [(H, 'guard raw.type == "commit", let commit', "guard let commit")]),
    "H9": ("the offset's sign is dropped", [(H, ' * (sign == "-" ? -1 : 1)', "")]),
    "H10": ("the message keeps git's trailing newline", [(H, "        if message.last == 0x0A { message.removeLast() }\n", "")]),
    "H11": ("a loop in the history is not caught",
            [(H, "            guard seen.insert(id).inserted else { throw MirrorError.damaged(object: id) }      // a loop is not a history\n", "            seen.insert(id)\n")]),
    "H12": ("versions(of:) lists saves that did not change the file", [(H, "let changed = newer.blob, changed != blob {", "newer.blob != nil {")]),
    # 0.5.0: a save that does not finish
    "N1": ("no journal is written", [(R, "        if let journal {\n", "        if let journal, false {\n")]),
    "N2": ("objects get their names before the journal is written",
           [(R, "        if let journal {\n", '        for object in pending { try Self.replace(object.temp, with: objectURL(object.id), why: "object") }\n        if let journal {\n'),
            (R, RENAME_LOOP, "        for object in pending {\n")]),
    "N3": ("a cut-off save is not undone", [(R, "            if head == parent {", "            if head == parent && false {")]),
    "N4": ("a cut-off save is undone though the ref moved", [(R, "            if head == parent {", "            if true {")]),
    "N5": ("a repair is listed as new", [(R, "pending.filter { !$0.repairs }", "pending.filter { _ in true }")]),
    "N6": ("a failed save keeps its temporary files", [(G, "            } catch {\n                discardPending()\n", "            } catch {\n                pending = []; pendingIDs = []\n")]),
    "N7": ("the journal is left after a save", [(G, "                try? fm.removeItem(at: journalURL)\n", "")]),
    # 0.5.0: the folder
    "N8": ("any folder is taken for a mirror", [(O, "        if let foreign = names.first(where: { !Self.isMirrorFileName($0) }) { throw MirrorError.notAMirror(found: foreign) }\n", "")]),
    "N9": ("a folder without objects is taken for a mirror", [(O, 'if !names.contains("objects"), let first', "if false, let first")]),
    "N10": ("the folder is not checked again before the swap", [(G, "                try checkIsMirrorFolder()                              // again", "                // again")]),
    "N11": ("no lock on the folder", [(O, "if flock(fd, LOCK_EX | LOCK_NB) != 0 && errno == EWOULDBLOCK {", "if false {")]),
    "N12": ("a symbolic link is not followed", [(O, "let real = realpath(directory.path, nil) {", "let real = realpath(directory.path, nil), false {")]),
    "N13": ("a save inside a save is let through", [(G, "            guard !isSaving else { throw MirrorError.nestedSave }\n", "")]),
    # 0.5.0: a repository that is not as this package left it
    "N14": ("an unreadable ref reads as no commit yet", [(R, 'guard errno == ENOENT else { throw MirrorError.damaged(object: "refs/heads/main") }', "guard errno != 0 else { return nil }")]),
    "N15": ("a renamed branch reads as no commit yet", [(R, "            if let other = branches.min() { throw MirrorError.noMainBranch(found: other) }\n", "            _ = branches\n")]),
    "N16": ("a damaged object is taken for sound", [(R, "        return checked.contains(id) || (try? readObject(id)) != nil\n", "        return true\n")]),
    "N17": ("a packed object reads as damaged", [(R, "else { try checkNotPacked(); throw MirrorError.damaged(object: id) }", "else { throw MirrorError.damaged(object: id) }")]),
    # 0.5.0: erase
    "N18": ("erase refuses a packed mirror", [(G, '            Self.point("erase.start")\n', '            try checkNotPacked()\n            Self.point("erase.start")\n')]),
    "N19": ("erase accepts an empty set", [(G, "            guard evenIfEmpty || !files.isEmpty else { throw MirrorError.nothingToKeep }\n", "")]),
    "N20": ("write-protected files are not overwritten", [(D, "if fd < 0, chmod(url.path, 0o600) == 0 {", "if fd < 0, false {")]),
    "N21": ("erase says the old copy is gone whatever happened", [(G, "oldCopyIsGone: gone && earlierGone)", "oldCopyIsGone: gone || earlierGone || true)")]),
    "N22": ("write-protected folders are not opened up", [(D, "            chmod(folder.path, 0o700)                                    // a write-protected folder cannot be emptied\n", "")]),
    # 0.5.0: what git accepts
    "N23": ("only the exact name .git is refused", [(V, "        let bytes = String(String.UnicodeScalarView(visible)).utf8.map { (0x41...0x5A).contains($0) ? $0 + 0x20 : $0 }\n",
                                                        '        _ = visible; if name != ".git" { return false }\n        let bytes = Array(name.utf8)\n')]),
    "N24": ("paths are split as Swift characters, not bytes", [(V, "path.utf8.split(separator: 0x2F, omittingEmptySubsequences: false).map { String(decoding: $0, as: UTF8.self) }",
                                                                   'path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)')]),
    "N25": ("a NUL in the message is let through", [(G, "            guard !message.utf8.contains(0) else { throw MirrorError.invalidMessage }\n            do {\n", "            do {\n")]),
    "N26": ("a file too large to read back is written", [(G, "            guard data.count < Self.largestObject - 64 else { throw MirrorError.fileTooLarge(path) }          // 64: git's header is part of the object\n", "")]),
    "N27": ("reading stops at 128 MB", [(Z, "guard capacity < largestObject else", "guard capacity < 1 << 27 else"), (Z, "capacity = min(capacity * 4, largestObject)", "capacity = min(capacity * 4, 1 << 27)")]),
}


def edit(mid: str, write: bool) -> None:
    _, edits = MUTATIONS[mid]
    texts = {}
    for path, old, new in edits:
        text = texts.setdefault(path, Path(path).read_text())
        n = text.count(old)
        if n != 1:
            sys.exit(f"{mid}: expected the text once in {path}, found it {n} times:\n{old}")
        texts[path] = text.replace(old, new)
    if write:
        for path, text in texts.items():
            Path(path).write_text(text)


if __name__ == "__main__":
    cmd = sys.argv[1] if len(sys.argv) > 1 else "list"
    if cmd == "list":
        for k, (why, _) in MUTATIONS.items():
            print(f"{k}\t{why}")
    elif cmd == "check":
        for k in MUTATIONS:
            edit(k, write=False)
        print(f"{len(MUTATIONS)} mutations fit the source")
    elif cmd == "apply":
        edit(sys.argv[2], write=True)
    else:
        sys.exit("usage: mutations.py list | check | apply <id>")
