import Foundation

extension Notification.Name {
  /// Posted when the server's process state or loaded model statuses change.
  static let LBServerStateDidChange = Notification.Name("LBServerStateDidChange")
  static let LBModelDownloadsDidChange = Notification.Name("LBModelDownloadsDidChange")
  static let LBModelDownloadedListDidChange = Notification.Name("LBModelDownloadedListDidChange")
  static let LBUserSettingsDidChange = Notification.Name("LBUserSettingsDidChange")
  /// Posted when a model's downloads all finish (weights verified + promoted into
  /// the HF cache), so the menu bar can flag a not-yet-seen completion on its icon.
  static let LBModelDownloadDidComplete = Notification.Name("LBModelDownloadDidComplete")
  /// Posted when the app-owned CLI install state changes (idle/installing/failed),
  /// so the menu can surface a "setting up…" banner or a retry affordance.
  static let LBCLIInstallStateDidChange = Notification.Name("LBCLIInstallStateDidChange")
}
