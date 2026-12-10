import AppKit
import Foundation
import os.log

/// A web app installed for the WebUI: a Safari Web App ("Add to Dock", Safari
/// 17+), or an app installed from Chrome or another Chromium browser.
///
/// macOS doesn't route links to a web app on its own -- opening its URL
/// lands in the default browser even with one installed -- so WebUI links
/// find the app here and hand it the link directly.
///
/// Either kind is an app bundle in `~/Applications` whose Info.plist records
/// the URL it was pinned to. Detection only, never installation: installing
/// is the user's own step in their browser.
@MainActor
enum InstalledWebApp {

  private nonisolated static let logger = Logger(subsystem: Logging.subsystem, category: "InstalledWebApp")

  /// The prefix Safari stamps on every web app's bundle identifier; the UUID
  /// that follows is per-install.
  private static let safariBundleIDPrefix = "com.apple.Safari.WebApp."

  /// Safari installs at the top of `~/Applications`, Chromium browsers in a
  /// folder of their own there (`Chrome Apps.localized`, `Edge Apps.localized`).
  private static let chromiumAppsFolderSuffix = " Apps.localized"

  private enum Browser {
    case safari
    /// The app's id in the browser that installed it.
    case chromium(appID: String, browserBundleID: String)
  }

  private struct App {
    let url: URL
    let bundleID: String
    let startURL: URLComponents
    let browser: Browser

    /// Reads the bundle at `url`; nil unless it's a web app. Both browsers'
    /// keys are undocumented, so a format change in a future version degrades
    /// to no match and the browser.
    init?(at url: URL) {
      guard let info = NSDictionary(contentsOf: url.appendingPathComponent("Contents/Info.plist")),
        let bundleID = info["CFBundleIdentifier"] as? String
      else { return nil }

      let startURLString: String
      if bundleID.hasPrefix(InstalledWebApp.safariBundleIDPrefix),
        let manifest = info["Manifest"] as? [String: Any],
        let start = manifest["start_url"] as? String
      {
        startURLString = start
        browser = .safari
      } else if let start = info["CrAppModeShortcutURL"] as? String,
        let appID = info["CrAppModeShortcutID"] as? String,
        let browserBundleID = info["CrBundleIdentifier"] as? String
      {
        startURLString = start
        browser = .chromium(appID: appID, browserBundleID: browserBundleID)
      } else {
        return nil
      }
      guard let startURL = URLComponents(string: startURLString) else { return nil }

      self.url = url
      self.bundleID = bundleID
      self.startURL = startURL
    }
  }

  /// Shows `url` (a WebUI link) in the web app installed for the server.
  /// Returns false when there is none, so the caller opens the browser.
  ///
  /// A bare origin ("Open chat") launches or activates the app, leaving a
  /// running one on whatever it shows. A link with a query (a model to
  /// select, a captured prompt) has to reach the app as navigation, so the
  /// WebUI reads the same query a browser visit would. Either step failing
  /// falls back to the browser, so a click always opens something.
  static func open(_ url: URL) -> Bool {
    #if DEBUG
      // Demo recordings open chat links in a throwaway viewer instead of the
      // user's web app or browser, whose tabs and chat history would show up
      // on camera:
      //   defaults write app.llama.Llama.dev debugChatOpener <path to .app>
      if let path = UserDefaults.standard.string(forKey: "debugChatOpener") {
        NSWorkspace.shared.open(
          [url], withApplicationAt: URL(fileURLWithPath: path), configuration: NSWorkspace.OpenConfiguration())
        return true
      }
    #endif
    guard let app = installedApp(for: url),
      var link = URLComponents(url: url, resolvingAgainstBaseURL: false)
    else { return false }

    // A web app only navigates within its own origin and hands anything else
    // to the default browser, so the link has to arrive on the host the app
    // was pinned to.
    link.host = app.startURL.host
    guard let linkURL = link.url else { return false }
    let deliver = link.query != nil

    enqueue(app.bundleID) {
      // A Chromium app's shim drops an open-URL event and shows its start URL
      // instead, so the link goes through its browser.
      if deliver, case .chromium(let appID, let browserBundleID) = app.browser {
        await openInChromium(linkURL, appID: appID, browserBundleID: browserBundleID, fallbackURL: url)
        return
      }
      guard await launch(app) else {
        openInBrowser(url)
        return
      }
      guard deliver else { return }
      do {
        // Delivered as an open-URL event, which a Safari Web App turns into
        // navigation -- the only way it takes a URL other than its start URL.
        _ = try await NSWorkspace.shared.open(
          [linkURL], withApplicationAt: app.url, configuration: NSWorkspace.OpenConfiguration())
      } catch {
        logger.error("Delivering link to web app: \(error.localizedDescription, privacy: .public)")
        // The original link, not the rehosted one: it's the server's own
        // address, while the rehosted one only made sense for the app.
        openInBrowser(url)
      }
    }
    return true
  }

