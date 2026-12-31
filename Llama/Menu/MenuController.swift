import AppKit
import Foundation
import UniformTypeIdentifiers

/// Controls the status bar item and its AppKit menu.
/// Breaks menu construction into section helpers so each concern stays focused.
@MainActor
final class MenuController: NSObject, NSMenuDelegate {
  /// The live status-bar menu controller, set when `AppDelegate` creates it at launch.
  static private(set) var shared: MenuController?

  private let statusItem: NSStatusItem
  private let modelManager = ModelManager.shared
  private let server = LlamaServer.shared
  private let actionHandler = ModelActionHandler()
  /// Runs Sparkle's update check. Handed in by the app delegate, which owns
  /// the updater.
  private let checkForUpdates: () -> Void

  // Section State
  /// The installed model whose detail page is currently replacing the list.
  /// Reset when the menu closes, so every fresh open starts at the model list.
  private var selectedModelId: String?

  /// The Draft/LoRA picker page open on top of a model page, if any: which
  /// model's setting is being picked, which one, and the cache candidates
  /// scanned when the picker opened. Reset when the menu closes, like the
  /// selection above.
  private var pickerTarget: (
    modelId: String, kind: DraftLoraRowView.Kind, candidates: [CacheCandidate]
  )?

  /// Whether the Installed list is showing all rows vs. the collapsed first few.
  /// Reset on menu close so each open starts collapsed.
  private var isInstalledListExpanded = false

  /// Web catalog the Discover "Browse models" link points at — more models live
  /// here. Matches the empty-state browse link.
  ///
  /// `ref` marks the visit as coming from the app. A link opened from a native
  /// app carries no referrer, so without it these arrivals are indistinguishable
  /// from people typing the address in. Analytics reads `ref` as the traffic
  /// source with no setup on the site.
  ///
  /// Named per platform, not per app: a Windows build wants its own value, and
  /// renaming this one later would split the series where it's most worth
  /// comparing.
  private static let browseCatalogUrl = URL(string: "https://llama.app/models?ref=llama-macos")!

  /// Featured catalog suggestions for the Discover section. Fetched from the
  /// remote catalog on launch (and on menu-open if still empty); empty when the
  /// fetch hasn't landed or failed, in which case the section simply doesn't show.
  private var discoverSuggestions: [Catalog.Suggestion] = []
  private var isLoadingDiscover = false

  /// Set of managed model ids reflected in the menu as last built. Lets the
  /// progress observer distinguish a membership change (a download started or
  /// stopped — needs a full rebuild so rows appear/disappear) from a plain
  /// progress tick (just refresh the existing rows). Without this, a download
  /// kicked off from Discover wouldn't surface as a row until the next rebuild.
  private var renderedManagedIds: Set<String> = []

  private var hintPopover: HintPopover?

  /// A download has finished that the user hasn't seen yet (i.e. hasn't opened
  /// the menu since). Drives the checkmark badge on the icon; cleared the next
  /// time the menu opens. In-memory only -- downloads run only while the app is
  /// up, so there's nothing to persist.
  private var hasUnseenCompletion = false

  /// Whether the menu is currently open. Lets us treat a completion the user is
  /// already watching live as "seen", and drives the clear-on-open behaviour.
  private var isMenuOpen = false

  /// The (badge, dim) pair last applied to the status button, so the frequent
  /// `refresh()` calls during a download don't rebuild an identical icon image
  /// on every progress tick.
  private var appliedIcon: (symbol: String?, dim: CGFloat)?

  // Store observer tokens for proper cleanup
  private var observers: [NSObjectProtocol] = []

  init(checkForUpdates: @escaping () -> Void) {
    self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    self.checkForUpdates = checkForUpdates
    super.init()
    Self.shared = self

    configureStatusItem()
    setupObservers()
    showWelcomeIfNeeded()
    loadDiscoverSuggestions()
  }

  /// Fetches featured catalog suggestions in the background, then rebuilds the
  /// menu so the Discover section appears. No-op if a fetch is already in flight.
  private func loadDiscoverSuggestions() {
    guard !isLoadingDiscover else { return }
    isLoadingDiscover = true
    let systemMemoryMb = SystemMemory.memoryMb
    Task { [weak self] in
      let suggestions = await Catalog.fetchFeatured(systemMemoryMb: systemMemoryMb)
      await MainActor.run {
        guard let self else { return }
        self.isLoadingDiscover = false
        self.discoverSuggestions = suggestions
        self.rebuildMenuIfPossible()
      }
    }
  }

  /// Opens the menu programmatically, after `delay` seconds.
  ///
  /// `performClick` doesn't return while the menu is open -- it runs the menu's
  /// tracking loop right there. So it must never be called from inside a
  /// main-queue block (`DispatchQueue.main.async[After]`, or a notification
  /// observer registered with `queue: .main`): the main queue is serial, and
  /// that block wouldn't finish until the menu closed, so nothing else queued
  /// on it could run meanwhile -- including the `queue: .main` observers that
  /// push download progress and server state into the open menu, and any
  /// `@MainActor` task continuation. The menu would sit frozen on its first
  /// frame. A run loop timer (`perform(_:with:afterDelay:)`) isn't a
  /// main-queue block, so the queue keeps draining underneath the menu, as it
  /// does when the user opens it with a click.
  func openMenu(after delay: TimeInterval = 0) {
    perform(#selector(performOpenMenu), with: nil, afterDelay: delay)
  }

  @objc private func performOpenMenu() {
    statusItem.button?.performClick(nil)
  }

  private func showWelcomeIfNeeded() {
    guard !UserSettings.hasSeenWelcome else { return }

    // Show after a short delay to ensure the status item is visible
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
      guard let self else { return }
      self.showHint("Hello, I'm Llama")
      UserSettings.hasSeenWelcome = true
    }
  }

