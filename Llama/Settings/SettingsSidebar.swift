import SwiftUI

/// The settings window's top-level sections, one per sidebar item.
enum SettingsTab: CaseIterable, Identifiable {
  case general
  case network
  case chat
  case aliases
  case advanced

  var id: Self { self }

  /// The sections the sidebar lists and scripting can open.
  ///
  /// Aliases is held back from release builds until it ships as a release's
  /// highlight -- it works, but each release leads with one feature. Hiding
  /// the tab is enough: without it no alias can be created, and with none set
  /// the rest of the alias code (the `alias` key in `models.ini`, the menu's
  /// Aliases row) does nothing.
  static var allCases: [SettingsTab] {
    #if DEBUG
      [.general, .network, .chat, .aliases, .advanced]
    #else
      [.general, .network, .chat, .advanced]
    #endif
  }

  /// Whether this section is listed only in DEBUG builds (see `allCases`).
  /// The sidebar tints it orange, like the debug-only options in
  /// `PillPicker`, so it doesn't pass for a shipped feature during testing.
  var isDebugOnly: Bool {
    #if DEBUG
      return self == .aliases
    #else
      return false
    #endif
  }

  var title: String {
    switch self {
    case .general: "General"
    case .network: "Network"
    case .chat: "Chat"
    case .aliases: "Aliases"
    case .advanced: "Advanced"
    }
  }

  var icon: String {
    switch self {
    case .general: "gearshape"
    case .network: "network"
    case .chat: "bubble"
    case .aliases: "tag"
    case .advanced: "slider.horizontal.3"
    }
  }

  /// Looks a section up by the name the sidebar shows for it.
  ///
  /// Derived from `title` rather than kept as a second list of strings: the
  /// scripting vocabulary is meant to be what's on screen, and a separate
  /// mapping is a thing to forget when a section is renamed. Case-insensitive
  /// because "network" is what someone types.
  init?(sidebarName name: String) {
    guard
      let match = SettingsTab.allCases.first(where: {
        $0.title.caseInsensitiveCompare(name) == .orderedSame
      })
    else { return nil }
    self = match
  }
}

/// The selected section, shared between the sidebar, the detail pane, and the
/// window controller (which mirrors it into the window title).
@Observable
final class SettingsTabSelection {
  var tab: SettingsTab = .general
}

/// The sidebar -- one row per section, with the open-source link pinned below.
struct SettingsSidebar: View {
  @Bindable var tabSelection: SettingsTabSelection

  /// Height of the link's one-row list: a 32pt row (measured off the live view
  /// hierarchy) plus the list's own vertical padding.
  private static let linkListHeight: CGFloat = 40

  /// The gap the list leaves between its last row and its bottom edge -- also
  /// measured, and 2pt shy of the side inset below.
  private static let linkListBottomPadding: CGFloat = 8

  /// How far the list insets a row's selection fill from the pane edge. The
  /// link row draws no fill of its own, but the sections above do -- matching
  /// it below the link keeps the column as far from the bottom edge as from
  /// the sides.
  private static let rowSideInset: CGFloat = 10

  var body: some View {
    VStack(spacing: 0) {
      List(SettingsTab.allCases, selection: $tabSelection.tab) { tab in
        Label(tab.title, systemImage: tab.icon)
          // Not while selected: orange on the blue selection is hard to read,
          // and the flag only needs to show when scanning the column.
          .foregroundStyle(
            tab.isDebugOnly && tabSelection.tab != tab ? Color.orange : Color.primary)
      }
      // Set explicitly: hosted in an NSSplitViewItem the list doesn't reliably
      // inherit the sidebar look, and without it renders as a plain table.
      .listStyle(.sidebar)
      // Lower the rows so the first one's selection fill lines up with the top
      // of the detail pane's first card.
      .safeAreaPadding(.top, 12)

      // The repository link. It lives in the sidebar rather than at the foot of
      // a tab because its job is to tell people who downloaded the app from the
      // website that it's open source -- that only works if it's on screen
      // whichever section they're looking at.
      //
      // It's a second one-row List rather than a button laid out by hand: the
      // row metrics (height, content inset, the icon-to-title gap) then come
      // from the same list machinery as the sections above, so the link lines up
      // with them by construction. Restating those numbers by hand does not --
      // they aren't API, and they drift with the OS.
      List {
        // Named for the destination, like the rows above -- "Open source" reads
        // as a statement (or worse, as a verb) where every other label in the
        // column is a noun. GitHub goes unsaid: the octocat names it, and the
        // full string wraps at this width.
        // A Button, not a tap gesture: it's what makes the row reachable by
        // keyboard and announced as a control by VoiceOver. `.plain` keeps the
        // label rendering exactly as the list drew it.
        Button {
          NSWorkspace.shared.open(URL(string: "https://github.com/ggml-org/Llama-macOS")!)
        } label: {
          Label {
            Text("Source code")
              .lineLimit(1)
          } icon: {
            Image(.gitHubMark)
              .resizable()
              .frame(width: 14, height: 14)
          }
          // The whole row is the target, not just the text and icon -- height
          // included, so the band above and below the label clicks too.
          .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
          // Trailing arrow: the row leaves the app, unlike every other row in
          // the column, which switches section. It carries that on its own --
          // the row draws no hover fill, so there's no highlight to say it.
          .overlay(alignment: .trailing) {
            Image(systemName: "arrow.up.forward")
              .imageScale(.small)
              // A sidebar list insets its leading edge more than its trailing
              // one (the leading inset is the icon column's allowance), so the
              // arrow would otherwise sit nearer the edge than the octocat
              // does. Measured off the live view, the two sides differ by
              // about this much.
              .padding(.trailing, 8)
          }
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
      }
      .listStyle(.sidebar)
      .scrollDisabled(true)
      // One row's worth of list, so it doesn't claim the empty column above it.
      .frame(height: Self.linkListHeight)
      // The list leaves its own gap under the row; this tops it up to the gap
      // the fill keeps at the sides, so the link isn't nearer the bottom edge
      // than the side edges.
      .padding(.bottom, Self.rowSideInset - Self.linkListBottomPadding)
    }
  }
}
