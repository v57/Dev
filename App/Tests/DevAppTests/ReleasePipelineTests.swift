import Foundation
import Testing

@testable import DevApp

/// release.sh's choices for a v57 app's release, run with --dry-run: the version release.env names, the arm64-only
/// archive of an app that links arm64-only binaries, and --local test builds that never publish.
@Suite(.serialized) struct ReleasePipelineTests {
  typealias Project = ReleaseSecurityTests.Project

  @Test func theVersionComesFromReleaseEnvUnlessARunGivesOne() throws {
    let project = try Project("APP_NAME=App\nSCHEME=App\nVERSION=0.1.0\n")
    let (output, status) = try project.run(["--dry-run", "--build", "7", "bundle"])
    #expect(status == 0, "\(output)")
    #expect(output.contains("App 0.1.0 (7), macos"), "\(output)")
    let (given, _) = try project.run(["--dry-run", "--version", "2.0", "--build", "7", "bundle"])
    #expect(given.contains("App 2.0 (7), macos"), "\(given)")
  }

  @Test func iOSTakesTheAppStoresVersion() throws {
    let project = try Project("APP_NAME=App\nSCHEME=App\nVERSION=0.1.0\nAPP_STORE=yes\nAPP_STORE_VERSION=1.0\nAPP_STORE_PLATFORM=ios\n")
    let (ios, status) = try project.run(["--dry-run", "--platform", "ios", "--build", "7", "bundle"])
    #expect(status == 0, "\(ios)")
    #expect(ios.contains("App 1.0 (7), ios"), "\(ios)")
    let (mac, _) = try project.run(["--dry-run", "--build", "7", "bundle"])
    #expect(mac.contains("App 0.1.0 (7), macos"), "\(mac)")
    let (given, _) = try project.run(["--dry-run", "--platform", "ios", "--version", "1.1", "--build", "7", "bundle"])
    #expect(given.contains("App 1.1 (7), ios"), "\(given)")
    let separate = try Project("APP_NAME=App\nSCHEME=App\nVERSION=0.1.0\nAPP_STORE=yes\nAPP_STORE_VERSION=1.0\nAPP_STORE_PLATFORM=ios\nAPP_STORE_SCHEME='App iOS'\n")
    let (target, _) = try separate.run(["--dry-run", "--platform", "ios", "--build", "7", "bundle"])
    #expect(target.contains("App 1.0 (7), ios, scheme App iOS"), "\(target)")
    let (macTarget, _) = try separate.run(["--dry-run", "--build", "7", "bundle"])
    #expect(macTarget.contains("App 0.1.0 (7), macos, scheme App ->"), "\(macTarget)")
  }

  @Test func devKeepsTheAppStoresVersionAndPlatform() {
    let config = ReleaseConfig.parse("SCHEME=App\nPLATFORM=macos\nAPP_STORE=yes\nAPP_STORE_VERSION=1.0\nAPP_STORE_PLATFORM=ios\n")
    #expect(config.appStorePlatform == "ios" && config.extraLines.isEmpty)
    #expect(config.rendered().contains("APP_STORE=yes\nAPP_STORE_VERSION=1.0\nAPP_STORE_PLATFORM=ios\n"), "\(config.rendered())")
    #expect(ReleaseConfig.parse("SCHEME=App\nPLATFORM=ios\n").appStorePlatform == "ios")
    #expect(ReleaseConfig.parse("SCHEME=App\n").appStorePlatform == "macos")
    #expect(!ReleaseConfig.parse("SCHEME=App\n").rendered().contains("APP_STORE_VERSION"))
  }

  @Test func appleSiliconAloneArchivesArm64AndShipsItAsTheApp() throws {
    let project = try Project("APP_NAME=App\nSCHEME=App\nDIRECT_ARCHS=arm64\nNOTARY_PROFILE=notary\n")
    let (archive, status) = try project.run(["--dry-run", "--version", "0.1.0", "archive"])
    #expect(status == 0, "\(archive)")
    #expect(archive.contains("ARCHS=arm64 archive"), "\(archive)")
    let (direct, _) = try project.run(["--dry-run", "--version", "0.1.0", "direct"])
    #expect(direct.contains("/App.zip"), "\(direct)")
    #expect(!direct.contains("AppleSilicon") && !direct.contains("lipo"), "\(direct)")

    let universal = try Project("APP_NAME=App\nSCHEME=App\nDIRECT_ARCHS='universal arm64'\nNOTARY_PROFILE=notary\n")
    let (both, _) = try universal.run(["--dry-run", "--version", "0.1.0", "archive", "direct"])
    #expect(!both.contains("ARCHS=arm64"), "\(both)")
    #expect(both.contains("/App-AppleSilicon.zip"), "\(both)")
  }

