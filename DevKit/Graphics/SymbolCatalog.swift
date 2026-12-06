//
//  Every SF Symbol this system has, read from the system's own symbol library (CoreGlyphs.bundle: its order,
//  categories, search keywords and restrictions), so a symbol picker follows the OS without a list of its own.
//

import Foundation

/// The system's SF Symbols: names in the SF Symbols app's order, its categories and search keywords. Off the Mac
/// (or without the library) it is empty.
public nonisolated struct SymbolCatalog: Sendable {
  /// A category of the SF Symbols app: its key (`"objectsandtools"`) and the symbol that stands for it.
  public struct Category: Hashable, Identifiable, Sendable {
    public var key: String
    public var systemImage: String
    public var id: String { key }

    public init(key: String, systemImage: String) {
      self.key = key
      self.systemImage = systemImage
    }
  }

  /// The key of the category that holds every symbol.
  public static let all = "all"

  /// Every symbol a design may use, in the system's order: without the script variants the system picks by
  /// language (`.ar`, `.hi`, `.rtl`…) and without the restricted ones (Apple's features, products and marks).
  public private(set) var symbols: [String] = []
  /// The categories in the SF Symbols app's order, "all" first.
  public private(set) var categories: [Category] = []
  private var categoriesBySymbol: [String: Set<String>] = [:]
  /// Each symbol's search text: its name and keywords, lowercased.
  private var searchText: [String: String] = [:]

  /// The system's symbol library.
  public static let library = URL(
    fileURLWithPath: "/System/Library/CoreServices/CoreGlyphs.bundle/Contents/Resources", isDirectory: true)

  public init() {}

  /// Reads the library at `folder` (the system's by default). Missing files leave the catalog empty.
  public static func load(from folder: URL = library) -> SymbolCatalog {
    var catalog = SymbolCatalog()
    guard let order = plist(folder, "symbol_order.plist") as? [String] else { return catalog }
    let restricted = (plist(folder, "symbol_restrictions.strings") as? [String: Any]).map { Set($0.keys) } ?? []
    let names = Set(order)
    catalog.symbols = order.filter { name in
      guard !restricted.contains(name) else { return false }
      guard let dot = name.lastIndex(of: ".") else { return true }
      // A script variant of a symbol the library also has plain.
      return !(scriptSuffixes.contains(String(name[name.index(after: dot)...]))
        && names.contains(String(name[..<dot])))
    }
    let categoryList = plist(folder, "categories.plist") as? [[String: Any]] ?? []
    catalog.categories = categoryList.compactMap { entry in
      guard let key = entry["key"] as? String else { return nil }
      return Category(key: key, systemImage: entry["icon"] as? String ?? "square.grid.2x2")
    }
    let symbolCategories = plist(folder, "symbol_categories.plist") as? [String: [String]] ?? [:]
    catalog.categoriesBySymbol = symbolCategories.mapValues(Set.init)
    // Keep only the categories that hold a symbol (and "all").
    let used = Set(symbolCategories.values.joined())
    catalog.categories.removeAll { $0.key != all && !used.contains($0.key) }
    let keywords = plist(folder, "symbol_search.plist") as? [String: [String]] ?? [:]
    for name in catalog.symbols {
      catalog.searchText[name] = ([name] + (keywords[name] ?? [])).joined(separator: " ").lowercased()
    }
    return catalog
  }

  /// The symbols of `category` (nil or "all": every one) whose name or keywords hold every word of `query`; those
  /// whose name starts with the query come first.
  public func symbols(in category: String?, matching query: String) -> [String] {
    var list = symbols
    if let category, category != Self.all {
      list = list.filter { categoriesBySymbol[$0]?.contains(category) == true }
    }
    let words = query.lowercased().split(whereSeparator: { $0 == " " || $0 == "," }).map(String.init)
    guard !words.isEmpty else { return list }
    list = list.filter { name in
      guard let text = searchText[name] else { return false }
      return words.allSatisfy { text.contains($0) }
    }
    let prefix = query.lowercased().trimmingCharacters(in: .whitespaces)
    let leading = list.filter { $0.hasPrefix(prefix) }
    return leading + list.filter { !$0.hasPrefix(prefix) }
  }

  /// Whether the library has `name` (one a design may use).
  public func contains(_ name: String) -> Bool { searchText[name] != nil }

  /// The scripts the system draws a symbol's localized variants in, picked by the user's language.
  private static let scriptSuffixes: Set<String> = [
    "ar", "bn", "gu", "he", "hi", "ja", "kn", "ko", "ml", "mni", "mr", "or", "pa", "rtl", "sat", "si", "ta", "te",
    "th", "zh",
  ]

  private static func plist(_ folder: URL, _ name: String) -> Any? {
    guard let data = try? Data(contentsOf: folder.appendingPathComponent(name)) else { return nil }
    return try? PropertyListSerialization.propertyList(from: data, format: nil)
  }
}