  /// Shows a short speech-bubble message anchored to the menu bar icon.
  /// Replaces any currently visible hint.
  func showHint(_ message: String) {
    let popover = HintPopover(message: message)
    popover.show(from: statusItem)
    hintPopover = popover
  }

  private func configureStatusItem() {
    updateStatusIcon()

    let menu = NSMenu()
    menu.delegate = self
    menu.autoenablesItems = false
    statusItem.menu = menu
  }

  /// Icon opacity for the current server state: full when a model is loaded, mid
  /// while loading, dim when idle.
  private var statusIconDimAlpha: CGFloat {
    if server.isAnyModelLoaded { return 1.0 }
    if server.isAnyModelLoading { return 0.7 }
    return 0.4
  }

  /// The SF Symbol to badge the icon with, or nil for a plain icon. Live download
  /// activity takes precedence over an unseen completion -- while anything is
  /// downloading we show the down-arrow; once it all settles, a checkmark flags a
  /// completion the user hasn't seen yet.
  private var statusBadgeSymbol: String? {
    if !modelManager.downloadingModels.isEmpty { return "arrow.down" }
    if hasUnseenCompletion { return "checkmark" }
    return nil
  }

  /// Applies the current icon to the status button. The badge is drawn into the
  /// same template image as the glyph (a monochrome corner disc with a symbol
  /// knocked out), so the whole thing keeps the system's menu-bar tinting and
  /// scaling and dims together via `alphaValue` -- no colored overlay needed.
  private func updateStatusIcon() {
    guard let button = statusItem.button else { return }
    let symbol = statusBadgeSymbol
    let dim = statusIconDimAlpha
    guard appliedIcon == nil || appliedIcon! != (symbol, dim) else { return }
    appliedIcon = (symbol, dim)

    let base =
      NSImage(named: "MenuIcon")
      ?? NSImage(systemSymbolName: "brain", accessibilityDescription: nil)

    if let symbol, let base {
      button.image = badgedTemplate(base: base, symbolName: symbol)
    } else {
      base?.isTemplate = true
      button.image = base
    }
    button.alphaValue = dim
  }

