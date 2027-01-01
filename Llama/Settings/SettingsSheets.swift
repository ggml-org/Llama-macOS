import SwiftUI

/// Shared chrome for settings modal sheets: headline + optional caption,
/// body content, and a bottom button/status bar with consistent padding.
struct SettingsSheet<Content: View, Footer: View>: View {
  let title: String
  var subtitle: String? = nil
  let width: CGFloat
  @ViewBuilder let content: () -> Content
  @ViewBuilder let footer: () -> Footer

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      VStack(alignment: .leading, spacing: 4) {
        Text(title)
          .font(.headline)

        if let subtitle {
          Text(subtitle)
            .font(.caption)
            .foregroundStyle(.secondary)
        }
      }

      content()

      HStack {
        footer()
      }
    }
    .padding(20)
    .frame(width: width)
  }
}

/// Sheet showing the `llama serve` invocation the GUI produces, opened from
/// the Advanced tab.
///
/// Behind a button rather than inline: most people never read it, and inline
/// it filled the tab, which made a tab meant to be skippable look like
/// something to study. Nothing is lost by hiding it -- it reflects settings
/// from the other tabs, so it was never on screen while they changed anyway.
/// A sheet also gets to be wider than the settings pane, so long paths wrap
/// less.
struct ServerCommandSheet: View {
  @Environment(\.dismiss) private var dismiss

  /// Built once per showing: the sheet is modal, so no setting can change
  /// while it's up.
  private let command =
    LlamaServer.buildLaunchSpec()?.displayCommand ?? "llama not installed"

  var body: some View {
    // Titled the way the row that opens it is, with the "you don't run this"
    // right under the title, where the eye lands -- without it, the colored
    // command reads as instructions.
    SettingsSheet(
      title: "Server command",
      subtitle: "See how the app starts the server.",
      width: 640
    ) {
      // The command itself: monospaced, wrapping, and selectable so a user can
      // read or grab any part of it. Lightly syntax-highlighted to make the
      // structure (env vars, flags, values) easier to scan. Scrolls past a cap
      // so a long set of custom arguments can't push the buttons off screen.
      ScrollView {
        Text(ServerCommandHighlighter.highlight(command))
          .font(.system(size: 11, design: .monospaced))
          .textSelection(.enabled)
          .frame(maxWidth: .infinity, alignment: .leading)
          .fixedSize(horizontal: false, vertical: true)
          .padding(10)
      }
      .frame(maxHeight: 360)
      .fixedSize(horizontal: false, vertical: true)
      .background(Color(nsColor: .textBackgroundColor))
      .clipShape(RoundedRectangle(cornerRadius: 6))
      .overlay(
        RoundedRectangle(cornerRadius: 6)
          .stroke(Color(nsColor: .separatorColor), lineWidth: 1)
      )
    } footer: {
      Spacer()

      // The usual reason to open this is to run the command by hand or
      // paste it into a bug report; selecting a dozen wrapped lines is
      // fiddly.
      Button("Copy") {
        Clipboard.copy(command)
      }

      Button("Done") {
        dismiss()
      }
      .keyboardShortcut(.defaultAction)
    }
  }
}

/// Sheet for editing the Hugging Face access token.
struct HFTokenSheet: View {
  let currentToken: String
  let onSave: (String) -> Void

  @Environment(\.dismiss) private var dismiss
  @State private var tokenText: String = ""

  private var trimmed: String {
    tokenText.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  var body: some View {
    SettingsSheet(
      title: "Hugging Face token",
      subtitle: "Only needed for gated or private models.",
      width: 400
    ) {
      // A plain one-line field: a token is a single word, and Return then
      // reaches the default Save button instead of inserting a newline.
      // Monospaced so a pasted token is easy to check character by character.
      TextField("", text: $tokenText, prompt: Text("hf_…"))
        .textFieldStyle(.roundedBorder)
        .font(.system(size: 12, design: .monospaced))
    } footer: {
      // Validation hint replaces the link once there's something to correct.
      if !trimmed.isEmpty && !UserSettings.isValidHFToken(trimmed) {
        Text("Invalid token format")
          .font(.caption)
          .foregroundStyle(.red)
      } else {
        // The sheet is modal, so it needs its own way out to the token page.
        Link(
          "Create a token \u{2197}",
          destination: URL(string: "https://huggingface.co/settings/tokens")!
        )
        .font(.caption)
      }

      Spacer()

      Button("Cancel") {
        dismiss()
      }
      .keyboardShortcut(.cancelAction)

      Button("Save") {
        onSave(trimmed)
        dismiss()
      }
      .keyboardShortcut(.defaultAction)
      .disabled(!trimmed.isEmpty && !UserSettings.isValidHFToken(trimmed))
    }
    .onAppear {
      tokenText = currentToken
    }
  }
}

/// Sheet for editing the server port. `onSave` receives the new port, or nil
/// to reset to the default (when the field is cleared or set to the default).
struct ServerPortSheet: View {
  let currentPort: Int
  let onSave: (Int?) -> Void

  @Environment(\.dismiss) private var dismiss
  @State private var portText: String = ""
  // Set only after a failed Save attempt, so the error isn't flashed while
  // the user is still editing; cleared as soon as the field changes again.
  @State private var error: String?

  private var trimmed: String {
    portText.trimmingCharacters(in: .whitespaces)
  }

  /// Parsed port, or nil if the field isn't a valid in-range number.
  private var parsedPort: Int? {
    guard let port = Int(trimmed), UserSettings.serverPortRange.contains(port) else {
      return nil
    }
    return port
  }

  var body: some View {
    SettingsSheet(title: "Server port", width: 320) {
      TextField(String(LlamaServer.defaultPort), text: $portText)
        .textFieldStyle(.roundedBorder)
        // Enter saves, matching the Save button.
        .onSubmit { save() }
        // Editing clears a stale error so it never lingers mid-type.
        .onChange(of: portText) { _, _ in error = nil }
    } footer: {
      // Validation hint -- shown only after a failed Save, not while typing.
      if let error {
        Text(error)
          .font(.caption)
          .foregroundStyle(.red)
      }

      Spacer()

      Button("Cancel") {
        dismiss()
      }
      .keyboardShortcut(.cancelAction)

      Button("Save") {
        save()
      }
      .keyboardShortcut(.defaultAction)
    }
    .onAppear {
      portText = String(currentPort)
    }
  }

  /// Saves the edited port. Empty or the default resets the override (nil).
  /// Otherwise the value must be in range and the port free to bind -- on
  /// failure the sheet stays open with an explanation.
  private func save() {
    if trimmed.isEmpty || parsedPort == LlamaServer.defaultPort {
      onSave(nil)
      dismiss()
      return
    }

    guard let port = parsedPort else {
      let range = UserSettings.serverPortRange
      error = "Port must be between \(String(range.lowerBound)) and \(String(range.upperBound))."
      return
    }

    // Re-selecting the current port is a no-op; skip the availability check,
    // which would otherwise fail because our own server already holds it.
    if port != currentPort && !LlamaServer.isPortAvailable(port) {
      error = "Port \(String(port)) is already in use. Pick another."
      return
    }

    onSave(port)
    dismiss()
  }
}
