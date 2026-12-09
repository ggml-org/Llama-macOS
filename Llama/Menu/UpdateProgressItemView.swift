import AppKit

/// The model page's row for an update in flight: "Pause update" while it
/// downloads, "Resume update" once paused, with how much has landed on the
/// right. It takes the place of "Update available" for as long as the update
/// runs, and follows the action-row grammar of the rest of the page (glyph +
/// label naming what a click does, metadata trailing) -- so it's laid out like
/// `ActionItemView`, but its content changes with every progress tick, which
/// that view's fixed label and detail can't.
///
/// Cancel isn't here: the list row's hover X still discards the update, and
/// Delete on this page stops it before deleting the model.
final class UpdateProgressItemView: ItemView {
  private let model: Model
  private let modelManager: ModelManager
  private let actionHandler: ModelActionHandler

  private let iconView = NSImageView()
  private let label = Theme.primaryLabel("")
  private let detailLabel = Theme.secondaryLabel("")

  /// Which of the pause/play pair is drawn, so `refresh()` rebuilds the glyph
  /// only when the state flips rather than on every progress tick. Nil until
  /// the first `refresh()`.
  private var showsPaused: Bool?

  init(model: Model, modelManager: ModelManager, actionHandler: ModelActionHandler) {
    self.model = model
    self.modelManager = modelManager
    self.actionHandler = actionHandler
    super.init(frame: .zero)

    // Same fixed glyph slot as `ActionItemView`, so the label lines up with the
    // page's other action rows.
    iconView.translatesAutoresizingMaskIntoConstraints = false
    iconView.widthAnchor.constraint(equalToConstant: 20).isActive = true

    // Tabular digits so the byte count doesn't jitter as it climbs.
    detailLabel.font = Theme.Fonts.secondaryTabular
    detailLabel.textColor = Theme.Colors.textSecondary

    let stack = NSStackView(views: [iconView, label, .flexibleSpacer(), detailLabel])
    stack.orientation = .horizontal
    stack.alignment = .centerY
    stack.spacing = 4
    contentView.addSubview(stack)
    stack.pinToSuperview()

    NSLayoutConstraint.activate([
      widthAnchor.constraint(equalToConstant: Layout.menuWidth),
      heightAnchor.constraint(equalToConstant: 28),
    ])

    addGesture(action: #selector(didClick))
    refresh()
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  @objc private func didClick() {
    // Pauses a live update, resumes a paused one -- the same call a fresh
    // download's row makes on click.
    actionHandler.performPrimaryAction(for: model)
    refresh()
  }

  /// Re-reads the transfer state. Called on every progress tick (see
  /// `MenuController.refresh`). The page rebuilds once the update finishes or
  /// is cancelled, which drops this row, so only the two in-flight states need
  /// drawing here.
  func refresh() {
    let paused: Bool
    let bytes: Int64
    let total: Int64
    switch modelManager.status(for: model) {
    case .downloading(let progress):
      paused = false
      bytes = progress.completedUnitCount
      total = progress.totalUnitCount
    case .paused(let pausedBytes, let pausedTotal):
      paused = true
      bytes = pausedBytes
      total = pausedTotal
    case .installed, .available:
      return
    }

    detailLabel.stringValue = "\(Format.bytesAdaptive(bytes)) of \(Format.bytesAdaptive(total))"

    guard showsPaused != paused else { return }
    showsPaused = paused
    label.stringValue = paused ? "Resume update" : "Pause update"
    // Accent while live, like the list row's pause glyph: it's the one thing on
    // the page that's changing. Paused drops to the page's usual glyph tint.
    Theme.configure(
      iconView, symbol: paused ? "play.circle" : "pause.circle",
      color: paused ? Theme.Colors.modelIconTint : .controlAccentColor, pointSize: 14)
  }
}
