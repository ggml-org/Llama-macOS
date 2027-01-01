import SwiftUI

/// The Chat tab -- settings that shape the chat interface the server
/// serves: what models are allowed to do in it, and how to summon it.
struct ChatSettingsView: View {
  var refresh: SettingsRefresh

  var body: some View {
    let _ = refresh.tick
    Form {
      // Settings are ordered by how many people need them: the quick prompt
      // is for anyone who chats in the built-in UI, the custom web app for
      // people building their own chat, and agent mode for fewer still.

      // Global-input shortcut section. It belongs here rather than in General:
      // the panel it opens only hands the prompt off to the web UI, so the
      // setting is meaningless to someone who uses the server through the API
      // or a third-party app.
      Section {
        SettingRow(
          title: "Quick prompt",
          description: "A keyboard shortcut that opens a prompt window from any app."
        ) {
          HStack(spacing: 6) {
            // Resetting means clearing: no shortcut is the default.
            if UserSettings.globalInputShortcut != nil {
              RestoreDefaultButton {
                UserSettings.globalInputShortcut = nil
                refresh.bump()
              }
            }

            ShortcutRecorder(
              combo: refresh.binding(
                { UserSettings.globalInputShortcut },
                { UserSettings.globalInputShortcut = $0 })
            )
          }
        }
      }

      // Custom web app section -- for people building their own chat.
      Section {
        // No hint about the built-in chat's service worker: a browser that
        // has opened the built-in chat used to keep showing it after the
        // switch, but since llama.cpp b11258 the server answers `/sw.js`
        // with a worker that removes itself, so the tab reloads into the
        // custom UI on its own. Only an unmanaged engine older than that
        // still shows the old behavior -- too rare to explain here.
        SettingRow(
          title: "Custom web app",
          description:
            "Serves your own web app in place of the built-in chat, at the same address as the API.",
          caution: customWebUICaution
        ) {
          let customWebUIDir = UserSettings.customWebUIDirectory
          HStack(spacing: 6) {
            // Resetting means going back to the built-in UI.
            if customWebUIDir != nil {
              RestoreDefaultButton {
                UserSettings.customWebUIDirectory = nil
                refresh.bump()
              }
            }

            // "Choose…" until a folder is set, then the folder itself -- the
            // same button as the model directory, so it reads as a location.
            Button {
              chooseWebUIFolder()
            } label: {
              HStack(spacing: 6) {
                if let customWebUIDir {
                  // Shorter than the model directory's cap: this row shares
                  // its width with the reset button, and the leaf folder (the
                  // part that says which UI it is) must survive truncation.
                  Text(customWebUIDir.abbreviatedPath(maxLen: 28))
                    .lineLimit(1)
                } else {
                  Text("Choose…")
                }

                Image(systemName: "folder")
              }
            }
          }
        }
      }

      // Agent mode section. Last in the tab: few people need it -- agents like
      // Pi or OpenClaw bring their own tools -- and it's the one setting here
      // that gives models access to the Mac.
      Section {
        SettingRow(
          title: "Agent mode",
          description:
            "Lets models read and edit files and run commands on this Mac. Not needed for agents like Pi or OpenClaw, which bring their own tools.",
          caution: agentModeCaution
        ) {
          // The setter posts the settings-change notification, which restarts
          // the server with/without `--agent`.
          Toggle("", isOn: refresh.binding({ UserSettings.agentMode }, { UserSettings.agentMode = $0 }))
            .labelsHidden()
        }
      }
    }
    .formStyle(.grouped)
  }

  /// The caution for the custom web app row, or nil when the server is
  /// reachable only from this Mac.
  ///
  /// The server hands out every file in the folder, dotfiles included, so
  /// network access widens who can read it. Shown whether or not a folder is
  /// set, for the same reason as `agentModeCaution`: it's there to inform the
  /// choice, so it has to be readable before it's made.
  private var customWebUICaution: String? {
    guard let who = networkAudience else { return nil }
    return "Network access is on, so \(who) could read every file in the chosen folder."
  }

  /// The caution for the agent mode row, or nil when the server is reachable
  /// only from this Mac.
  ///
  /// Deliberately not gated on `agentMode`: the point is to inform the
  /// decision to turn it on, so it has to be readable before the click -- the
  /// same reason the network access options describe themselves rather than
  /// only the chosen one. "Could" rather than "can" is what lets one sentence
  /// serve both states of the toggle.
  ///
  /// Both halves earn their place: naming the setting keeps the cause
  /// attached, and naming the people is what makes it a warning rather than a
  /// status line.
  private var agentModeCaution: String? {
    guard let who = networkAudience else { return nil }
    return "Network access is on, so \(who) could do this too."
  }

  /// Who besides this Mac's user can reach the server, phrased to follow
  /// "so", or nil when it's only them. Shared by the cautions on settings
  /// whose risk grows with network access.
  private var networkAudience: String? {
    guard exposedBeyondThisMac else { return nil }
    if case .custom = UserSettings.networkAccess { return "anything that can reach the server" }
    return "anyone on your current network"
  }

  /// Whether the server is reachable by people other than this Mac's user, so
  /// agent mode's powers are theirs too. Tailscale is deliberately excluded:
  /// it reaches your own devices, which is who the capability was for.
  private var exposedBeyondThisMac: Bool {
    switch UserSettings.networkAccess {
    case .localNetwork, .custom: return true
    case .off, .tailscale: return false
    }
  }

  /// Opens a folder picker and sets it as the custom web app.
  ///
  /// Refuses a folder with no `index.html` at its top level: the server would
  /// start fine and then answer the root with a 404, which reads as the app
  /// being broken rather than as the wrong folder. The common way to get there
  /// is picking a project folder instead of its build output, so the alert
  /// says what's missing rather than just "invalid folder".
  private func chooseWebUIFolder() {
    guard
      let url = FolderPicker.choose(
        message: "Choose a folder with an index.html to serve as the web app",
        directoryURL: UserSettings.customWebUIDirectory,
        canCreateDirectories: false)
    else { return }

    // Checked before `index.html`, so a project root that also lacks one gets
    // the more specific message.
    if let marker = projectMarker(in: url) {
      ModalPresentation.showAlert(
        style: .warning, title: "This folder has a \(marker)",
        body: "The server hands out every file in the folder, so \(marker) would be readable too. Choose the folder with just the built web app -- usually build or dist.")
      return
    }

    guard LlamaServer.hasIndexPage(url) else {
      ModalPresentation.showAlert(
        style: .warning, title: "No index.html in this folder",
        body: "Choose the folder that holds your web app's index.html -- for a project with a build step, that's usually its build output.")
      return
    }

    UserSettings.customWebUIDirectory = url
    refresh.bump()
  }

  /// The first entry in `dir` that marks it as a project folder rather than a
  /// build output -- `.git`, or an `.env` file -- or nil if there's none.
  ///
  /// The server serves every file in the folder, dotfiles included, so a
  /// project root would hand out its history and secrets. It's also an easy
  /// pick to make by mistake: a plain Vite project keeps its `index.html` at
  /// the root, so the `index.html` check alone would let it through. Only the
  /// top level is checked -- that's where both live in a project root.
  private func projectMarker(in dir: URL) -> String? {
    let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
    return names.sorted().first { $0 == ".git" || $0 == ".env" || $0.hasPrefix(".env.") }
  }
}
