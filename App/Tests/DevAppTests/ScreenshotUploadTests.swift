import DevScreenshots
import DevScreenshotsCapture
import Foundation
import Testing

@testable import DevApp

struct ScreenshotUploadTests {
  private func shot(_ index: Int, on device: String, platform: ScreenshotConfig.Platform) -> ScreenshotLibrary.Shot {
    let name = String(format: "%02d", index)
    let url = URL(fileURLWithPath: "/p/.build/screenshots/framed/\(device)/en-US/\(name).png")
    return ScreenshotLibrary.Shot(
      name: name, locale: "en-US", platform: platform, device: device, appearance: .light, file: "\(name).png",
      captured: url, final: url, pixelWidth: 1320, pixelHeight: 2868, framedWidth: 1320, framedHeight: 2868,
      taken: .init(build: 1, commit: nil, dirty: false, date: .now, fingerprint: ""), state: .current)
  }

  @Test func appStoreConnectGetsTheFirstTenOfEachDisplayType() {
    let phone = "iPhone 18 Pro Max", pad = "iPad Pro 13-inch (M5)"
    let shots = (1...11).map { shot($0, on: phone, platform: .iphone) } + (1...3).map { shot($0, on: pad, platform: .ipad) }
    let config = ScreenshotConfig(ios: .init(devices: [phone, pad]))
    let library = ScreenshotLibrary(
      root: URL(fileURLWithPath: "/p"), config: config, configError: nil, status: nil, locales: ["en-US"],
      targets: [phone, pad], shots: shots)
    let files = library.uploadFiles(platform: "ios")["en-US"] ?? []
    #expect(files.count == 13)
    #expect(files.filter { $0.path.contains(phone) }.map(\.lastPathComponent).last == "10.png")
    #expect(files.filter { $0.path.contains(pad) }.count == 3)
  }

  @Test func theIPhoneDuoHasADisplayTypeOfItsOwn() {
    let phone = "iPhone 18 Pro Max", duo = "iPhone Duo"
    let shots = (1...2).map { shot($0, on: phone, platform: .iphone) } + (1...2).map { shot($0, on: duo, platform: .duo) }
    let library = ScreenshotLibrary(
      root: URL(fileURLWithPath: "/p"), config: ScreenshotConfig(ios: .init(devices: [phone, duo])), configError: nil,
      status: nil, locales: ["en-US"], targets: [phone, duo], shots: shots)
    #expect(library.uploadFiles(platform: "ios")["en-US"]?.count == 4)
    #expect(library.uploadFiles(platform: "ios", kinds: [.duo])["en-US"]?.allSatisfy { $0.path.contains(duo) } == true)
    #expect(library.uploadFiles(platform: "macos")["en-US"] == nil)

    for (width, height) in [(2853, 2007), (2007, 2853), (1398, 2034), (2034, 1398)] {
      #expect(AppStoreConnectAPI.displayType(width: width, height: height, platform: "ios") == "APP_IPHONE_DUO")
    }
    #expect(AppStoreConnectAPI.displayType(width: 1320, height: 2868, platform: "ios") == "APP_IPHONE_67")
    #expect(AppStoreConnectAPI.displayType(width: 3840, height: 2160, platform: "tvos") == "APP_APPLE_TV")
    #expect(AppStoreConnectAPI.displayType(width: 3840, height: 2160, platform: "visionos") == "APP_APPLE_VISION_PRO")
    #expect(AppStoreConnectAPI.ascPlatform("visionos") == "VISION_OS" && AppStoreConnectAPI.ascPlatform("tvos") == "TV_OS")
    // An older version's iPhone 6.1" set goes with the 6.9" one; the Duo's is apart.
    #expect(AppStoreConnectAPI.displayFamily("APP_IPHONE_61") == AppStoreConnectAPI.displayFamily("APP_IPHONE_67"))
    #expect(AppStoreConnectAPI.displayFamily("APP_IPAD_PRO_3GEN_11") == AppStoreConnectAPI.displayFamily("APP_IPAD_PRO_3GEN_129"))
    #expect(AppStoreConnectAPI.displayFamily("APP_IPHONE_DUO") != AppStoreConnectAPI.displayFamily("APP_IPHONE_67"))
  }
}
