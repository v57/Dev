//
//  The looks macOS draws an app icon in, and this Mac's own drawing of them: IconServices composites a compiled
//  Icon Composer icon the way the Dock and Finder show it, so the preview follows the running system's design
//  (macOS 27's flatter shading today) where actool's fallbacks keep the design actool was built with.
//

import Foundation

/// The looks macOS draws an app icon in (System Settings ▸ Appearance ▸ Icon and widget style).
public nonisolated enum IconLook: String, CaseIterable, Identifiable, Hashable, Sendable {
  case `default`, dark, clear, tinted

  public var id: String { rawValue }
}

#if os(macOS)
import AppKit
import ObjectiveC

/// IconServices' compositor, reached through the Objective-C runtime (a private framework, so every step is
/// checked and a missing piece makes `render` answer nil: the caller falls back to actool's pictures).
nonisolated enum SystemIconCompositor {
  private static let framework = "/System/Library/PrivateFrameworks/IconServices.framework/IconServices"
  private static let isLoaded: Bool = dlopen(framework, RTLD_NOW) != nil

  /// `looks` of the app icon `name` in the compiled `catalog` (an `Assets.car`) at each pixel size, as straight
  /// RGBA8 rows; nil when this system's IconServices can't draw it. Tinted takes `tint`, the others ignore it.
  static func render(
    catalog: URL, name: String, looks: [IconLook], sizes: [Int], tint: IconColor
  ) -> [IconLook: [Int: [UInt8]]]? {
    guard isLoaded, let resource = resource(catalog: catalog, name: name) else { return nil }
    var out: [IconLook: [Int: [UInt8]]] = [:]
    for look in looks {
      var bySize: [Int: [UInt8]] = [:]
      for size in sizes {
        guard let image = image(resource, look: look, size: size, tint: tint) else { return nil }
        bySize[size] = IconGenerator.straightRGBA(image, size: size)
      }
      out[look] = bySize
    }
    return out
  }

  /// IconServices' resource for the catalog's icon stack (`ISIconStackAssetCatalogResource`).
  private static func resource(catalog: URL, name: String) -> NSObject? {
    typealias Make = @convention(c) (AnyClass, Selector, NSURL, NSString, UnsafeMutablePointer<NSError?>?) -> AnyObject?
    let selector = NSSelectorFromString("assetCatalogResourceWithURL:imageName:error:")
    guard let cls = NSClassFromString("ISAssetCatalogResource"), let method = class_getClassMethod(cls, selector)
    else { return nil }
    let make = unsafeBitCast(method_getImplementation(method), to: Make.self)
    var error: NSError?
    guard let resource = make(cls, selector, catalog as NSURL, name as NSString, &error) as? NSObject,
      resource.responds(to: NSSelectorFromString("setCompositingDescriptor:")),
      resource.responds(to: NSSelectorFromString("imageForSize:scale:"))
    else { return nil }
    return resource
  }

  /// The look at `size` pixels: an image descriptor (appearance: 0 light, 1 dark; variant: 0 the icon's colors,
  /// 2 clear or, with a tint, tinted) turned into the compositing descriptor the resource draws with.
  private static func image(_ resource: NSObject, look: IconLook, size: Int, tint: IconColor) -> CGImage? {
    guard let descriptorClass = NSClassFromString("ISImageDescriptor") as? NSObject.Type,
      let compositingClass = NSClassFromString("ISCompositingDescriptor") as? NSObject.Type
    else { return nil }
    let initSize = NSSelectorFromString("initWithSize:scale:")
    guard descriptorClass.instancesRespond(to: initSize),
      descriptorClass.instancesRespond(to: NSSelectorFromString("setAppearance:")),
      descriptorClass.instancesRespond(to: NSSelectorFromString("setAppearanceVariant:")),
      descriptorClass.instancesRespond(to: NSSelectorFromString("setTintColor:")),
      compositingClass.instancesRespond(to: NSSelectorFromString("initWithImageDescriptor:"))
    else { return nil }
    typealias InitSize = @convention(c) (AnyObject, Selector, CGSize, CGFloat) -> UnsafeMutableRawPointer?
    let side = CGFloat(size)
    guard let descriptor = retained(unsafeBitCast(
      class_getMethodImplementation(descriptorClass, initSize), to: InitSize.self)(
        descriptorClass.alloc(), initSize, CGSize(width: side, height: side), 1)) as? NSObject
    else { return nil }
    descriptor.setValue(look == .dark || look == .tinted ? 1 : 0, forKey: "appearance")
    descriptor.setValue(look == .clear || look == .tinted ? 2 : 0, forKey: "appearanceVariant")
    if look == .tinted {
      guard let color = ifColor(tint) else { return nil }
      descriptor.setValue(color, forKey: "tintColor")
    }
    guard let compositing = compositingClass.alloc()
      .perform(NSSelectorFromString("initWithImageDescriptor:"), with: descriptor)?.takeRetainedValue() as? NSObject
    else { return nil }
    resource.setValue(compositing, forKey: "compositingDescriptor")

    typealias ImageForSize = @convention(c) (AnyObject, Selector, CGSize, CGFloat) -> AnyObject?
    let imageForSize = NSSelectorFromString("imageForSize:scale:")
    guard let implementation = class_getMethodImplementation(type(of: resource), imageForSize),
      let image = unsafeBitCast(implementation, to: ImageForSize.self)(
        resource, imageForSize, CGSize(width: side, height: side), 1) as? NSObject
    else { return nil }
    if image.responds(to: NSSelectorFromString("placeholder")), image.value(forKey: "placeholder") as? Bool == true {
      return nil
    }
    typealias CGImageGetter = @convention(c) (AnyObject, Selector) -> Unmanaged<CGImage>?
    let cgImage = NSSelectorFromString("CGImage")
    guard image.responds(to: cgImage), let getter = class_getMethodImplementation(type(of: image), cgImage) else {
      return nil
    }
    return unsafeBitCast(getter, to: CGImageGetter.self)(image, cgImage)?.takeUnretainedValue()
  }

  /// IconServices' color (`IFColor`) for the tint.
  private static func ifColor(_ color: IconColor) -> NSObject? {
    typealias InitRGBA = @convention(c) (AnyObject, Selector, CGFloat, CGFloat, CGFloat, CGFloat)
      -> UnsafeMutableRawPointer?
    let selector = NSSelectorFromString("initWithRed:green:blue:alpha:")
    guard let cls = NSClassFromString("IFColor") as? NSObject.Type, cls.instancesRespond(to: selector) else {
      return nil
    }
    return retained(unsafeBitCast(class_getMethodImplementation(cls, selector), to: InitRGBA.self)(
      cls.alloc(), selector, color.r, color.g, color.b, color.a)) as? NSObject
  }

  /// The object an `init…` returned: it comes back retained (and consumed the allocation it was called on).
  private static func retained(_ pointer: UnsafeMutableRawPointer?) -> AnyObject? {
    pointer.map { Unmanaged<AnyObject>.fromOpaque($0).takeRetainedValue() }
  }
}

private extension NSObject {
  /// `+alloc`, which Swift hides. Its +1 is the one the `init…` called on it consumes.
  nonisolated static func alloc() -> AnyObject {
    perform(NSSelectorFromString("alloc")).takeUnretainedValue()
  }
}
#endif