  @Test func aManifestsOwnHelpersNameTheFoldersARemoteBuildTakes() throws {
    let project = try Project("APP_NAME=App\nSCHEME=App\nPLATFORM=android\n")
    func write(_ path: String, _ text: String) throws {
      let url = project.root.appendingPathComponent(path)
      try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      try text.write(to: url, atomically: true, encoding: .utf8)
    }
    try write("Package.swift", #"""
      func v57(_ name: String) -> Package.Dependency {
        local ? .package(path: "libraries/\(name)") : .package(url: "https://github.com/v57/\(name).git", branch: "main")
      }
      func hub(_ name: String, _ path: String) -> Package.Dependency {
        local ? .package(path: "hub/\(path)") : .package(url: "https://github.com/v57/\(name).git", branch: "main")
      }
      let package = Package(dependencies: [.package(path: "plain"), v57("Kit"), v57("SwiftUI"), hub("Channel", "Core/Channel")])
      """#)
    for folder in ["plain", "libraries/Kit", "libraries/SwiftUI", "hub/Core/Channel"] { try write(folder + "/Package.swift", "") }
    try write("libraries/SwiftUI/Android/scripts/build-app", "")
    let (output, status) = try project.run(["--platform", "android", "check"])
    // SwiftUI is found through the helper; its scripts aren't executable here, which is where the check stops.
    #expect(status != 0 && output.contains("no Android build scripts in") && output.contains("libraries/SwiftUI"), "\(output)")

    let script = try String(contentsOf: ReleaseSecurityTests.script, encoding: .utf8)
    let start = try #require(script.range(of: "\nmanifest_paths() {")), end = try #require(script[start.upperBound...].range(of: "\n}\n"))
    let process = Process(), pipe = Pipe()
    process.executableURL = URL(fileURLWithPath: "/bin/bash")
    process.arguments = ["-c", script[start.lowerBound..<end.upperBound] + "manifest_paths \"$1\"", "-", project.root.path + "/Package.swift"]
    process.standardOutput = pipe
    try process.run()
    let paths = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).split(separator: "\n").map(String.init)
    process.waitUntilExit()
    #expect(Set(paths) == ["plain", "libraries/Kit", "libraries/SwiftUI", "hub/Core/Channel"], "\(paths)")
  }

  @Test func aLocalBuildUsesTheSiblingCheckoutsAndIsNeverPublished() throws {
    let project = try Project("APP_NAME=App\nSCHEME=App\nPROJECT=App.xcodeproj\nGITHUB_REPO=v57/App\nAPP_STORE=yes\n")
    try FileManager.default.createDirectory(
      at: project.root.appendingPathComponent("App-Local.xcworkspace"), withIntermediateDirectories: true)
    let (build, status) = try project.run(["--dry-run", "--local", "--version", "0.1.0", "build"])
    #expect(status == 0, "\(build)")
    #expect(build.contains("-workspace App-Local.xcworkspace"), "\(build)")
    let (pinned, _) = try project.run(["--dry-run", "--version", "0.1.0", "build"])
    #expect(pinned.contains("-project App.xcodeproj"), "\(pinned)")

    for step in ["github", "appstore"] {
      let (output, status) = try project.run(["--dry-run", "--local", "--version", "0.1.0", step])
      #expect(status != 0)
      #expect(output.contains("::fail \(step) a --local build is a test build"), "\(output)")
    }
  }

  @Test func devKeepsTheVersionAndLinuxCategoriesItEdits() throws {
    let config = ReleaseConfig.parse("SCHEME=App\nVERSION=0.1.0\nLINUX_CATEGORIES='AudioVideo;Video;'\n")
    #expect(config["VERSION"] == "0.1.0" && config["LINUX_CATEGORIES"] == "AudioVideo;Video;")
    #expect(config.extraLines.isEmpty)
    let rendered = config.rendered()
    #expect(rendered.contains("TEAM_ID=\nVERSION=0.1.0\n"), "\(rendered)")
    #expect(rendered.contains("LINUX_CATEGORIES='AudioVideo;Video;'") || rendered.contains("LINUX_CATEGORIES=AudioVideo;Video;"))
  }
}