  /// Composites the menu bar glyph with a small badge in the top-right corner: a
  /// filled disc with `symbolName` knocked out of it, ringed by a thin
  /// transparent halo so it reads as separate from the glyph. Kept a template
  /// (fill colors are irrelevant -- the menu bar re-tints the whole image).
  private func badgedTemplate(base: NSImage, symbolName: String) -> NSImage {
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

  // MARK: - NSMenuDelegate

  func menuNeedsUpdate(_ menu: NSMenu) {
    guard menu === statusItem.menu else { return }
    rebuildMenu(menu)
  }

  func menuWillOpen(_ menu: NSMenu) {
    guard menu === statusItem.menu else { return }
    isMenuOpen = true
    // Opening the menu is the user seeing what finished -- clear the checkmark.
    // (A still-active download keeps its arrow: that's derived live from state.)
    if hasUnseenCompletion {
      hasUnseenCompletion = false
      updateStatusIcon()
    }
    modelManager.refreshDownloadedModels()
    // Retry the catalog fetch if it hasn't landed yet (e.g. offline at launch).
    if discoverSuggestions.isEmpty { loadDiscoverSuggestions() }
  }

  /// AppKit keeps at most one item highlighted per menu; mirror that state onto
  /// the rows so a dropped tracking event cannot leave a row lit.
  ///
  /// A click in a row also makes AppKit clear its highlighted item, though the
  /// pointer hasn't moved -- the row went blank until the next mouse move (e.g.
  /// Delete after its arming click). So a `nil` highlight keeps lit the row
  /// that's still under the pointer; one that really left the menu clears it.
  func menu(_ menu: NSMenu, willHighlight item: NSMenuItem?) {
    guard menu === statusItem.menu else { return }
    let lit = item ?? menu.items.first { ($0.view as? ItemView)?.containsPointer == true }
    for menuItem in menu.items {
      (menuItem.view as? ItemView)?.setHighlight(menuItem === lit)
    }
  }

  func menuDidClose(_ menu: NSMenu) {
    guard menu === statusItem.menu else { return }
    isMenuOpen = false

    // Reset navigation and section collapse state
    selectedModelId = nil
    pickerTarget = nil
    isInstalledListExpanded = false
  }

  // MARK: - Menu Construction

  private func rebuildMenu(_ menu: NSMenu) {
    menu.removeAllItems()

    // Resolve the selected model up front: it decides whether this is the model
    // page or the list, which in turn governs whether the server-status header
    // shows (the page swaps out the header too, not just the body). A selection
    // pointing at a model that's since disappeared (e.g. deleted) falls back to
    // the list. `managedModels` sorts/concats three lists, so snapshot it once —
    // the rest of the rebuild reuses it.
    let managed = modelManager.managedModels
    let pageModel = selectedModelId.flatMap { id in managed.first { $0.id == id } }
    if pageModel == nil { selectedModelId = nil }
    // A picker whose model has since disappeared falls back with the page.
    if let pickerTarget, pageModel?.id != pickerTarget.modelId {
      self.pickerTarget = nil
    }

    // Rows whose tags-hidden title (org prefix + name + params + quant) collides
    // with another installed model's get their id's leftover tags shown as a
    // tiebreaker -- e.g. two "gemma-3 4B Q4_0" installs where one is "it" and
    // one is "it qat". Counted over the full list, not just visible rows, so
    // titles don't change when the list collapses/expands.
    let collidingKeys = ModelIdParser.collidingDisplayKeys(in: managed.map(\.id))

    // Size the menu to the installed titles before any views are built (every
    // row captures Layout.menuWidth at init). Catalog models fit the base width;
    // org-prefixed ids from power users widen the menu, up to a cap.
    Layout.fitMenuWidth(
      toTitles: managed.map { model in
        Format.modelName(
          id: model.id,
          color: Theme.Colors.textPrimary,
          hasVision: model.hasVisionSupport,
          hasAudio: model.hasAudioInput,
          // The effective head, not the detected one: a manual draft changes
          // (or removes) the chip, and the measured width has to match what
          // the row renders.
          draftHead: model.effectiveDraftHead,
          kind: model.kind,
          showTags: collidingKeys.contains(ModelIdParser.displayKey(model.id))
        )
      })

    // The server-status header is list chrome, not page chrome: a model page has
    // its own identity header, so skip the global one there.
    if pageModel == nil {
      let view = HeaderView(server: server)
      menu.addItem(NSMenuItem.viewItem(with: view))
      menu.addItem(NSMenuItem.viewItem(with: SeparatorView()))
    }

    // Surface the app-owned CLI install (setting up… / failed + retry) above
    // everything else; without the engine, nothing below it can run.
    let installState = LlamaInstallManager.shared.state
    if installState != .idle {
      menu.addItem(NSMenuItem.viewItem(with: CLISetupView(state: installState)))
      menu.addItem(NSMenuItem.viewItem(with: SeparatorView()))
    }

    // Overrides stay ignored until the file is fixed, so this needs a standing
    // surface -- the hint posted when it happened is long gone, and nothing
    // else would tell the user their config isn't in effect.
    if let option = UserModelOverrides.suspendedOption {
      addOverridesIgnoredWarning(to: menu, option: option)
    }

    // Show warning if custom cache directory is unavailable (e.g., external drive unplugged)
    if UserSettings.hasCustomHFCacheDirectory
      && !FileManager.default.fileExists(atPath: UserSettings.hfCacheDirectory.path)
    {
      addFolderWarning(to: menu)
    }

    // A selected model replaces the whole list (header included) with its page,
    // like navigating to a page inside the menu. Resolved above, so a selection
    // whose model has since disappeared already fell back to the list.
    if let pageModel {
      if let pickerTarget, pickerTarget.modelId == pageModel.id {
        addDraftLoraPickerPage(
          to: menu, model: pageModel, kind: pickerTarget.kind, candidates: pickerTarget.candidates)
      } else {
        addModelPage(to: menu, model: pageModel, collidingKeys: collidingKeys)
      }
      addFooter(to: menu, separatorHeight: SeparatorView.pageHeight)
      renderedManagedIds = Set(managed.map(\.id))
      return
    }

    let suggestions = visibleDiscoverSuggestions(managed: managed)

    // Always render the Installed section — with rows, or the empty placeholder
    // slot when nothing's installed — so it anchors the menu instead of vanishing
    // and leaving Recommended as a floating first section.
    addInstalledSection(to: menu, models: managed, collidingKeys: collidingKeys)
    addDiscoverSection(to: menu, suggestions: suggestions)

    // The Browse models row lives outside the Recommended section: it's the permanent
    // escape hatch to the full web catalog, so it stays in the same spot whether
    // the picks above are present, exhausted (all installed), or unavailable
    // (offline / still loading).
    menu.addItem(NSMenuItem.viewItem(with: SeparatorView()))
    menu.addItem(NSMenuItem.viewItem(with: BrowseModelsRow(url: Self.browseCatalogUrl)))

    addFooter(to: menu)

    // Snapshot the membership this build reflects, so the downloads observer can
    // tell a membership change from a progress tick.
    renderedManagedIds = Set(managed.map(\.id))
  }

  // MARK: - Live updates without closing submenus

  private func rebuildMenuIfPossible() {
    if let menu = statusItem.menu {
      rebuildMenu(menu)
    }
  }

  /// Registers a main-queue notification observer whose token is cleaned up in deinit.
  private func observe(_ name: Notification.Name, handler: @escaping () -> Void) {
    let observer = NotificationCenter.default.addObserver(
      forName: name, object: nil, queue: .main
    ) { _ in
      MainActor.assumeIsolated {
        handler()
      }
    }
    observers.append(observer)
  }

  /// Common case: rebuild the menu (which refreshes every new row on init) and
  /// update the status icon, or just refresh existing rows in place.
  private func observe(_ name: Notification.Name, rebuildMenu: Bool = false) {
    observe(name) { [weak self] in
      guard let self else { return }
      if rebuildMenu {
        self.rebuildMenuIfPossible()
        self.updateStatusIcon()
      } else {
        self.refresh()
      }
    }
  }

  // Observe server and download changes while the menu is open.
  private func setupObservers() {
    // Server state or loaded model statuses changed - update icon and views.
    // While a model page is open, rebuild instead: its Load/Unload row follows
    // that model's state, and a plain refresh can't swap rows.
    observe(.LBServerStateDidChange) { [weak self] in
      guard let self else { return }
      if self.selectedModelId != nil {
        self.rebuildMenuIfPossible()
        self.updateStatusIcon()
      } else {
        self.refresh()
      }
    }

    // CLI install state changed (setting up… / failed) - rebuild to show/hide
    // the setup banner.
    observe(.LBCLIInstallStateDidChange, rebuildMenu: true)

    // Download state changed. A plain progress tick only refreshes existing
    // rows; a membership change (download started/stopped — e.g. from Discover)
    // rebuilds so the row appears or disappears without reopening the menu.
    observe(.LBModelDownloadsDidChange) { [weak self] in
      guard let self else { return }
      let currentIds = Set(self.modelManager.managedModels.map(\.id))
      if currentIds != self.renderedManagedIds {
        self.rebuildMenuIfPossible()
        self.updateStatusIcon()
      } else {
        self.refresh()
      }
    }

    // Model downloaded or deleted - rebuild the installed-models section
    observe(.LBModelDownloadedListDidChange, rebuildMenu: true)

    // User settings changed - rebuild menu
    observe(.LBUserSettingsDidChange, rebuildMenu: true)

    // Download finished - flag it with a checkmark badge (unless the user is
    // already watching the open menu, in which case they've seen it live).
    observe(.LBModelDownloadDidComplete) { [weak self] in
      guard let self, !self.isMenuOpen else { return }
      self.hasUnseenCompletion = true
      self.updateStatusIcon()
    }

    refresh()
  }

  deinit {
    // Remove all notification observers to prevent dangling references
    for observer in observers {
      NotificationCenter.default.removeObserver(observer)
    }
  }

  private func refresh() {
    updateStatusIcon()

    guard let menu = statusItem.menu else { return }
    for item in menu.items {
      (item.view as? ItemView)?.refresh()
    }
  }

  private func addFooter(to menu: NSMenu, separatorHeight: CGFloat = 12) {
    menu.addItem(NSMenuItem.viewItem(with: SeparatorView(height: separatorHeight)))

    let footerView = FooterView(
      llamaVersion: LlamaInstallManager.shared.currentVersion?.tag,
      llamaOrigin: LlamaInstallManager.shared.currentOrigin,
      onCheckForUpdates: checkForUpdates,
      onOpenSettings: { [weak self] in self?.openSettings() },
      onQuit: { [weak self] in self?.quitApp() }
    )

    menu.addItem(NSMenuItem.viewItem(with: footerView))
  }

  private func quitApp() {
    // Close the menu first, then quit once its tracking loop has ended. Quit is
    // a button in a custom view, so it fires while the menu is still tracking;
    // terminating right there exits with the menu still open as far as the
    // system is concerned, and an auto-hidden Dock then won't show until
    // something else in the menu bar is clicked (#153). A `.default`-mode
    // perform runs only after tracking (which runs in `.eventTracking`) is over.
    statusItem.menu?.cancelTrackingWithoutAnimation()
    RunLoop.main.perform(inModes: [.default]) {
      NSApplication.shared.terminate(nil)
    }
  }

  // MARK: - Installed Section

  private func addInstalledSection(
    to menu: NSMenu, models: [Model], collidingKeys: Set<String>
  ) {
    // Empty: render the header (no /models link — the server isn't running and
    // there's nothing to list) plus a terse placeholder, so the section still
    // anchors the menu. The decision to render at all lives in rebuildMenu.
    guard !models.isEmpty else {
      menu.addItem(NSMenuItem.viewItem(with: SectionHeaderView(title: "Installed")))
      menu.addItem(NSMenuItem.viewItem(with: EmptyInstalledRow()))
      return
    }

    // "Installed" header with a link to the running server's /models endpoint
    let host = LlamaServer.resolvedHost
    let modelsUrl = URL(string: "http://\(host):\(LlamaServer.port)/models")
    let header = SectionHeaderView(title: "Installed", linkText: "models", linkUrl: modelsUrl)

    // Pinned models go first in the list, so the models someone reaches for
    // most are always at the top, with a dashed line between them and the rest.
    // Within Installed rather than in a section of their own: they are
    // installed models too, and a separate section made Installed look
    // incomplete. The line marks the split -- without it the order looks like
    // a sorting bug -- and is dashed and inset (see `SeparatorView`) so it
    // doesn't read as another section. Only the menu moves them up: other
    // surfaces (the capture selector, `models.ini`) keep their own ordering.
    let pinnedIds = UserSettings.pinnedModelIds
    let pinned = models.filter { pinnedIds.contains($0.id) }
    let models = models.filter { !pinnedIds.contains($0.id) }
    menu.addItem(NSMenuItem.viewItem(with: header))
    buildInstalledRows(pinned, collidingKeys: collidingKeys).forEach { menu.addItem($0) }
    if !pinned.isEmpty && !models.isEmpty {
      menu.addItem(NSMenuItem.viewItem(with: SeparatorView(dashed: true)))
    }

    // Progressive disclosure: a long list pushes the footer (Settings/Quit) past
    // the bottom of the screen, so when collapsed we show only the first
    // `installedCollapsedCount` rows and tuck the rest behind a "Show N more" row.
    // Only worth collapsing when it hides more than a row or two, hence the `+ 2`
    // slack -- otherwise the toggle costs a row without buying any space.
    let isCollapsible = models.count > Self.installedCollapsedCount + 2
    let collapsed = isCollapsible && !isInstalledListExpanded

    var visibleModels = models
    if collapsed {
      // Always keep "live" rows on screen even past the fold -- a running model
      // or an in-flight download below row N would otherwise vanish when
      // collapsed, hiding exactly the rows the user most wants to watch. Only
      // idle models get hidden. (Pinned models are never collapsed -- they're
      // added above, outside this count.)
      visibleModels = Array(models.prefix(Self.installedCollapsedCount))
      visibleModels += models.dropFirst(Self.installedCollapsedCount).filter(isLiveRow)
    }

    buildInstalledRows(visibleModels, collidingKeys: collidingKeys)
      .forEach { menu.addItem($0) }

    let hiddenCount = models.count - visibleModels.count
    if collapsed && hiddenCount > 0 {
      addDisclosureRow(to: menu, title: "Show \(hiddenCount) more", expanded: false)
    } else if isCollapsible && isInstalledListExpanded {
      addDisclosureRow(to: menu, title: "Show less", expanded: true)
    }
  }

  /// How many installed rows show before the list collapses behind "Show N more".
  private static let installedCollapsedCount = 8

  /// Adds the collapse/expand toggle and wires it to flip `isInstalledListExpanded`
  /// and rebuild the menu in place (no reopen needed).
  private func addDisclosureRow(to menu: NSMenu, title: String, expanded: Bool) {
    let row = DisclosureRow(title: title, expanded: expanded) { [weak self] in
      guard let self else { return }
      self.isInstalledListExpanded.toggle()
      self.rebuildMenuIfPossible()
    }
    menu.addItem(NSMenuItem.viewItem(with: row))
  }

  /// Whether a row is "live" -- running, loading, or mid-download/paused -- and
  /// so should stay visible even when the list is collapsed.
  private func isLiveRow(_ model: Model) -> Bool {
    if server.isActive(model: model) || server.isLoading(model: model) { return true }
    switch modelManager.status(for: model) {
    case .downloading, .paused: return true
    case .available, .installed: return false
    }
  }

  private func buildInstalledRows(
    _ models: [Model], collidingKeys: Set<String>
  ) -> [NSMenuItem] {
    var items = [NSMenuItem]()

    for model in models {
      let view = ModelItemView(
        model: model,
        server: server,
        modelManager: modelManager,
        actionHandler: actionHandler,
        onOpen: { [weak self] in
          self?.openModelPage(model.id)
        },
        showTags: collidingKeys.contains(ModelIdParser.displayKey(model.id))
      )
      items.append(NSMenuItem.viewItem(with: view))
    }
    return items
  }

  /// Where a non-chat model's page sends people to learn its API; nil for
  /// chat models, whose page leads with Chat instead.
  private static func howToUseUrl(for kind: ModelKind) -> URL? {
    switch kind {
    case .chat: nil
    case .decision: URL(string: "https://huggingface.co/blog/ggml-org/decision-models-in-llamacpp")
    case .embedding:
      URL(
        string:
          "https://github.com/ggml-org/llama.cpp/blob/master/tools/server/README.md#post-v1embeddings-openai-compatible-embeddings-api"
      )
    }
  }

  /// Replaces the list body with one model's page. A static header establishes
  /// identity and exposes page-level actions; settings below use the full width.
  private func addModelPage(to menu: NSMenu, model: Model, collidingKeys: Set<String>) {
    let back = TextItemView(text: "Models", style: .back) { [weak self] in
      self?.selectedModelId = nil
      self?.rebuildMenuIfPossible()
    }
    // No separator below the back link: it and the identity header are both
    // page chrome, and a divider would cut navigation apart from the page it
    // belongs to. Whitespace does the grouping.
    menu.addItem(NSMenuItem.viewItem(with: back, minHeight: 28))

    let showTags = collidingKeys.contains(ModelIdParser.displayKey(model.id))
    let header = ModelPageHeaderView(
      model: model,
      server: server,
      showTags: showTags
    )
    menu.addItem(NSMenuItem.viewItem(with: header))
    // Right under the title, so it's the first thing seen after a Load that
    // went nowhere. The page rebuilds on status changes, so it appears as soon
    // as the server reports the failure and goes away on the next attempt.
    if server.didFailToLoad(model: model) {
      menu.addItem(NSMenuItem.viewItem(with: LoadFailureView()))
    }
    menu.addItem(NSMenuItem.viewItem(with: ExpandedModelDetailsView(model: model)))
    // Draft & LoRA sit with the details: both are per-model generation
    // settings, so chat models only -- the page already drops the chat
    // actions for the other kinds, and a draft row on an embedding model
    // would configure something that never generates. Generation also skips
    // a model whose section it can't produce (no context tier fits this
    // device), so the rows wait for a model they can actually serve --
    // a pick attached to an unservable one would be confirmed by the row
    // yet never reach `models.ini`. One menu item per row, so the two
    // highlight and click independently.
    if model.kind == .chat, model.effectiveCtxTier != nil {
      menu.addItem(NSMenuItem.viewItem(with: DraftLoraRowView(kind: .draft, model: model)))
      menu.addItem(NSMenuItem.viewItem(with: DraftLoraRowView(kind: .lora, model: model)))
    }

    // Page actions as labeled menu rows -- bezel buttons read as dialog chrome
    // inside a menu and gray out whenever the app isn't frontmost. Chat leads
    // (the primary action on a model); Load/Unload follows the model's state
    // (status-change rebuilds keep it current); Delete closes the set.
    menu.addItem(NSMenuItem.viewItem(with: SeparatorView(height: SeparatorView.pageHeight)))
    // Ahead of Chat when there's one: the row's "Update available" is what
    // sent the user here. The only tinted glyph on the page -- an accent
    // circle among the plain outline icons -- so it reads as news rather than
    // one more standing action, while keeping the page's one action-row
    // grammar. Outline, not filled: it matches the "Pause update" circle it
    // turns into, and a filled one was the heaviest mark on the page.
    // Detail is what it downloads -- only the changed files. Clicking starts it
    // and keeps the page open, where this row turns into the update's progress
    // (pause/resume); the model keeps working, and the rest of the page with
    // it, meanwhile.
    if modelManager.isUpdating(model) {
      menu.addItem(NSMenuItem.viewItem(with: UpdateProgressItemView(
        model: model, modelManager: modelManager, actionHandler: actionHandler)))
      // Every control for the update lives here, beside Pause: the updating
      // row in the list is plain navigation, like any installed row. No
      // confirm click -- it discards only the partial download; the model
      // stays installed, and "Update available" comes back.
      menu.addItem(NSMenuItem.viewItem(with: ActionItemView(
        title: "Cancel update", symbol: "xmark"
      ) { [weak self] in
        self?.actionHandler.cancelDownload(for: model)
        // Rebuild by hand, like starting one: the list's membership doesn't
        // change, so the downloads observer only refreshes.
        self?.rebuildMenuIfPossible()
      }))
    } else if let update = modelManager.updates[model.id] {
      menu.addItem(NSMenuItem.viewItem(with: ActionItemView(
        title: "Update available", symbol: "arrow.down.circle",
        iconColor: .controlAccentColor, iconSize: 14,
        detail: Format.bytesAdaptive(update.downloadBytes)
      ) { [weak self] in
        self?.actionHandler.update(model: model)
        // Rebuild by hand: starting an update doesn't change which models the
        // list holds, so the downloads observer only refreshes, and this row
        // has to be swapped for the progress one.
        self?.rebuildMenuIfPossible()
      }))
    }
    // Decision and embedding models can't chat and the request builder only
    // writes chat requests, so both rows are left off their pages -- a Chat
    // row that opens a WebUI erroring on every message is worse than no row.
    // In Chat's place, the primary action is learning how to call one: the API
    // is the only way to use these, so the row links its docs -- the llama.cpp
    // blog post walks through a `/v1/systemone` request and response, and the
    // server README documents `/v1/embeddings`.
    if let howToUrl = Self.howToUseUrl(for: model.kind) {
      menu.addItem(NSMenuItem.viewItem(with: ActionItemView(
        title: "How to use", symbol: "book"
      ) { row in
        row.openInBrowser(howToUrl)
      }))
    } else {
      menu.addItem(NSMenuItem.viewItem(with: ActionItemView(
        title: "Chat with model", symbol: "bubble.left"
      ) { row in
        // Opened through the row so the menu dismisses with the navigation.
        guard let url = LlamaServer.webuiUrl(modelId: model.id) else { return }
        row.openChat(url)
      }))
    }
    menu.addItem(NSMenuItem.viewItem(with: ActionItemView(
      title: "Copy model ID", symbol: "doc.on.doc"
    ) { row in
      Clipboard.copy(model.id)
      row.flashConfirmation()
    }))
    // Braces rather than sliders: sliders read as "adjust settings", and with
    // a context-length picker right above, that invites reading this row as
    // model settings. Braces say code, and say it at the same visual weight
    // as the outline glyphs either side -- </> was tried and is three strokes
    // and much wider, so it pulls the eye to the middle of the menu. They are
    // also honest about what the page builds: a JSON body.
    // "API" earns its place: it's the word people scan for when they want to
    // use a model from their own code, and it was previously carried by the
    // word "curl" in the row this replaced. Without it the model page says
    // nothing about the API at all.
    // The API entry point for this model. It replaced a Copy curl command row
    // that sat here: the builder produces that same curl, and having both
    // implied they were for different things -- which taught exactly the wrong
    // lesson, since the builder exists to answer the questions the bare curl
    // left you with (how do I turn thinking off, add a schema, send an image).
    if model.kind == .chat {
      menu.addItem(NSMenuItem.viewItem(with: ActionItemView(
        title: "Build an API request", symbol: "curlybraces"
      ) { row in
        // Opened through the row so the menu dismisses with the navigation --
        // same as Chat with model above.
        guard let url = RequestBuilder.stagePage(modelId: model.id) else { return }
        row.openInBrowser(url)
      }))
    }
    // The names this model answers to over the API, next to the row about
    // using it from code. Only when it has any: a row on every page inviting
    // you to add one would be clutter for everyone who never will. Clicking
    // opens the tab where they're edited. Shows what's in effect, so a
    // models.user.ini `alias` key wins here as it does in the server.
    let aliases = ModelAliases.overridden(for: model.id)
      ?? ModelAliases.names(for: model.id).joined(separator: ", ")
    if !aliases.isEmpty {
      menu.addItem(NSMenuItem.viewItem(with: ActionItemView(
        title: "Aliases", symbol: "tag", detail: aliases
      ) { [weak self] in
        self?.openSettings(tab: .aliases)
      }))
    }
    // The HF model card is where the id pays off -- license, description, the
    // org's other quants. Every managed model is HF-backed, so the id maps
    // straight to a repo URL.
    menu.addItem(NSMenuItem.viewItem(with: ActionItemView(
      title: "View on Hugging Face", symbol: "arrow.up.right"
    ) { row in
      guard let url = URL(string: "https://huggingface.co/\(model.idBase)") else { return }
      row.openInBrowser(url)
    }))
    // Pin keeps a model at the top of the installed list. Like
    // Load/Unload, one row whose title says what clicking it will do. The page
    // rebuilds in place, so the row flips right away and the menu stays open.
    let isPinned = UserSettings.isPinned(model.id)
    menu.addItem(NSMenuItem.viewItem(with: ActionItemView(
      title: isPinned ? "Unpin" : "Pin",
      symbol: isPinned ? "pin.slash" : "pin"
    ) { [weak self] in
      UserSettings.setPinned(model.id, !isPinned)
      self?.rebuildMenuIfPossible()
    }))
    // Load and Unload share one slot, so the row always says what clicking it
    // will do. Requests already load a model on demand, so Load isn't needed
    // for anything to work -- it's there because "load the model" is what
    // people reach for on a model page, and to warm a big model up before
    // the first request rather than making that request wait on it.
    // A model counts as active while it's still loading (`activeModelIds`), so
    // Unload shows then too -- the slot is never empty mid-load, and unloading
    // a loading model cancels the load (the server kills the instance).
    // Sleeping counts as not active: its memory is already freed, so Load.
    if server.activeModelIds.contains(model.id) {
      menu.addItem(NSMenuItem.viewItem(with: ActionItemView(
        title: "Unload", symbol: "eject"
      ) { [weak self] in
        // Keep this action one-way, even if the model unloads before the click.
        self?.server.unloadModel(model)
      }))
    } else {
      menu.addItem(NSMenuItem.viewItem(with: ActionItemView(
        title: "Load", symbol: "play"
      ) { [weak self] in
        // One-way like Unload: a click that lands after the model started
        // loading by other means just re-requests the same load.
        self?.server.loadModel(model)
      }))
    }
    // Disk footprint rides the Delete row -- it's the one place the number
    // informs a decision (how much space deleting reclaims).
    menu.addItem(NSMenuItem.viewItem(with: ActionItemView(
      title: "Delete", symbol: "trash",
      detail: model.totalSize, confirmTitle: "Click again to confirm"
    ) { [weak self] in
      self?.actionHandler.delete(model: model)
    }))
  }

  // MARK: - Discover Section

  /// Featured suggestions minus anything already installed, downloading, or
  /// paused — matched quant-agnostically against each managed model's `idBase`
  /// (`org/repo`). Also drops suggestions that need a newer engine than the
  /// one in use (`minEngine`); the menu rebuilds on every open, so they appear
  /// the next time it's opened after the engine updates.
  ///
  /// Capped at `maxDiscoverRows`, applied after the filtering so installing a
  /// pick lets the next one in. The cap keeps the list to a handful of choices
  /// on Macs where most featured families fit; which ones make it is the
  /// catalog's order (after the good first model, which leads).
  private func visibleDiscoverSuggestions(managed: [Model]) -> [Catalog.Suggestion] {
    let managedIdBases = Set(managed.map(\.idBase))
    let engine = LlamaInstallManager.shared.currentVersion
    let visible = discoverSuggestions.filter {
      !managedIdBases.contains($0.repo) && $0.runs(on: engine)
    }
    return Array(visible.prefix(Self.maxDiscoverRows))
  }

  /// Most rows the recommended section shows.
  private static let maxDiscoverRows = 5

  /// Adds the "Discover" section: a short list of featured models — one
  /// device-appropriate pick per family, at most `maxDiscoverRows` — that
  /// install with a single click.
  /// The whole section (divider + header + rows) is omitted when there's nothing
  /// to suggest; the standalone Browse models row below it covers that state.
  private func addDiscoverSection(to menu: NSMenu, suggestions: [Catalog.Suggestion]) {
    guard !suggestions.isEmpty else { return }

    menu.addItem(NSMenuItem.viewItem(with: SeparatorView()))

    // Self-describing header: a curated subset recommended for this Mac
    // ("recommended" signals it's not the full compatible set, and the per-Mac
    // framing explains why a family's size differs from Mac to Mac).
    let header = SectionHeaderView(title: "Recommended for your Mac")
    menu.addItem(NSMenuItem.viewItem(with: header))

    for suggestion in suggestions {
      let view = CatalogItemView(suggestion: suggestion) { [weak self] suggestion in
        self?.installSuggestion(suggestion)
      }
      menu.addItem(NSMenuItem.viewItem(with: view))
    }
  }

  /// Starts a download for a catalog suggestion via the shared deeplink installer.
  /// The resolve is async (a network round-trip), so we deliberately don't rebuild
  /// here — doing so would flash the empty state while `managedModels` is still
  /// empty. Once the download actually starts, the downloads observer sees the
  /// membership change and rebuilds: the new row appears under Installed and the
  /// suggestion drops out of Discover automatically (its repo is now managed).
  private func installSuggestion(_ suggestion: Catalog.Suggestion) {
    DeeplinkHandler.shared.install(repo: suggestion.repo, quant: suggestion.quant, announce: false)
  }

  private func openModelPage(_ modelId: String) {
    selectedModelId = modelId
    rebuildMenuIfPossible()
  }

  /// Reopens the menu on a model's page after an action had to close the menu
  /// to run app-modal UI over it -- a file panel, whose window the menu
  /// draws above (menu-bar levels), so the two can't share the screen. Used
  /// when the panel's pick landed: the model page shows the new value. A
  /// cancelled panel reopens the picker instead (`reopenPickerPage`), so
  /// neither path drops the user at the list.
  func reopenModelPage(_ modelId: String) {
    // Deferred past the caller's stack: the caller fires from inside the
    // menu's tracking dispatch (or a panel it ran there), and rebuilding or
    // reopening while that frame is still unwinding races the loop. A
    // `.default`-mode perform runs once tracking is over -- the pattern
    // `quitApp` uses for the same reason.
    RunLoop.main.perform(inModes: [.default]) { [weak self] in
      guard let self else { return }
      self.pickerTarget = nil
      self.openModelPage(modelId)
      self.openMenu()
    }
  }

  // MARK: - Draft & LoRA Picker

  /// Opens the Draft/LoRA picker for a model's setting: the cache-detected
  /// candidates first, "Choose file…" beneath for anything the cache doesn't
  /// hold. Navigation like the model page itself -- the menu stays up.
  ///
  /// The scan happens here, once per visit: the page can be rebuilt while
  /// it's up (server state, settings, download progress), and re-walking
  /// the cache's headers on every rebuild would freeze the menu
  /// mid-tracking. Reopening the picker scans again.
  func openDraftLoraPicker(modelId: String, kind: DraftLoraRowView.Kind) {
    let candidates = kind == .draft
      ? DraftLoraScanner.draftHeads() : DraftLoraScanner.loraAdapters()
    pickerTarget = (modelId, kind, candidates)
    rebuildMenuIfPossible()
  }

  /// The picker page: a back row, the detected candidates (or a note when
  /// the cache holds none), and the "Choose file…" escape hatch.
  private func addDraftLoraPickerPage(
    to menu: NSMenu, model: Model, kind: DraftLoraRowView.Kind, candidates: [CacheCandidate]
  ) {
    let back = TextItemView(text: kind == .draft ? "Draft" : "LoRA", style: .back) {
      [weak self] in
      self?.pickerTarget = nil
      self?.rebuildMenuIfPossible()
    }
    menu.addItem(NSMenuItem.viewItem(with: back, minHeight: 28))

    let symbol = kind == .draft ? "bolt" : "puzzlepiece"

    if candidates.isEmpty {
      menu.addItem(NSMenuItem.viewItem(with: TextItemView(
        text: kind == .draft
          ? "No draft heads found in your Hugging Face cache. Install one -- a repo shipping dflash-/mtp- sidecars -- or choose a file below."
          : "No LoRA adapters found in your Hugging Face cache. Install one, or choose a file below.",
        style: .description)))
    } else {
      menu.addItem(NSMenuItem.viewItem(with: TextItemView(
        text: "Found in your Hugging Face cache:", style: .description)))
      for candidate in candidates {
        menu.addItem(NSMenuItem.viewItem(with: ActionItemView(
          title: (candidate.path as NSString).lastPathComponent,
          symbol: symbol,
          detail: "\(candidate.repo) · \(Format.bytesAdaptive(candidate.sizeBytes))",
          onAction: { [weak self] in
            self?.applyPickerSelection(candidate.path, for: model.id, kind: kind)
          })))
      }
    }

    menu.addItem(NSMenuItem.viewItem(with: SeparatorView(height: SeparatorView.pageHeight)))
    menu.addItem(NSMenuItem.viewItem(with: ActionItemView(
      title: "Choose file…", symbol: "folder",
      onAction: { [weak self] in self?.presentPickerPanel(for: model, kind: kind) })))
  }

  /// Applies a picked candidate and lands back on the model page: saving
  /// posts the settings-change notification (regenerating `models.ini` and
  /// reloading the server), and the rebuild here shows the row with the new
  /// value -- no menu close, no lost place.
  private func applyPickerSelection(
    _ path: String, for modelId: String, kind: DraftLoraRowView.Kind
  ) {
    switch kind {
    case .draft: UserSettings.setManualDraftPath(path, for: modelId)
    case .lora: UserSettings.setLoraPath(path, for: modelId)
    }
    pickerTarget = nil
    rebuildMenuIfPossible()
  }

  /// The picker's "Choose file…" -- for a draft or adapter that lives
  /// outside the cache. The menu closes for the panel (the menu window draws
  /// above any panel). A landed pick saves and reopens on the model page;
  /// a cancel reopens the picker itself, so the user's level survives
  /// either way.
  private func presentPickerPanel(for model: Model, kind: DraftLoraRowView.Kind) {
    statusItem.menu?.cancelTrackingWithoutAnimation()
    // An accessory app can't bring a panel forward on its own: without
    // activation it can open behind whatever was frontmost, or fail to take
    // key focus -- the reason `ModalPresentation.showAlert` carries an
    // `activate:` for exactly this flow.
    NSApp.activate(ignoringOtherApps: true)
    let url = ModalPresentation.run {
      let panel = NSOpenPanel()
      panel.canChooseFiles = true
      panel.canChooseDirectories = false
      panel.allowsMultipleSelection = false
      if let gguf = UTType(filenameExtension: "gguf") {
        panel.allowedContentTypes = [gguf]
      }
      panel.message = kind == .draft
        ? "Choose a draft GGUF — a dflash-/mtp-/dspark-/eagle3- head, or any model to draft with"
        : "Choose a LoRA adapter GGUF"
      panel.prompt = "Choose"
      return panel.runModal() == .OK ? panel.url : nil
    }
    if let url {
      switch kind {
      case .draft: UserSettings.setManualDraftPath(url.path, for: model.id)
      case .lora: UserSettings.setLoraPath(url.path, for: model.id)
      }
      reopenModelPage(model.id)
    } else {
      reopenPickerPage(model.id, kind: kind)
    }
  }

  /// Reopens the menu on a picker page after a cancelled panel -- the level
  /// the user was working at, not one up from it.
  private func reopenPickerPage(_ modelId: String, kind: DraftLoraRowView.Kind) {
    // Deferred like `reopenModelPage`: the caller fires from inside the
    // menu's tracking dispatch, and reopening while that frame unwinds
    // races the loop.
    RunLoop.main.perform(inModes: [.default]) { [weak self] in
      guard let self else { return }
      self.selectedModelId = modelId
      let candidates = kind == .draft
        ? DraftLoraScanner.draftHeads() : DraftLoraScanner.loraAdapters()
      self.pickerTarget = (modelId, kind, candidates)
      self.rebuildMenuIfPossible()
      self.openMenu()
    }
  }

  // MARK: - Settings Section

  private func openSettings(tab: SettingsTab? = nil) {
    // Close the menu first, then open the settings window. Without animation:
    // the app can't activate until the menu is gone, so with `cancelTracking()`
    // the window would sit through the menu's fade-out drawn inactive -- grey
    // sidebar selection, grey traffic lights -- for a visible ~250ms before
    // flipping to active. Cmd-, from the open menu never showed the flash --
    // the menu seems to dismiss itself without animation for key equivalents.
    statusItem.menu?.cancelTrackingWithoutAnimation()
    SettingsWindowController.shared.showSettings(tab: tab)
  }

  // MARK: - Folder Warning

  /// Adds a warning when the custom models folder is unavailable (e.g., external drive unplugged)
  /// Standing notice that `models.user.ini` is being ignored, naming the option
  /// to fix. Clicking reveals the file, since fixing it means editing it.
  private func addOverridesIgnoredWarning(to menu: NSMenu, option: String) {
    let warningView = TextItemView(
      text: "Unknown option ‘\(option)’. Ignoring \(UserModelOverrides.filename).",
      style: .description,
      onAction: {
        NSWorkspace.shared.activateFileViewerSelecting([UserModelOverrides.fileURL])
      }
    )
    menu.addItem(NSMenuItem.viewItem(with: warningView))
    menu.addItem(NSMenuItem.viewItem(with: SeparatorView()))
  }

  private func addFolderWarning(to menu: NSMenu) {
    let warningView = TextItemView(
      text: "Model directory not available. Check Settings.",
      style: .description,
      // Straight to the tab with the setting -- Advanced isn't where someone
      // would look for it first.
      onAction: { [weak self] in
        self?.openSettings(tab: .advanced)
      }
    )
    menu.addItem(NSMenuItem.viewItem(with: warningView))
    menu.addItem(NSMenuItem.viewItem(with: SeparatorView()))
  }
}
