import AppKit

/// One per-model settings row on the model page: **Draft** (the
/// speculative-decoding draft file) or **LoRA** (the adapter GGUF). Clicking
/// opens the picker page -- the cache-detected candidates plus "Choose
/// file…" -- not the panel straight away: detection is the point, the panel
/// is the fallback for a file the cache doesn't hold.
///
/// Each row is its own menu item, so the two highlight and click
/// independently -- one shared item for both read as one control.
///
/// Precedence mirrors generation (see `ModelManager.generatedModelSections`
/// and `Model.effectiveDraftHead`): a key pinned in `models.user.ini`
/// renders as a read-only, inert row -- the app never writes that file, so
/// a value it owns can't be changed here -- then the manual pick, then
/// auto-detection for the draft. Chat models only: speculative decoding and
/// LoRA adapters are generation features, and the page already drops the
/// chat actions for the other kinds.
final class DraftLoraRowView: ItemView {
  /// Which setting the row configures.
  enum Kind {
    case draft
    case lora
  }

  private let kind: Kind
  private let model: Model

  init(kind: Kind, model: Model) {
    self.kind = kind
    self.model = model
    super.init(frame: .zero)
    setupLayout()
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  /// Everything the row renders: the leading glyph and label, the value text
  /// and its tint, the tooltips, and whether a manual pick can be cleared.
  private struct RowState {
    var symbol: String
    var label: String
    var detail: String
    var detailColor: NSColor = Theme.Colors.textSecondary
    var rowToolTip: String?
    var rowAction: Selector?
    var hasClear = false
    var clearToolTip: String?
    var clearAction: Selector?
  }

  /// What the row renders right now. Recomputed per access -- a menu rebuild
  /// recreates the view, and the settings-change notification arrives while
  /// the menu is open, so nothing goes stale within one build.
  private var state: RowState {
    kind == .draft ? draftState : loraState
  }

  /// A row whose value `models.user.ini` owns is inert: no click target and
  /// no hover light -- lighting a row that can't be acted on invites a click
  /// that does nothing.
  override var highlightEnabled: Bool { state.rowAction != nil }

  // MARK: - Layout

  private func setupLayout() {
    let state = self.state
    heightAnchor.constraint(equalToConstant: 28).isActive = true

    let glyph = NSImageView()
    Theme.configure(
      glyph, symbol: state.symbol, tooltip: state.rowToolTip,
      color: Theme.Colors.modelIconTint, pointSize: 12)
    // Fixed-width glyph slot so the two rows' labels column-align, like the
    // action rows below the separator.
    glyph.widthAnchor.constraint(equalToConstant: 20).isActive = true

    let titleLabel = Theme.primaryLabel(state.label)
    titleLabel.toolTip = state.rowToolTip
    let detailLabel = Theme.tertiaryLabel(state.detail)
    detailLabel.toolTip = state.rowToolTip
    detailLabel.textColor = state.detailColor
    detailLabel.maximumNumberOfLines = 1
    detailLabel.lineBreakMode = .byTruncatingTail
    // The value gives way first: long filenames truncate instead of squeezing
    // the label or pushing past the menu width.
    detailLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

    let content = NSStackView(views: [glyph, titleLabel, .flexibleSpacer(), detailLabel])
    content.orientation = .horizontal
    content.alignment = .centerY
    content.spacing = 4
    content.translatesAutoresizingMaskIntoConstraints = false
    content.toolTip = state.rowToolTip
    contentView.addSubview(content)

    // The row's click target is everything left of the ×, each target a
    // gesture on its own plain container: a gesture only sees hits on its own
    // view or descendants, so the two never fight over a click (the pattern
    // the footer's inline links use). The × sits in a container view rather
    // than on the image view itself -- an NSImageView hit-tests transparent
    // pixels as misses, and the glyph doesn't fill its box.
    NSLayoutConstraint.activate([
      content.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
      content.topAnchor.constraint(equalTo: contentView.topAnchor),
      content.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
    ])

    if let rowAction = state.rowAction {
      content.addGestureRecognizer(NSClickGestureRecognizer(target: self, action: rowAction))
    }

    if state.hasClear {
      let clear = NSView()
      clear.translatesAutoresizingMaskIntoConstraints = false
      clear.toolTip = state.clearToolTip
      // Activates the size constraints itself -- a statement, not an array
      // element (returning Void, it would poison the literal's type).
      Layout.constrainToIconSize(clear, size: 20)
      if let clearAction = state.clearAction {
        clear.addGestureRecognizer(NSClickGestureRecognizer(target: self, action: clearAction))
      }
      let clearGlyph = NSImageView()
      Theme.configure(
        clearGlyph, symbol: "xmark.circle.fill", tooltip: state.clearToolTip,
        color: Theme.Colors.textTertiary, pointSize: 12)
      clear.addSubview(clearGlyph)
      contentView.addSubview(clear)

      NSLayoutConstraint.activate([
        clear.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
        clear.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
        clearGlyph.centerXAnchor.constraint(equalTo: clear.centerXAnchor),
        clearGlyph.centerYAnchor.constraint(equalTo: clear.centerYAnchor),
        content.trailingAnchor.constraint(equalTo: clear.leadingAnchor, constant: -4),
      ])
    } else {
      NSLayoutConstraint.activate([
        content.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
      ])
    }
  }

  // MARK: - Row state

  /// The draft row's value, in the precedence generation uses: a pin in
  /// `models.user.ini` (read-only), the manual pick, then auto-detection.
  private var draftState: RowState {
    // Any draft key pinned in the user file is the file's to own: the app
    // never writes that file, so the row reports the pin instead of
    // offering to replace it -- the same treatment a pinned `ctx-size`
    // gets in the context section. Any of the three, not just the model
    // path: the merge is per-key, and generation skips its own draft keys
    // wholesale then (`UserModelOverrides.draftSpecPinned`), so the row
    // and the ini agree on who's in charge. What's pinned goes in the
    // tooltip; the detail stays short enough to read in full.
    if UserModelOverrides.draftSpecPinned(for: model.id) {
      return RowState(
        symbol: "bolt",
        label: "Draft",
        detail: "set in \(UserModelOverrides.filename)",
        rowToolTip: """
          Remove spec-type / spec-draft-model / spec-draft-n-max from \
          \((UserModelOverrides.fileURL.path as NSString).abbreviatingWithTildeInPath) \
          to choose a draft here again.
          """
      )
    }

    if let manual = UserSettings.manualDraftPath(for: model.id) {
      let exists = FileManager.default.fileExists(atPath: manual)
      // The filename, and only the filename -- in the row and in the tooltip.
      // A cache blob's last component is a 64-character digest and its full
      // path a wall of characters, so `CachePath` recovers the snapshot entry's
      // name; a path outside the cache is already just its filename.
      let name = CachePath.displayName(for: manual)
      return RowState(
        symbol: "bolt",
        label: "Draft",
        detail: name,
        detailColor: exists ? Theme.Colors.textSecondary : Theme.Colors.destructive,
        rowToolTip: exists
          ? "Drafting with \(ManualDraft.specType(forPath: manual)) — \(name). Click to choose a different file."
          : "The draft file \(name) is gone, so nothing is drafting. Choose another file, or clear to go back to auto-detection.",
        rowAction: #selector(didClickDraftRow),
        hasClear: true,
        clearToolTip: "Remove the manual draft — back to auto-detection",
        clearAction: #selector(didClickClearDraft)
      )
    }

    if let head = model.draftHead {
      return RowState(
        symbol: "bolt",
        label: "Draft",
        detail: "Auto · \(head.label)",
        rowToolTip: """
          Drafting automatically with the detected \(head.label) head. \
          Click to choose a draft of your own instead.
          """,
        rowAction: #selector(didClickDraftRow)
      )
    }

    return RowState(
      symbol: "bolt",
      label: "Draft",
      detail: "None",
      rowToolTip: """
        No draft head detected for this model. Click to choose a draft GGUF \
        for speculative decoding — a dflash-/mtp- head, or any model that \
        shares the target's tokenizer.
        """,
      rowAction: #selector(didClickDraftRow)
    )
  }

  /// The LoRA row's value: a pin in `models.user.ini` (read-only), the
  /// manual pick, or none. LoRA has no auto-detection -- nothing adapts
  /// until an adapter is attached.
  private var loraState: RowState {
    if UserModelOverrides.overriddenValue("lora", for: model.id) != nil {
      return RowState(
        symbol: "puzzlepiece",
        label: "LoRA",
        detail: "set in \(UserModelOverrides.filename)",
        rowToolTip: """
          Remove lora from \
          \((UserModelOverrides.fileURL.path as NSString).abbreviatingWithTildeInPath) \
          to choose an adapter here again.
          """
      )
    }

    if let manual = UserSettings.loraPath(for: model.id) {
      let exists = FileManager.default.fileExists(atPath: manual)
      // As the draft row above: the snapshot entry's filename for a cache
      // blob, the plain filename otherwise -- never the digest, never the path.
      let name = CachePath.displayName(for: manual)
      return RowState(
        symbol: "puzzlepiece",
        label: "LoRA",
        detail: name,
        detailColor: exists ? Theme.Colors.textSecondary : Theme.Colors.destructive,
        rowToolTip: exists
          ? "Adapter: \(name). Click to choose a different file."
          : "The adapter file \(name) is gone. Choose another adapter, or clear to remove it.",
        rowAction: #selector(didClickLoraRow),
        hasClear: true,
        clearToolTip: "Remove the LoRA",
        clearAction: #selector(didClickClearLora)
      )
    }

    return RowState(
      symbol: "puzzlepiece",
      label: "LoRA",
      detail: "None",
      rowToolTip: "No adapter attached. Click to choose a LoRA GGUF for these weights.",
      rowAction: #selector(didClickLoraRow)
    )
  }

  // MARK: - Actions

  /// Navigation, like opening the model page itself: the menu stays up and
  /// the picker takes its place. The panel only appears from the picker's
  /// "Choose file…" row (see `MenuController.presentPickerPanel`).
  @objc private func didClickDraftRow() {
    MenuController.shared?.openDraftLoraPicker(modelId: model.id, kind: .draft)
  }

  @objc private func didClickLoraRow() {
    MenuController.shared?.openDraftLoraPicker(modelId: model.id, kind: .lora)
  }

  /// Clearing doesn't navigate: the settings-change notification rebuilds
  /// the open menu in place, like the context picker's segment clicks.
  @objc private func didClickClearDraft() {
    UserSettings.setManualDraftPath(nil, for: model.id)
  }

  @objc private func didClickClearLora() {
    UserSettings.setLoraPath(nil, for: model.id)
  }
}