  /// The fallback when the app can't take the link. Not awaited -- a cold
  /// browser start would hold up the next request for this app.
  private static func openInBrowser(_ url: URL) {
    NSWorkspace.shared.open(url, configuration: NSWorkspace.OpenConfiguration())
  }

  /// Opens `url` in a new window of the Chromium app `appID`, the way the
  /// app's shortcut menu entries do, or `fallbackURL` in the default browser
  /// when that fails.
  ///
  /// A new instance, like `open -n`: a running browser takes no arguments
  /// from LaunchServices, while a second process hands its command line to
  /// the running one and exits.
  private static func openInChromium(
    _ url: URL, appID: String, browserBundleID: String, fallbackURL: URL
  ) async {
    guard let browserURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: browserBundleID) else {
      openInBrowser(fallbackURL)
      return
    }
    let configuration = NSWorkspace.OpenConfiguration()
    configuration.createsNewApplicationInstance = true
    configuration.arguments = [
      "--app-id=\(appID)",
      "--app-launch-url-for-shortcuts-menu-item=\(url.absoluteString)",
    ]
    do {
      _ = try await NSWorkspace.shared.openApplication(at: browserURL, configuration: configuration)
    } catch {
      logger.error("Opening link in Chromium app: \(error.localizedDescription, privacy: .public)")
      openInBrowser(fallbackURL)
    }
  }

  /// The web app pinned to the server `url` points at, if any.
  ///
  /// The menu builds its links from the resolved host (the LAN address while
  /// the server is exposed), while an app stays pinned to whatever host it was
  /// installed from. So an app matches on the link's own host, or on loopback
  /// while the server answers there -- one pinned to an address the server no
  /// longer serves is skipped, as its window would only show connection
  /// errors.
  private static func installedApp(for url: URL) -> App? {
    guard let host = url.host?.lowercased() else { return nil }
    var hosts: Set<String> = [host]
    if LlamaServer.servesLoopback {
      hosts.formUnion(["localhost", "127.0.0.1"])
    }

    let applications = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications")
    let top = contents(of: applications)
    let chromiumFolders = top.filter { $0.lastPathComponent.hasSuffix(chromiumAppsFolderSuffix) }
    let bundles = ([top] + chromiumFolders.map(contents(of:))).joined().filter { $0.pathExtension == "app" }

    return bundles.lazy.compactMap(App.init(at:)).first { app in
      let start = app.startURL
      guard let startHost = start.host?.lowercased() else { return false }
      return start.scheme == url.scheme && start.port == url.port && hosts.contains(startHost)
    }
  }

  /// A folder's items, sorted so that with several matching installs the
  /// pick is stable.
  private static func contents(of directory: URL) -> [URL] {
    let contents = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
    return contents.sorted { $0.lastPathComponent < $1.lastPathComponent }
  }

  /// Launches or activates the app. Returns false when LaunchServices refuses
  /// -- a matching plist doesn't guarantee a launchable bundle (one copied
  /// from another Mac reads as damaged, and registration can be rejected).
  ///
  /// A cold start also waits for the first page to be under way: a link
  /// delivered before there is a webview to navigate is swallowed, and the
  /// app stays on its start URL.
  private static func launch(_ app: App) async -> Bool {
    let wasRunning = !NSRunningApplication.runningApplications(withBundleIdentifier: app.bundleID).isEmpty
    do {
      // Awaited rather than the synchronous open, which blocks the main
      // thread for as long as a cold launch takes.
      _ = try await NSWorkspace.shared.openApplication(
        at: app.url, configuration: NSWorkspace.OpenConfiguration())
    } catch {
      logger.error("Launching web app: \(error.localizedDescription, privacy: .public)")
      return false
    }
    if !wasRunning {
      try? await Task.sleep(nanoseconds: 2_000_000_000)
    }
    return true
  }

  /// The latest request per app, each awaiting the one before it. Without
  /// this, two clicks during a cold start (model A, then B) could land out of
  /// order: the second sees the app running, skips the wait, and delivers
  /// first -- and A's late delivery then navigates away from B.
  private static var chains: [String: Task<Void, Never>] = [:]

  /// Runs `body` once every earlier request for the same app has finished.
  private static func enqueue(_ bundleID: String, _ body: @escaping @MainActor () async -> Void) {
    let previous = chains[bundleID]
    chains[bundleID] = Task {
      await previous?.value
      await body()
    }
  }
}
