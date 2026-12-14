// swift-tools-version: 6.0
// A harness that compiles only the sync path — CloudSync and ServerSyncStore over a stub Diagnostics —
// so the store's behaviour is tested in about a minute, without FFmpeg, libass or the app targets.
// The workflow copies the real files in here before running: see .github/workflows/selfhost-sync.yml.
import PackageDescription

let package = Package(
    name: "SyncHarness",
    platforms: [.macOS(.v15)],
    targets: [
        .target(name: "TVCore", path: "Sources/TVCore"),
        .testTarget(name: "TVCoreTests", dependencies: ["TVCore"], path: "Tests/TVCoreTests"),
    ])
