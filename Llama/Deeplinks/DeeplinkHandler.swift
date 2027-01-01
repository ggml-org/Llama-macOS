import Foundation
import os.log

/// Consumes `llama://` URLs and turns them into `ModelManager` downloads.
///
/// Design notes:
///   - Silent start: the download just begins in the background. User clicks
///     the menu bar icon to see progress. No auto-popup — browser already
///     showed a "Open in Llama?" prompt, so no extra confirmation here
///     either.
///   - Nothing to persist here: if the app dies mid-download, `ModelManager`
///     brings the download back as a paused row at the next launch (see
///     `persistPlaceholder`). Re-clicking the same deeplink resumes it too --
///     it resolves to the same URLs, so the `.partial` bytes still match.
@MainActor
final class DeeplinkHandler {
  static let shared = DeeplinkHandler()

  private let logger = Logger(subsystem: Logging.subsystem, category: "DeeplinkHandler")

  func handle(url: URL) {
    guard let parsed = LlamaURL.parse(url) else {
      logger.info("Ignoring unrecognized URL: \(url.absoluteString, privacy: .public)")
      return
    }

    switch parsed {
    case .install(let repo, let quant):
      // Deeplinks fire with the menu closed, so announce progress via a hint bubble.
      install(repo: repo, quant: quant, announce: true)
    }
  }

  /// Resolves a repo+quant and starts the download, identically to a deeplink.
  /// Exposed so in-app entry points (e.g. the Discover catalog section) share
  /// the exact same resolve, dedupe, and error-surfacing path as `llama://` links.
  ///
  /// `announce` controls the menu-bar hint bubble: on for deeplinks (where the
  /// menu is closed and the bubble is the only feedback), off for in-app clicks
  /// (where the menu is open and the row itself transitions to downloading, so a
  /// bubble would just be redundant noise). Errors still surface as alerts either way.
  func install(repo: String, quant: String?, announce: Bool) {
    Task { await resolveAndInstall(repo: repo, quant: quant, announce: announce) }
  }

  private func resolveAndInstall(repo: String, quant: String?, announce: Bool) async {
    let manager = ModelManager.shared

    let resolved: HFRepoResolver.Resolved
    do {
      resolved = try await HFRepoResolver.resolve(
        repo: repo,
        quant: quant,
        token: await HFAuth.token()
      )
    } catch {
      logger.error(
        "Deeplink resolve failed for \(repo, privacy: .public): \(error.localizedDescription, privacy: .public)"
      )
      // `ResolveError` carries a user-facing title + recovery suggestion split;
      // anything else collapses to a generic title with the raw error as body.
      if let err = error as? HFRepoResolver.ResolveError {
        presentAlert(
          title: err.errorDescription ?? "Couldn’t install this model.",
          body: err.recoverySuggestion)
      } else {
        presentAlert(title: "Couldn’t install this model.", body: error.localizedDescription)
      }
      return
    }

    // Already installed? Surface a hint so repeating the deeplink doesn't feel like a no-op.
    if let existing = manager.downloadedModels.first(where: { $0.id == resolved.modelId }) {
      logger.info("Deeplink \(resolved.modelId, privacy: .public) is already installed")
      if announce { MenuController.shared?.showHint("\(existing.displayName) is already installed") }
      return
    }

    let entry = Model(
      id: resolved.modelId,
      fileSize: resolved.approximateBytes,
      downloadUrl: resolved.mainUrl,
      additionalParts: resolved.additionalParts.isEmpty ? nil : resolved.additionalParts,
      mmprojUrl: resolved.mmprojUrl,
      draftUrl: resolved.draftUrl)

    do {
      try manager.downloadModel(entry)
      // Acknowledge the deeplink with a speech bubble near the menu bar icon --
      // resolve can take a few seconds, so this is often the user's first sign
      // that the click landed. The bubble dismisses the moment they open the
      // menu, where progress is surfaced. Skipped for in-app clicks, where the
      // menu is already open and the row itself shows the download starting.
      if announce { MenuController.shared?.showHint("Downloading \(entry.displayName)…") }
    } catch {
      presentAlert(
        title: "Couldn’t start the download.",
        body: (error as? LocalizedError)?.recoverySuggestion ?? error.localizedDescription)
    }
  }

  private func presentAlert(title: String, body: String?) {
    ModalPresentation.showAlert(style: .warning, title: title, body: body, activate: true)
  }
}
