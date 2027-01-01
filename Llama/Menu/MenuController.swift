import AppKit
import Foundation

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

  /// Applies the current icon to the status button. The badge is part of the
  /// image (see `StatusIcon`), so the two dim together via `alphaValue`.
  private func updateStatusIcon() {
    guard let button = statusItem.button else { return }
    let symbol = statusBadgeSymbol
    let dim = statusIconDimAlpha
    guard appliedIcon == nil || appliedIcon! != (symbol, dim) else { return }
    appliedIcon = (symbol, dim)

    button.image = StatusIcon.image(badge: symbol)
    button.alphaValue = dim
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
          draftHead: model.draftHead,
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
      let page = ModelPage(
        model: pageModel,
        showTags: collidingKeys.contains(ModelIdParser.displayKey(pageModel.id)),
        server: server,
        modelManager: modelManager,
        actionHandler: actionHandler,
        onBack: { [weak self] in
          self?.selectedModelId = nil
          self?.rebuildMenuIfPossible()
        },
        rebuildMenu: { [weak self] in self?.rebuildMenuIfPossible() },
        openSettings: { [weak self] tab in self?.openSettings(tab: tab) }
      )
      page.add(to: menu)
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
    var modelsEndpoint = LlamaServer.webuiComponents()
    modelsEndpoint.path = "/models"
    let header = SectionHeaderView(
      title: "Installed", linkText: "models", linkUrl: modelsEndpoint.url)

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

  // MARK: - Warnings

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

  /// Adds a warning when the custom models folder is unavailable (e.g., external drive unplugged)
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
