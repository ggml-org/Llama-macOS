import AppKit

/// Header row above a menu section (e.g. "Installed", "Recommended for your
/// Mac"). Shows the section title, optionally followed by a link (e.g. the
/// running server's /models endpoint above the Installed section).
final class SectionHeaderView: ItemView {
  private var linkUrl: URL?

  init(title: String = "Installed", linkText: String? = nil, linkUrl: URL? = nil) {
    self.linkUrl = linkUrl
    super.init(frame: .zero)

    let titleLabel = Theme.secondaryLabel()
    titleLabel.textColor = Theme.Colors.textPrimary
    titleLabel.stringValue = title
    titleLabel.maximumNumberOfLines = 1
    titleLabel.lineBreakMode = .byTruncatingTail
    titleLabel.cell?.truncatesLastVisibleLine = true
    titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

    let titleRow: NSView
    if let linkText, linkUrl != nil {
      let linkLabel = Theme.secondaryLabel()
      linkLabel.attributedStringValue = NSAttributedString(
        string: linkText,
        attributes: [
          .foregroundColor: NSColor.linkColor,
          .font: Theme.Fonts.secondary,
        ])
      linkLabel.isSelectable = false
      addGesture(to: linkLabel, action: #selector(openLink))

      let row = NSStackView(views: [titleLabel, linkLabel])
      row.orientation = .horizontal
      row.spacing = 4
      row.alignment = .firstBaseline
      titleRow = row
    } else {
      titleRow = titleLabel
    }

    let rootStack = NSStackView(views: [titleRow, .flexibleSpacer()])
    rootStack.orientation = .horizontal
    rootStack.alignment = .centerY
    rootStack.spacing = 6

    contentView.addSubview(rootStack)
    rootStack.pinToSuperview()
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  override var highlightEnabled: Bool { false }

  @objc private func openLink() {
    if let linkUrl {
      openInBrowser(linkUrl)
    }
  }
}
