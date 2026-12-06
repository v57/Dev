#if os(macOS)
import Foundation
import SwiftUI
import Testing

@testable import DevGraphics

/// The system's SF Symbols library as the picker reads it.
struct SymbolCatalogTests {
  let catalog = SymbolCatalog.load()

  @Test func listsTheSystemsSymbolsWithoutScriptVariantsOrRestrictedOnes() {
    #expect(catalog.symbols.count > 5000)
    #expect(catalog.contains("hammer.fill"))
    #expect(!catalog.contains("0.circle.ar"))
    #expect(!catalog.contains("character.book.closed.hi"))
    // Restricted: may only refer to Apple's own features.
    #expect(!catalog.contains("airplay.audio"))
    // Distinct symbols that only look like variants stay.
    #expect(catalog.contains("characters.lowercase.el"))
    #expect(catalog.categories.first?.key == SymbolCatalog.all)
  }

  @Test func searchesNamesAndKeywordsWithinACategory() {
    let planes = catalog.symbols(in: nil, matching: "paperplane")
    #expect(planes.first == "paperplane")
    #expect(planes.contains("paperplane.fill"))
    // "send" is a keyword of the paper plane, not part of its name.
    #expect(catalog.symbols(in: nil, matching: "send").contains("paperplane"))
    let weather = catalog.symbols(in: "weather", matching: "")
    #expect(weather.contains("cloud.sun"))
    #expect(!weather.contains("hammer.fill"))
  }
}

/// The icon as this Mac draws it, in every look.
struct IconRenderTests {
  let red = IconColor(Color(red: 1, green: 0.22, blue: 0.235))
  let white = IconColor(Color.white)
  let blue = IconColor(Color(red: 0.2, green: 0.5, blue: 1))

  @Test func drawsEveryLookAtEverySizeWithTheSameShape() async throws {
    let render = try await IconGenerator.render(
      symbol: "hammer.fill", scale: 1, background: red, glyph: white, tint: blue)
    #expect(Set(render.looks.keys) == Set(IconLook.allCases))
    for look in IconLook.allCases {
      #expect(Set(render.looks[look]?.keys ?? [:].keys) == Set(IconGenerator.renderSizes))
    }
    // The icon shape takes 824 of 1024 points in every look, so no look shows larger than another.
    let boxes = IconLook.allCases.map { opaqueBox(render.looks[$0]![1024]!, size: 1024) }
    for box in boxes { #expect(abs(box.width - 824) <= 4 && abs(box.height - 824) <= 4) }
    // Dark is near black where Default is the background color.
    let center = 1024 * 120 + 512
    #expect(render.looks[.default]![1024]![center * 4] > 200)
    #expect(render.looks[.dark]![1024]![center * 4] < 60)
  }

  @Test func exportsTheDefaultLookAsTheAppIconSet() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("dev-icon-test-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: folder) }
    try await IconGenerator.export(symbol: "star.fill", scale: 1, background: red, glyph: white, to: folder)
    let set = folder.appendingPathComponent("Assets.xcassets/AppIcon.appiconset")
    for size in [16, 32, 64, 128, 256, 512, 1024] {
      #expect(FileManager.default.fileExists(atPath: set.appendingPathComponent("\(size).png").path))
    }
    #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("AppIcon.icon/icon.json").path))
  }

  /// The box of pixels at least half opaque.
  private func opaqueBox(_ pixels: [UInt8], size: Int) -> (width: Int, height: Int) {
    var minX = size, maxX = -1, minY = size, maxY = -1
    for y in 0..<size {
      for x in 0..<size where pixels[(y * size + x) * 4 + 3] >= 128 {
        minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y)
      }
    }
    return (maxX - minX + 1, maxY - minY + 1)
  }
}
#endif
