// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
@testable import GitMirror

extension GitMirror {
    /// The mirror most tests use: a fixed test author.
    convenience init(directory: URL) {
        self.init(directory: directory, authorName: "Mirror Tests", authorEmail: "tests@example.invalid")
    }

    /// What an app that deletes for good does at every save (README, "Deleting for good"): erase when a file the last commit held is gone, commit if not.
    @discardableResult
    func save(files: [String: MirrorFile], message: String, at date: Date) throws -> (commit: String, erased: Bool) {
        if try !paths().isSubset(of: files.keys) { return (try erase(keeping: files, message: message, at: date).commit, true) }
        return (try commit(files: files, message: { _ in message }, at: date).commit, false)
    }
    @discardableResult
    func save(files: [String: Data], message: String, at date: Date) throws -> (commit: String, erased: Bool) {
        try save(files: files.mapValues { MirrorFile($0) }, message: message, at: date)
    }

    /// The folders of a rebuild beside a mirror, by name.
    static func rebuildFolders(beside mirror: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: mirror.deletingLastPathComponent().path)) ?? []).filter { $0.hasPrefix(mirror.lastPathComponent + rebuildSuffix) }
    }
}
