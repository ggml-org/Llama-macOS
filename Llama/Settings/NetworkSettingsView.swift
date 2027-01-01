import SwiftUI

/// The Network tab -- how the server is reached: which port, and who's
/// allowed to connect. Named for the concern rather than for the component,
/// because that's what decides who can skip the tab: someone who only ever
/// uses the server from this Mac needs neither setting.
struct NetworkSettingsView: View {
  var refresh: SettingsRefresh

  @State private var showingServerPortSheet = false
  // The code's modules follow the appearance, so the row has to redraw on a
  // theme change.
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.displayScale) private var displayScale

  var body: some View {
    let _ = refresh.tick
    Form {
      // Server port section
      Section {
        SettingRow(
          title: "Server port",
          description: "The port the server listens on. Default \(String(LlamaServer.defaultPort))."
        ) {
          HStack(spacing: 6) {
            // Only offer a reset when a custom port is set.
            if UserSettings.serverPort != nil {
              RestoreDefaultButton {
                // nil resets to the default; the setter restarts the server once.
                UserSettings.serverPort = nil
                refresh.bump()
              }
            }

            Button {
              showingServerPortSheet = true
            } label: {
              Text(String(LlamaServer.port))
            }
          }
        }
      }
      .sheet(isPresented: $showingServerPortSheet) {
        ServerPortSheet(currentPort: LlamaServer.port) { newPort in
          // nil resets to the default; the setter restarts the server once.
          UserSettings.serverPort = newPort
          refresh.bump()
        }
      }

      // Network access section
      Section {
        networkAccessControl
      }

      // Address section -- only once there's an address another device could
      // actually use.
      if let url = otherDeviceURL {
        Section {
          addressRow(url)
        }
      }

    }
    .formStyle(.grouped)
  }

  /// The URL another device would use to reach the server, or nil when the
  /// server is on loopback -- a QR code for `localhost` would be a code for
  /// the scanning phone's own self, and there's no address worth printing.
  ///
  /// Derived from settings rather than from the running server, so it's right
  /// the instant the option is picked instead of after the restart lands.
  private var otherDeviceURL: URL? {
    let components = LlamaServer.webuiComponents()
    guard components.host != "localhost" else { return nil }
    return components.url
  }

  /// The address another device would use, with its QR code shown inline.
  ///
  /// Inline rather than behind a button: the code is the whole point of the
  /// row, the pane has the room, and a click to reveal it would only be worth
  /// asking for if it were usually in the way. In the menu it *is* in the way
  /// -- that's a small popup you open dozens of times a day -- which is why
  /// the same code hides behind a button there and sits in the open here.
  private func addressRow(_ url: URL) -> some View {
    HStack(alignment: .top, spacing: 16) {
      VStack(alignment: .leading, spacing: 2) {
        Text("Address")

        Text("Open this on another device, or scan the code.")
          .font(.system(size: 11))
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)

        // The address in text as well as in the code: it's the fallback when
        // a camera won't cooperate, and it's what you'd paste into a config.
        Text(url.absoluteString)
          .font(.system(size: 11, design: .monospaced))
          .textSelection(.enabled)
          .padding(.top, 4)
      }

      Spacer(minLength: 0)

      // No padding around it: the code is transparent and the card is a flat
      // surface, so the card's own margins serve as the quiet zone, at several
      // times the four modules a decoder asks for.
      if let image = QRCode.image(
        for: url.absoluteString, size: QRCode.size, dark: colorScheme == .dark,
        scale: displayScale)
      {
        Image(nsImage: image)
          // No smoothing: blurred module edges are what a camera fails on.
          .interpolation(.none)
      }
    }
  }

  /// The control for network access: every option listed with what it means,
  /// rather than a compact picker whose consequences only appear once you've
  /// already picked. The warning that matters here -- the server has no
  /// password, so "This network" hands it to whoever else is on the wifi --
  /// is only useful *before* the click, which rules out describing the
  /// selected state alone.
  ///
  /// A hand-set address gets a label instead: it was configured outside the
  /// app, so we report it rather than offering to overwrite it.
  @ViewBuilder private var networkAccessControl: some View {
    if case .custom(let address) = UserSettings.networkAccess {
      SettingRow(
        title: "Allow network access", description: "Bound to an address set outside the app."
      ) {
        Text(address)
          .foregroundStyle(.secondary)
      }
    } else {
      // Read once per render rather than per option (avoids repeated `getifaddrs`
      // syscalls) while still picking up Tailscale sign-in/out while open.
      let tailscaleAddress = TailscaleInterface.address()
      VStack(alignment: .leading, spacing: 10) {
        Text("Allow network access")

        // The gap between options has to beat the gap inside one, or a
        // description reads as belonging to the option below it as much as to
        // its own -- the pairing is what makes the list scannable.
        VStack(alignment: .leading, spacing: 8) {
          networkAccessOption(.off, title: "Off", tailscaleAddress: tailscaleAddress)
          networkAccessOption(.tailscale, title: "Tailscale", tailscaleAddress: tailscaleAddress)
          networkAccessOption(.localNetwork, title: "This network", tailscaleAddress: tailscaleAddress)
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
    }
  }

  /// One radio option: a native-looking radio dot, its title, and the line
  /// saying what choosing it would do. Tailscale is disabled -- shown, but
  /// unpickable -- when this Mac has no Tailscale address, so the control
  /// keeps the same shape whether or not Tailscale is installed. It stays
  /// pickable while *selected* without an address, since deselecting is how
  /// you'd leave that state.
  @ViewBuilder private func networkAccessOption(
    _ option: UserSettings.NetworkAccess, title: String, tailscaleAddress: String?
  ) -> some View {
    let selected = UserSettings.networkAccess == option
    let disabled = option == .tailscale && tailscaleAddress == nil && !selected

    Button {
      UserSettings.setNetworkAccess(option)
      refresh.bump()
    } label: {
      HStack(alignment: .top, spacing: 6) {
        Image(systemName: selected ? "largecircle.fill.circle" : "circle")
          .foregroundStyle(selected ? Color.accentColor : Color.secondary)
          // Nudge the dot onto the title's optical center
          .padding(.top, 1)

        VStack(alignment: .leading, spacing: 1) {
          // Baseline-aligned, not centered: the address is a smaller font, so
          // centering would float it above the title's baseline.
          HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(title)

            // The address this option binds -- a fixed property of the choice,
            // not the URL another device would use (that changes with the
            // network, and the menu shows it for the live state). Monospaced
            // and dim so it reads as an annotation: someone who knows what
            // `0.0.0.0` means gets the whole control at a glance, and someone
            // who doesn't reads the sentence below instead.
            if let bind = networkAccessBindAddress(option, tailscaleAddress: tailscaleAddress) {
              Text(bind)
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.secondary)
                // The chip does set the row height at this padding, by a
                // point or so. Deliberate: the address is cramped without it,
                // and the rows stay even because every option has one.
                .padding(.horizontal, 4)
                .padding(.vertical, 1)
                // A quiet fill rather than an outline: the port row above
                // renders its value in a bordered control that *is* clickable,
                // and an outlined chip here would borrow that affordance for
                // something inert. A fill reads as a literal, like a code span.
                .background(
                  Color(nsColor: .quaternaryLabelColor).opacity(0.5),
                  in: RoundedRectangle(cornerRadius: 4))
            }
          }

          Text(networkAccessDescription(option, tailscaleAddress: tailscaleAddress))
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)

          // Only on the option that actually exposes the Mac, and only when
          // agent mode makes that exposure mean file access rather than chat.
          if option == .localNetwork, UserSettings.agentMode {
            // "Would", not "gets": this shows on the option whether or not it's
            // selected, so it has to be true of a choice not yet made.
            SettingCaution(text: "Agent mode is on, so anyone who connects would get file access.")
              .padding(.top, 2)
          }

          // Same idea for a custom web app: every file in its folder is served,
          // so exposing the server exposes the folder.
          if option == .localNetwork, UserSettings.customWebUIDirectory != nil {
            SettingCaution(text: "A custom web app is set, so anyone who connects could read every file in its folder.")
              .padding(.top, 2)
          }
        }

        Spacer(minLength: 0)
      }
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .disabled(disabled)
    .opacity(disabled ? 0.5 : 1)
  }

  /// The address `option` binds, or nil when there's nothing true to print
  /// (Tailscale with no address on this Mac).
  private func networkAccessBindAddress(
    _ option: UserSettings.NetworkAccess, tailscaleAddress: String?
  ) -> String? {
    switch option {
    case .off: return "127.0.0.1"
    case .tailscale: return tailscaleAddress
    case .localNetwork: return "0.0.0.0"
    case .custom(let address): return address
    }
  }

  /// What choosing `option` would do -- written for someone deciding, not for
  /// someone reading back their own setting. Worth varying: the warning that
  /// matters for `.localNetwork` (no password, anyone on this wifi) is simply
  /// untrue of Tailscale, which authenticates every device itself.
  private func networkAccessDescription(
    _ option: UserSettings.NetworkAccess, tailscaleAddress: String?
  ) -> String {
    switch option {
    case .off:
      return "Only this Mac can reach the server."
    case .tailscale where tailscaleAddress == nil && UserSettings.networkAccess == .tailscale:
      // Selected, but there's no address to bind: the server has fallen back
      // to loopback on its own. Say so rather than describing what the setting
      // would do if Tailscale were running.
      return "Tailscale isn't running, so only this Mac can reach the server for now."
    case .tailscale where tailscaleAddress == nil:
      // Not "Requires Tailscale": detection is by address, so this also
      // covers Tailscale installed but signed out -- and that user would
      // read "requires Tailscale" as wrong rather than as an explanation.
      return "Requires Tailscale to be running."
    case .tailscale:
      return "Reachable from your Tailscale devices, anywhere. Stays invisible on the network you're on."
    case .localNetwork:
      return "Anyone on your current network can reach the server. It has no password -- only turn this on for a network you trust."
    case .custom:
      return "Bound to an address set outside the app."
    }
  }
}
