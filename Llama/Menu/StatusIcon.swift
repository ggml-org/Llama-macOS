import AppKit

/// Draws the menu bar icon.
enum StatusIcon {
  /// The menu bar glyph, badged with the SF Symbol `badge` if there is one.
  ///
  /// The badge is drawn into the same template image as the glyph (a monochrome
  /// corner disc with a symbol knocked out), so the whole thing keeps the
  /// system's menu-bar tinting and scaling -- no colored overlay needed.
  static func image(badge: String?) -> NSImage? {
    let base =
      NSImage(named: "MenuIcon")
      ?? NSImage(systemSymbolName: "brain", accessibilityDescription: nil)

    if let badge, let base {
      return badgedTemplate(base: base, symbolName: badge)
    }
    base?.isTemplate = true
    return base
  }

  /// Composites the menu bar glyph with a small badge in the top-right corner: a
  /// filled disc with `symbolName` knocked out of it, ringed by a thin
  /// transparent halo so it reads as separate from the glyph. Kept a template
  /// (fill colors are irrelevant -- the menu bar re-tints the whole image).
  private static func badgedTemplate(base: NSImage, symbolName: String) -> NSImage {
    let size = base.size
    let image = NSImage(size: size, flipped: false) { rect in
      base.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1)
      guard let ctx = NSGraphicsContext.current else { return true }

      // Badge disc tangent to the top-right corner (stays within the canvas, so
      // it never clips).
      let d = (size.height * 0.6).rounded()
      let disc = NSRect(x: size.width - d, y: size.height - d, width: d, height: d)

      // Punch a 1pt transparent ring around the disc to separate it from the glyph.
      ctx.compositingOperation = .destinationOut
      NSColor.black.setFill()
      NSBezierPath(ovalIn: disc.insetBy(dx: -1, dy: -1)).fill()

      // Solid disc.
      ctx.compositingOperation = .sourceOver
      NSColor.black.setFill()
      NSBezierPath(ovalIn: disc).fill()

      // Knock the symbol out of the disc.
      if let symbol = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
        .withSymbolConfiguration(.init(pointSize: d * 0.6, weight: .heavy))
      {
        let s = symbol.size
        let symRect = NSRect(
          x: disc.midX - s.width / 2, y: disc.midY - s.height / 2, width: s.width, height: s.height)
        symbol.draw(in: symRect, from: .zero, operation: .destinationOut, fraction: 1)
      }
      return true
    }
    image.isTemplate = true
    return image
  }
}
