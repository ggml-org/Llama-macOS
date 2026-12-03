import AppKit

/// Custom separator view with controllable width and color.
final class SeparatorView: NSView {
  private let line = NSView()
  private let isDashed: Bool
  private let dashLayer = CAShapeLayer()

  /// `height` is the whole item, the hairline centered in it. 12 matches the
  /// list's density; a model page passes `pageHeight`, since its few rows sit
  /// in roomier sections.
  ///
  /// `dashed` draws a lighter split inside a list rather than between
  /// sections (the pinned models above the rest of Installed): dashed, and
  /// starting at the rows' text instead of their icons, so it can't be
  /// mistaken for the full-width solid lines that separate sections.
  init(height: CGFloat = 12, dashed: Bool = false) {
    isDashed = dashed
    super.init(frame: .zero)
    translatesAutoresizingMaskIntoConstraints = false

    heightAnchor.constraint(equalToConstant: height).isActive = true
    widthAnchor.constraint(equalToConstant: Layout.menuWidth).isActive = true

    line.translatesAutoresizingMaskIntoConstraints = false
    line.wantsLayer = true

    addSubview(line)

    // Align with content (outer + inner padding)
    // This makes the separator start where the text starts, which is "wider" than standard system separator
    // and "closer to the edges" (13px vs ~16px).
    let padding = Layout.outerHorizontalPadding + Layout.innerHorizontalPadding

    NSLayoutConstraint.activate([
      line.heightAnchor.constraint(equalToConstant: 1),
      line.centerYAnchor.constraint(equalTo: centerYAnchor),
      line.leadingAnchor.constraint(
        equalTo: leadingAnchor,
        constant: padding + (dashed ? Layout.iconViewSize + Layout.iconTextSpacing : 0)),
      line.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -padding),
    ])

    // Dashed: the line view stays clear and a stroked path draws the dashes;
    // only the color is left to `updateLayer`, since it follows the appearance.
    if dashed {
      dashLayer.lineWidth = 1
      dashLayer.lineDashPattern = [3, 3]
      line.layer?.addSublayer(dashLayer)
    }
  }

  /// Separator height on a model page: 4pt more breathing room around each
  /// hairline than the list's, so the page's sections (header, actions,
  /// footer) read as separate blocks rather than one run of rows.
  static let pageHeight: CGFloat = 16

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  override func updateLayer() {
    // Same color either way: the dashes are the solid hairline, broken up.
    if isDashed {
      dashLayer.strokeColor = Theme.Colors.separator.cgColor
    } else {
      line.layer?.backgroundColor = Theme.Colors.separator.cgColor
    }
  }

  override func layout() {
    super.layout()
    guard isDashed else { return }
    // Along the middle of the 1pt line view, so the stroke covers it exactly.
    let path = CGMutablePath()
    path.move(to: CGPoint(x: 0, y: 0.5))
    path.addLine(to: CGPoint(x: line.bounds.width, y: 0.5))
    dashLayer.path = path
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    updateLayer()
  }
}
