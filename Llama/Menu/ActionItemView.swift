import AppKit

/// A labeled action row on a model page: leading SF symbol glyph + title,
/// styled like a regular menu item (hover highlight, full-row click target).
/// Used instead of bezel buttons, which read as dialog chrome inside a menu
/// and gray out whenever the app isn't frontmost (menu bar apps usually
/// aren't).
final class ActionItemView: ItemView {
  private let onAction: (ActionItemView) -> Void
  private let iconView = NSImageView()
  private let symbol: String
  private let label: NSTextField
  private let title: String
  /// Kept so `disarm` can restore the glyph and label after the armed state's red tint.
  private let iconColor: NSColor
  private let iconSize: CGFloat
  private let labelColor: NSColor?

  /// When non-nil, the row confirms inline instead of firing on first click:
  /// the first click arms it (swapping the label to `confirmTitle`), and only a
  /// second click within `confirmWindow` runs `onAction`. Disarms on timeout,
  /// restoring the original title. Nil = fire immediately.
  private let confirmTitle: String?
  private var isArmed = false
  private var disarmWorkItem: DispatchWorkItem?
  private static let confirmWindow: TimeInterval = 3.0

  /// - Parameters:
  ///   - title: Row label, e.g. "Chat".
  ///   - symbol: SF symbol name for the leading glyph.
  ///   - iconColor: Glyph tint. Rows share the default; Update's accent
  ///     tint is what sets it apart as news.
  ///   - iconSize: Glyph point size -- a circled symbol needs a little more
  ///     than the bare ones, since its mark fills only part of the circle.
  ///   - detail: Optional trailing metadata (e.g. Delete's disk footprint).
  ///   - confirmTitle: When set, requires an inline two-step confirm (see above).
  ///   - onAction: Invoked on click (or the confirming second click).
  init(
    title: String,
    symbol: String,
    iconColor: NSColor = Theme.Colors.modelIconTint,
    iconSize: CGFloat = 12,
    detail: String? = nil,
    confirmTitle: String? = nil,
    onAction: @escaping (ActionItemView) -> Void
  ) {
    self.onAction = onAction
    self.symbol = symbol
    self.title = title
    self.confirmTitle = confirmTitle
    self.label = Theme.primaryLabel(title)
    self.labelColor = label.textColor
    self.iconColor = iconColor
    self.iconSize = iconSize
    super.init(frame: .zero)

    // Rows share one style at rest, including Delete: a red tint there would
    // only pull the eye toward the item you least want misclicked. Delete turns
    // red once armed (see `arm`), where the warning is the point. The exception
    // at rest is Update, which passes an accent tint: there the pull toward it
    // is the point.
    Theme.configure(iconView, symbol: symbol, color: iconColor, pointSize: iconSize)

    // Fixed-width glyph slot so labels column-align across rows regardless of
    // each symbol's natural width.
    iconView.translatesAutoresizingMaskIntoConstraints = false
    iconView.widthAnchor.constraint(equalToConstant: 20).isActive = true

    let stack = NSStackView(views: [iconView, label])
    stack.orientation = .horizontal
    stack.alignment = .centerY
    stack.spacing = 4

    // Trailing metadata in the dimmed secondary style, pushed to the far
    // edge -- context for the action, not part of its label.
    if let detail {
      stack.addArrangedSubview(.flexibleSpacer())
      stack.addArrangedSubview(Theme.tertiaryLabel(detail))
    }
    contentView.addSubview(stack)
    stack.pinToSuperview()

    heightAnchor.constraint(equalToConstant: 28).isActive = true

    addGesture(action: #selector(didClick))
  }

  convenience init(
    title: String,
    symbol: String,
    iconColor: NSColor = Theme.Colors.modelIconTint,
    iconSize: CGFloat = 12,
    detail: String? = nil,
    confirmTitle: String? = nil,
    onAction: @escaping () -> Void
  ) {
    self.init(
      title: title, symbol: symbol, iconColor: iconColor, iconSize: iconSize,
      detail: detail, confirmTitle: confirmTitle
    ) { _ in onAction() }
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  /// Briefly swaps the glyph for a checkmark to confirm the action landed
  /// (used by Copy model ID). Restores the original symbol after a beat.
  func flashConfirmation() {
    Theme.configure(iconView, symbol: "checkmark", color: iconColor, pointSize: iconSize)
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
      guard let self else { return }
      Theme.configure(
        self.iconView, symbol: self.symbol, color: self.iconColor, pointSize: self.iconSize)
    }
  }

  @objc private func didClick() {
    // No inline confirmation configured -- fire straight away.
    guard let confirmTitle else {
      onAction(self)
      return
    }
    // First click arms; second (confirming) click within the window fires.
    if isArmed {
      disarm()
      onAction(self)
    } else {
      arm(with: confirmTitle)
    }
  }

  /// Swaps the label to the confirm prompt, in red (glyph and text) -- the
  /// usual cue that the next click destroys something -- and schedules an
  /// auto-disarm so a stray first click doesn't leave the row stuck armed.
  private func arm(with confirmTitle: String) {
    isArmed = true
    label.stringValue = confirmTitle
    label.textColor = Theme.Colors.destructive
    Theme.configure(iconView, symbol: symbol, color: Theme.Colors.destructive, pointSize: iconSize)
    let workItem = DispatchWorkItem { [weak self] in self?.disarm() }
    disarmWorkItem = workItem
    DispatchQueue.main.asyncAfter(deadline: .now() + Self.confirmWindow, execute: workItem)
  }

  /// Restores the original label and cancels any pending auto-disarm.
  private func disarm() {
    disarmWorkItem?.cancel()
    disarmWorkItem = nil
    guard isArmed else { return }
    isArmed = false
    label.stringValue = title
    label.textColor = labelColor
    Theme.configure(iconView, symbol: symbol, color: iconColor, pointSize: iconSize)
  }

  // No disarm on hover-out: the menu clears its highlighted item on every click
  // in a row (rows are enabled items, see `NSMenuItem.viewItem`), so a
  // highlight-driven disarm undid the arming click straight away and Delete
  // never asked for its second click. The timeout alone cancels a stray click.
}
