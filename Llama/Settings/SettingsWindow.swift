import SwiftUI

/// Settings window controller -- manages the settings window lifecycle.
/// Uses SwiftUI for the content but AppKit for window management to ensure
/// proper behavior as a menu bar app (no dock icon, proper activation).
@MainActor
final class SettingsWindowController: NSObject, NSWindowDelegate {
  static let shared = SettingsWindowController()

  private var window: NSWindow?

  /// The selected sidebar section. Held here (rather than as SwiftUI state)
  /// because the window title tracks it.
  private let tabSelection = SettingsTabSelection()

  /// Observable tick that triggers Settings views to re-read `UserSettings` /
  /// `LaunchAtLogin` / `HFAuth` when settings change in the background (e.g.
  /// `NetworkExposureGuard` or `HFAuth`) or when the window reopens / regains focus.
  private let settingsRefresh = SettingsRefresh()

  /// Retained so the toolbar delegate can hand out a tracking separator for
  /// this split view.
  private var splitVC: NSSplitViewController?

  /// - Parameter tab: the section to select, or nil to leave the selection
  ///   alone -- reopening the window shouldn't move someone off the pane they
  ///   were last on just because the caller didn't care which one it was.
  func showSettings(tab: SettingsTab? = nil) {
    if let tab { tabSelection.tab = tab }
    settingsRefresh.bump()

    // Build the window on first show; afterwards it's reused (and just
    // brought back to the front by the tail of this method).
    if window == nil {
      observeTabChanges()

      // Sidebar pane -- fixed width and non-collapsible: it's the window's
      // only navigation, so there's nothing to gain from hiding it.
      let sidebarHost = NSHostingController(rootView: SettingsSidebar(tabSelection: tabSelection))
      let sidebarItem = NSSplitViewItem(sidebarWithViewController: sidebarHost)
      sidebarItem.canCollapse = false
      sidebarItem.minimumThickness = 170
      sidebarItem.maximumThickness = 170
      sidebarItem.titlebarSeparatorStyle = .none

      let detailHost = NSHostingController(
        rootView: SettingsView(tabSelection: tabSelection, refresh: settingsRefresh))
      let detailItem = NSSplitViewItem(viewController: detailHost)
      detailItem.titlebarSeparatorStyle = .none

      // An AppKit NSSplitViewController (rather than SwiftUI's
      // NavigationSplitView) is what gives a real full-height sidebar -- one
      // that runs up under the titlebar with the traffic lights sitting on
      // it, as in System Settings.
      let svc = NSSplitViewController()
      svc.addSplitViewItem(sidebarItem)
      svc.addSplitViewItem(detailItem)
      self.splitVC = svc

      let window = NSWindow(contentViewController: svc)
      window.setContentSize(NSSize(width: 700, height: 540))
      window.styleMask = [.titled, .closable, .fullSizeContentView]
      // The title names the selected section and renders in the detail pane's
      // titlebar area, courtesy of the unified toolbar style.
      window.title = tabSelection.tab.title
      window.titleVisibility = .visible
      window.titlebarSeparatorStyle = .none

      // The toolbar itself is empty, but its tracking separator is what tells
      // AppKit where the sidebar divider is -- without it the sidebar stops
      // below the titlebar instead of extending through it.
      let toolbar = NSToolbar(identifier: "SettingsToolbar")
      toolbar.delegate = self
      toolbar.displayMode = .iconOnly
      window.toolbar = toolbar
      window.toolbarStyle = .unified

      window.isReleasedWhenClosed = false
      window.center()
      window.delegate = self
      self.window = window
    }

    // Show window and activate app
    NSApp.setActivationPolicy(.regular)
    window?.makeKeyAndOrderFront(nil)
    NSApp.activate(ignoringOtherApps: true)
  }

  /// Keeps the window title in sync with the selected section. Observation
  /// tracking is one-shot, so the callback re-arms it.
  private func observeTabChanges() {
    withObservationTracking {
      _ = tabSelection.tab
    } onChange: { [weak self] in
      DispatchQueue.main.async {
        guard let self else { return }
        self.window?.title = self.tabSelection.tab.title
        self.observeTabChanges()
      }
    }
  }

  func windowDidBecomeKey(_ notification: Notification) {
    settingsRefresh.bump()
  }

  func windowWillClose(_ notification: Notification) {
    NSApp.setActivationPolicy(.accessory)
  }
}

// MARK: - Toolbar

extension SettingsWindowController: NSToolbarDelegate {
  func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
    [.sidebarTrackingSeparator]
  }

  func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
    [.sidebarTrackingSeparator]
  }

  func toolbar(
    _ toolbar: NSToolbar,
    itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
    willBeInsertedIntoToolbar flag: Bool
  ) -> NSToolbarItem? {
    guard itemIdentifier == .sidebarTrackingSeparator, let splitVC else { return nil }

    return NSTrackingSeparatorToolbarItem(
      identifier: itemIdentifier,
      splitView: splitVC.splitView,
      dividerIndex: 0
    )
  }
}

/// Single observed counter that triggers Settings views to re-read
/// `UserSettings` / `LaunchAtLogin` / `HFAuth` directly. Reading `tick` once at
/// the top of a view's `body` keeps every setting in sync (including background
/// changes like `NetworkExposureGuard` or `HFAuth` sign-out, and System
/// Settings changes when the window regains focus) without mirroring
/// `UserSettings` properties.
@MainActor
@Observable
final class SettingsRefresh {
  private(set) var tick = 0
  @ObservationIgnored private var observer: NSObjectProtocol?

  init() {
    observer = NotificationCenter.default.addObserver(
      forName: .LBUserSettingsDidChange, object: nil, queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated { self?.bump() }
    }
  }

  deinit {
    if let observer {
      NotificationCenter.default.removeObserver(observer)
    }
  }

  func bump() {
    tick += 1
  }

  /// A binding for a control over a setting the views read directly: setting
  /// it bumps `tick`, so the views re-read it.
  func binding<T>(_ get: @escaping () -> T, _ set: @escaping (T) -> Void) -> Binding<T> {
    Binding(get: { get() }, set: { set($0); self.bump() })
  }
}

/// The detail pane -- the selected section's form.
struct SettingsView: View {
  var tabSelection: SettingsTabSelection
  var refresh: SettingsRefresh

  // Here rather than in the Advanced tab, so a sign-in survives switching tabs
  // (see `AdvancedSettingsView`).
  @State private var isSigningInToHF = false
  @State private var hfSignInError: String?

  // Each tab reads `refresh.tick` in its own `body`, which is what keeps its
  // `UserSettings` / `LaunchAtLogin` reads current.
  @ViewBuilder private var form: some View {
    switch tabSelection.tab {
    case .general: GeneralSettingsView(refresh: refresh)
    case .network: NetworkSettingsView(refresh: refresh)
    case .chat: ChatSettingsView(refresh: refresh)
    case .aliases: AliasesSettingsView(refresh: refresh)
    case .advanced:
      AdvancedSettingsView(
        refresh: refresh, isSigningInToHF: $isSigningInToHF, hfSignInError: $hfSignInError)
    }
  }

  var body: some View {
    form
      // Nudge the grouped form up so its first card starts 64pt from the
      // window top, as in System Settings. The form's default inset alone
      // leaves too big a gap under the title; pulling up further (we used
      // -20) makes the card butt against the 52pt band that macOS 26+ draws
      // behind the titlebar on hover and when content scrolls under it.
      // (Hiding that band with a transparent titlebar isn't an option: the
      // toolbar row then swallows drags, so the window can't be moved by it.)
      .padding(.top, -8)
  }
}
