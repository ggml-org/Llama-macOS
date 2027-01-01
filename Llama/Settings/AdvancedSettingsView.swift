import AuthenticationServices
import SwiftUI

/// The Advanced tab -- settings that are safe to skip: where models are
/// stored and what authenticates their download, then the server's
/// internals (the command the app runs, and its log).
///
/// "Advanced" is the macOS convention for exactly that, so the tab answers
/// "do I need this?" before it's opened. The model settings moved here from
/// a Downloads tab of their own: almost nobody changes the directory, and
/// the token is found through the gated-model error that names it, not by
/// browsing. What it shouldn't become is the home of whatever can't be
/// placed -- the port and the custom web app are rarely touched too, but they
/// clearly belong to Network and Chat.
///
/// Two cards rather than one per row: the rows pair up (models, server),
/// and the grouping says so without section headers.
struct AdvancedSettingsView: View {
  var refresh: SettingsRefresh
  // Held by `SettingsView`, which outlives this tab: signing in continues in
  // the browser, and someone may switch tabs before it finishes.
  @Binding var isSigningInToHF: Bool
  @Binding var hfSignInError: String?

  @State private var showingHFTokenSheet = false
  @State private var showingServerCommandSheet = false
  // Presents HF's sign-in page anchored to this window.
  @Environment(\.webAuthenticationSession) private var webAuthenticationSession

  var body: some View {
    let _ = refresh.tick
    Form {
      // Models section -- where they're stored, and what authenticates their
      // download.
      Section {
        SettingRow(
          title: "Model directory",
          description: "Where downloaded models are stored."
        ) {
          HStack(spacing: 6) {
            // Only offer a reset when a custom directory is set.
            if UserSettings.hasCustomHFCacheDirectory {
              RestoreDefaultButton {
                UserSettings.hfCacheDirectory = UserSettings.defaultHFCacheDirectory
                refresh.bump()
                ModelManager.shared.refreshDownloadedModels()
              }
            }

            // One button opens the picker; it shows the current path (already
            // middle-truncated by `abbreviatedPath`) next to a folder icon.
            Button {
              chooseCacheFolder()
            } label: {
              HStack(spacing: 6) {
                Text(UserSettings.hfCacheDirectory.abbreviatedPath())
                  .lineLimit(1)

                Image(systemName: "folder")
              }
            }
          }
        }

        // One credential at a time -- an account, a pasted token, or
        // neither -- so the row never has to say which of two is in use.
        // Signing in is the default path; the token stays for private repos
        // (the sign-in doesn't ask for them) and for users who already have
        // one. A pasted token's button reopens its sheet, where clearing it
        // brings sign-in back.
        SettingRow(
          title: "Hugging Face account",
          description: "Only needed for gated or private models."
        ) {
          let hfToken = UserSettings.hfToken ?? ""
          HStack(spacing: 6) {
            if let hfAccount = UserSettings.hfAccount {
              Text(hfAccount.username)
                .foregroundStyle(.secondary)
                .lineLimit(1)

              Button("Sign Out") {
                HFAuth.signOut()
                refresh.bump()
              }
            } else if !hfToken.isEmpty {
              Button(truncatedToken(hfToken)) {
                showingHFTokenSheet = true
              }
            } else {
              // Ellipsis: opens a sheet that asks for input.
              Button("Use Token…") {
                showingHFTokenSheet = true
              }

              // Ellipsis: continues in the browser.
              Button("Sign In…") {
                signInToHF()
              }
              // A second click while the browser is up would start a second
              // flow, which ASWebAuthenticationSession rejects anyway.
              .disabled(isSigningInToHF)
            }
          }
        }
      }
      .sheet(isPresented: $showingHFTokenSheet) {
        HFTokenSheet(currentToken: UserSettings.hfToken ?? "") { newToken in
          UserSettings.hfToken = newToken.isEmpty ? nil : newToken
          refresh.bump()
        }
      }
      .alert(
        "Couldn’t sign in to Hugging Face",
        isPresented: Binding(
          get: { hfSignInError != nil },
          set: { if !$0 { hfSignInError = nil } }
        )
      ) {
        Button("OK") {}
      } message: {
        Text(hfSignInError ?? "")
      }

      // Server section -- the command the app runs, and the log of what it
      // printed. Side by side because the log is the output of that command.
      Section {
        SettingRow(
          title: "Server command",
          description: "See how the app starts the server."
        ) {
          Button("Show") { showingServerCommandSheet = true }
        }

        // Opened in Console.app rather than an in-app viewer: Console already
        // follows the file live and has search, so there's nothing to build or
        // maintain.
        SettingRow(
          title: "Server log",
          description: "Output from the current server session."
        ) {
          Button("Open") { openServerLog() }
        }
      }
      .sheet(isPresented: $showingServerCommandSheet) {
        ServerCommandSheet()
      }
    }
    .formStyle(.grouped)
  }

  /// Opens a folder picker and updates the HF cache directory
  private func chooseCacheFolder() {
    guard
      let url = FolderPicker.choose(
        message: "Choose a directory for downloaded models",
        directoryURL: UserSettings.hfCacheDirectory,
        canCreateDirectories: true)
    else { return }
    UserSettings.hfCacheDirectory = url
    refresh.bump()
    ModelManager.shared.refreshDownloadedModels()
  }

  /// Runs "Sign in with Hugging Face" and reflects the result in the row.
  /// Cancelling (closing the browser sheet) just returns to the signed-out row.
  private func signInToHF() {
    isSigningInToHF = true
    Task {
      defer { isSigningInToHF = false }
      do {
        if try await HFAuth.signIn(using: webAuthenticationSession) != nil {
          // Picks up the signed-in account and cleared token (`HFAuth.signIn`).
          refresh.bump()
        }
      } catch {
        hfSignInError = error.localizedDescription
      }
    }
  }

  /// Truncated HF token for display -- e.g. "hf_...xyz1"
  private func truncatedToken(_ token: String) -> String {
    guard token.count > 7 else { return token }
    return "\(token.prefix(3))...\(token.suffix(4))"
  }

  /// Opens the log in Console.app specifically -- the default app for `.log`
  /// can be a text editor, which shows a snapshot that doesn't update. Falls
  /// back to the default app if Console can't be found.
  private func openServerLog() {
    let log = URL(fileURLWithPath: LlamaServer.logFilePath)
    if let console = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Console") {
      NSWorkspace.shared.open([log], withApplicationAt: console, configuration: NSWorkspace.OpenConfiguration())
    } else {
      NSWorkspace.shared.open(log)
    }
  }
}
