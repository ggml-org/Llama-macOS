import SwiftUI

// The pieces the settings tabs are built from.

/// A single settings row: a title and its description stacked in a left
/// column, with a trailing control (toggle, picker, button) in a right column.
/// The control is top-aligned with the text block in its own column, so the
/// gap between title and description stays uniform regardless of the
/// control's height -- unlike a layout where the title shares a row with the
/// control.
///
/// An optional `caution` stacks inside the same `VStack` so row and caution
/// share one Form row: as two children of a `Section`, the grouped style would
/// rule a separator between them, which the Network tab's inline cautions
/// don't get.
///
/// The control is built in `init` rather than kept as a closure to call in
/// `body`. SwiftUI skips a row whose stored values look unchanged, and a
/// closure that captures only the tab's `SettingsRefresh` looks the same every
/// time -- the row would go on showing the old setting after a change.
struct SettingRow<Control: View>: View {
  let title: String
  let description: String
  let caution: String?
  let control: Control

  init(
    title: String, description: String, caution: String? = nil,
    @ViewBuilder control: () -> Control
  ) {
    self.title = title
    self.description = description
    self.caution = caution
    self.control = control()
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack(alignment: .top) {
        VStack(alignment: .leading, spacing: 2) {
          Text(title)

          Text(description)
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
        }

        Spacer()

        control
      }

      if let caution {
        SettingCaution(text: caution)
      }
    }
  }
}

/// A one-line caution shown under a settings row when *another* setting makes
/// this one riskier than it reads on its own.
///
/// Its own element rather than a sentence appended to the description: a
/// description is a stable definition of the setting, so one that mutates
/// leaves the reader unsure whether they misremembered it. Something that
/// appears and disappears is self-evidently conditional.
///
/// Colored the way System Settings colors its own cautions: a yellow glyph
/// carries the alarm, the text stays secondary. All-orange text competes with
/// the setting label above it and reads as an error rather than a caveat.
///
/// The text always names the other setting first, which is what keeps the
/// cause attached to the effect -- a caution that opens with the consequence
/// reads as a fact about the app rather than about a switch you can flip.
struct SettingCaution: View {
  let text: String

  var body: some View {
    HStack(alignment: .firstTextBaseline, spacing: 4) {
      Image(systemName: "exclamationmark.triangle.fill")
        .font(.system(size: 9))
        .foregroundStyle(.yellow)

      Text(text)
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }
  }
}

/// A borderless circular-arrow button that resets a setting to its default.
/// Centralizes the reset affordance's glyph, styling, and tooltip so they
/// stay consistent across rows; call sites supply only the reset action and
/// decide when to show it (typically only when a custom value is set).
struct RestoreDefaultButton: View {
  let action: () -> Void

  var body: some View {
    Button(action: action) {
      Image(systemName: "arrow.counterclockwise")
        .foregroundStyle(.secondary)
    }
    .buttonStyle(PressableStyle())
    .help("Restore the default")
  }
}

/// Compact pill-style segmented picker -- the SwiftUI counterpart of the
/// menu's context tier picker (ExpandedModelDetailsView): a row of clickable
/// pills on a solid neutral background (no outline), echoing the native
/// switch and button styling in the settings window. The selected pill gets
/// a thumb-like solid fill and primary text; hairline dividers separate
/// unselected neighbors.
struct PillPicker<Option: Hashable>: View {
  let options: [(value: Option, label: String)]
  @Binding var selection: Option
  /// Marks options that only exist in DEBUG builds; they're tinted orange so
  /// they're recognizable at a glance without taking extra space
  var isDebugOnly: (Option) -> Bool = { _ in false }

  private var selectedIdx: Int {
    options.firstIndex { $0.value == selection } ?? 0
  }

  var body: some View {
    HStack(spacing: 1) {
      ForEach(Array(options.enumerated()), id: \.offset) { idx, option in
        if idx > 0 {
          divider(hidden: idx == selectedIdx || idx - 1 == selectedIdx)
        }

        let selected = idx == selectedIdx
        // A plain Button (not onTapGesture) -- gestures on Form rows are
        // unreliable on macOS, buttons always receive clicks
        Button {
          selection = option.value
        } label: {
          Text(option.label)
            // All segments use primary text -- dimming the unselected ones
            // reads as disabled; the thumb alone marks the selection (matches
            // native segmented controls)
            // (debug-only options are the exception -- orange flags them)
            .foregroundStyle(
              isDebugOnly(option.value)
                ? Color.orange : Color(nsColor: Theme.Colors.textPrimary))
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(
              // Thumb-like fill, lighter than the track in both appearances
              selected ? Color(nsColor: Theme.Colors.pillThumb) : .clear,
              in: RoundedRectangle(cornerRadius: 4)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(PressableStyle())
      }
    }
    // Equal breathing room between the pills and the row edge on all sides
    .padding(.horizontal, 3)
    .padding(.vertical, 3)
    .background(Color(nsColor: Theme.Colors.pillTrack), in: RoundedRectangle(cornerRadius: 6))
  }

  /// Hairline divider; hidden ones keep their layout slot (clear color) so
  /// pills don't shift as the selection moves. The dividers adjacent to the
  /// selected pill are hidden -- its background already delimits the gap.
  private func divider(hidden: Bool) -> some View {
    Rectangle()
      .fill(hidden ? Color.clear : Color(nsColor: Theme.Colors.separator))
      .frame(width: 1, height: 8)
  }
}

/// The folder picker behind settings that name a folder.
@MainActor
enum FolderPicker {
  /// Presents a directory-only `NSOpenPanel` inside `ModalPresentation.run`.
  static func choose(
    message: String, directoryURL: URL?, canCreateDirectories: Bool
  ) -> URL? {
    ModalPresentation.run {
      let panel = NSOpenPanel()
      panel.canChooseFiles = false
      panel.canChooseDirectories = true
      panel.canCreateDirectories = canCreateDirectories
      panel.allowsMultipleSelection = false
      panel.message = message
      panel.prompt = "Select"
      panel.directoryURL = directoryURL
      return panel.runModal() == .OK ? panel.url : nil
    }
  }
}

extension URL {
  /// The path, abbreviated for display: replaces the home directory with `~`,
  /// then middle-truncates to `maxLen` characters so a long path can't stretch
  /// the layout. Capping the string (rather than the view's width) lets the
  /// label hug short paths instead of always reserving the full cap width.
  func abbreviatedPath(maxLen: Int = 38) -> String {
    let abbreviated = (path as NSString).abbreviatingWithTildeInPath

    guard abbreviated.count > maxLen else { return abbreviated }
    // Keep the head and tail, eliding the middle -- the ends carry the most
    // meaning (the `~`/root and the leaf directory).
    let keep = maxLen - 1  // reserve one char for the ellipsis
    let head = abbreviated.prefix(keep - keep / 2)
    let tail = abbreviated.suffix(keep / 2)
    return "\(head)…\(tail)"
  }
}
