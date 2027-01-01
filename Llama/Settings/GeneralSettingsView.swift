import SwiftUI

/// The General tab -- how the app itself behaves, as distinct from the
/// server it runs or the models it stores.
struct GeneralSettingsView: View {
  var refresh: SettingsRefresh

  var body: some View {
    let _ = refresh.tick
    Form {
      // Launch at login section
      Section {
        SettingRow(
          title: "Launch at login",
          description: "Starts with your Mac and waits in the menu bar."
        ) {
          Toggle("", isOn: refresh.binding({ LaunchAtLogin.isEnabled }, { _ = LaunchAtLogin.setEnabled($0) }))
            .labelsHidden()
        }
      }

      // Sleep idle time section
      Section {
        SettingRow(
          title: "Unload when idle",
          description: "Frees memory by unloading a model after this long without use."
        ) {
          PillPicker(
            options: UserSettings.SleepIdleTime.allCases.map { ($0, $0.displayName) },
            selection: refresh.binding({ UserSettings.sleepIdleTime }, { UserSettings.sleepIdleTime = $0 }),
            isDebugOnly: { $0.isDebugOnly }
          )
        }
      }

    }
    .formStyle(.grouped)
  }
}
