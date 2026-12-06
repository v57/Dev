//
//  SymbolPicker.swift
//  Dev
//
//  Every SF Symbol on this Mac, from the system's own library (DevGraphics' SymbolCatalog), searchable and by the
//  SF Symbols app's categories.
//

import ComponentKit
import DevGraphics
import SwiftUI

/// The system's symbol library, read once off the main thread.
@MainActor @Observable final class SymbolLibrary {
  static let shared = SymbolLibrary()
  private(set) var catalog: SymbolCatalog?
  private var loading: Task<Void, Never>?

  func load() async {
    if catalog != nil { return }
    if loading == nil {
      loading = Task {
        let catalog = await Task.detached(priority: .userInitiated) { SymbolCatalog.load() }.value
        self.catalog = catalog
      }
    }
    await loading?.value
  }
}

/// A category of the SF Symbols app as the search field's scope.
struct SymbolCategory: KitOption {
  var category: SymbolCatalog.Category

  var key: String { category.key }
  var systemImage: String? { category.systemImage }
  var title: String {
    switch category.key {
    case SymbolCatalog.all: String(localized: "All")
    case "whatsnew": String(localized: "What’s New")
    case "draw": String(localized: "Draw")
    case "variable": String(localized: "Variable")
    case "multicolor": String(localized: "Multicolor")
    case "communication": String(localized: "Communication")
    case "weather": String(localized: "Weather")
    case "maps": String(localized: "Maps")
    case "objectsandtools": String(localized: "Objects & Tools")
    case "devices": String(localized: "Devices")
    case "cameraandphotos": String(localized: "Camera & Photos")
    case "gaming": String(localized: "Gaming")
    case "connectivity": String(localized: "Connectivity")
    case "transportation": String(localized: "Transportation")
    case "automotive": String(localized: "Automotive")
    case "accessibility": String(localized: "Accessibility")
    case "privacyandsecurity": String(localized: "Privacy & Security")
    case "human": String(localized: "Human")
    case "home": String(localized: "Home")
    case "fitness": String(localized: "Fitness")
    case "nature": String(localized: "Nature")
    case "editing": String(localized: "Editing")
    case "textformatting": String(localized: "Text Formatting")
    case "media": String(localized: "Media")
    case "keyboard": String(localized: "Keyboard")
    case "commerce": String(localized: "Commerce")
    case "time": String(localized: "Time")
    case "health": String(localized: "Health")
    case "shapes": String(localized: "Shapes")
    case "arrows": String(localized: "Arrows")
    case "indices": String(localized: "Indices")
    case "math": String(localized: "Math")
    // A category a later system adds: its key, capitalized.
    default: category.key.capitalized
    }
  }

  static let all = SymbolCategory(category: .init(key: SymbolCatalog.all, systemImage: "square.grid.2x2"))
}

/// The SF Symbols sheet: a search with the categories as its scope over a grid of every symbol; a click picks one.
struct SymbolPickerSheet: View {
  @Binding var symbol: String
  @Environment(\.kitDismiss) private var dismiss
  @State private var library = SymbolLibrary.shared
  @State private var query = ""
  @State private var category = SymbolCategory.all
  @State private var shown: [String] = []

  var body: some View {
    KitSheet(
      title: "SF Symbols", meta: meta, systemImage: "square.grid.2x2", width: 720, onClose: { dismiss() }
    ) {
      VStack(alignment: .leading, spacing: 12) {
        KitSearchField(
          text: $query, prompt: String(localized: "Search symbols"), scope: $category, scopes: scopes,
          status: library.catalog == nil ? .working : .idle,
          count: library.catalog == nil ? nil : String(localized: "\(shown.count) symbols"))
        grid.frame(height: 420)
      }
    }
    .task { await library.load(); refresh() }
    .onChange(of: query) { refresh() }
    .onChange(of: category) { refresh() }
  }

  private var meta: String {
    String(localized: "\(library.catalog?.symbols.count ?? 0) symbols on this Mac, from its own library")
  }

  private var scopes: [SymbolCategory] {
    let categories = library.catalog?.categories.map(SymbolCategory.init) ?? []
    return categories.isEmpty ? [.all] : categories
  }

  private func refresh() {
    shown = library.catalog?.symbols(in: category.key, matching: query) ?? []
  }

  @ViewBuilder private var grid: some View {
    if library.catalog != nil, shown.isEmpty {
      EmptyState(systemImage: "magnifyingglass", title: "No Symbols", message: "No symbol matches the search.")
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    } else {
      ScrollViewReader { proxy in
        ScrollView {
          LazyVGrid(columns: [GridItem(.adaptive(minimum: 84), spacing: 6)], spacing: 6) {
            ForEach(shown, id: \.self) { name in
              SymbolCell(name: name, isSelected: name == symbol) {
                symbol = name
                dismiss()
              }
              .id(name)
            }
          }
          .padding(2)
        }
        .onAppear { proxy.scrollTo(symbol, anchor: .center) }
      }
    }
  }
}

/// One symbol in the grid: the glyph over its name; the picked one is tinted.
private struct SymbolCell: View {
  var name: String
  var isSelected: Bool
  var pick: () -> Void

  var body: some View {
    let shape = RoundedRectangle(cornerRadius: KitMetrics.radius, style: .continuous)
    Button(action: pick) {
      VStack(spacing: 6) {
        Image(systemName: name)
          .font(.system(size: 22))
          .frame(height: 30)
        Text(name)
          .kitFont(.caption)
          .lineLimit(1)
          .truncationMode(.middle)
      }
      .foregroundStyle(isSelected ? AnyShapeStyle(Hue.accent.text) : AnyShapeStyle(.kitLabel))
      .padding(.vertical, 8)
      .padding(.horizontal, 4)
      .frame(maxWidth: .infinity)
      .background(isSelected ? AnyShapeStyle(Hue.accent.soft()) : AnyShapeStyle(.clear), in: shape)
      .contentShape(shape)
    }
    .buttonStyle(.plain)
    .kitHoverEffect(in: shape)
    .help(name)
    .accessibilityLabel(name)
    .accessibilityAddTraits(isSelected ? .isSelected : [])
  }
}
