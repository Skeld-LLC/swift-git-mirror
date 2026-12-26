// swift-tools-version: 6.0
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import PackageDescription

// GitMirror: a plain-text copy of anything, kept as a real Git repository, written without a git binary or libgit2. Foundation, Compression and
// CryptoKit only; no network.
let package = Package(
    name: "swift-git-mirror",
    platforms: [.macOS(.v13), .iOS(.v16)],
    products: [
        .library(name: "GitMirror", targets: ["GitMirror"]),
    ],
    targets: [
        .target(name: "GitMirror"),
        // Test-only: a child process the crash tests run a commit in and SIGKILL at chosen steps. Not a product; nothing outside this package builds it.
        .executableTarget(name: "git-mirror-crash-helper", dependencies: ["GitMirror"]),
        .testTarget(name: "GitMirrorTests", dependencies: ["GitMirror", .target(name: "git-mirror-crash-helper", condition: .when(platforms: [.macOS]))]),
    ],
    swiftLanguageModes: [.v6]
)
