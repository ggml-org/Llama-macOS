import AppKit
import Foundation

/// Handles download and delete actions on model items.
/// Decouples business logic from the view.
///
/// No menu refresh happens here: every `ModelManager` mutation below posts a
/// downloads/installed-list notification, and `MenuController` rebuilds on those.
@MainActor
final class ModelActionHandler {
  private let modelManager = ModelManager.shared

  func performPrimaryAction(for model: Model) {
    switch modelManager.status(for: model) {
    case .downloading:
      // Non-destructive: stop the transfer but keep the `.partial` bytes so the row
      // flips to paused and the user can resume with another click. Discard is the
      // explicit red-X action, not row-body / pause-button click.
      modelManager.pauseModelDownload(model)
    case .available, .paused:
      // downloadModel resumes from an existing `.partial` if present.
      runDownloadAction { try modelManager.downloadModel(model) }
    case .installed:
      break
    }
  }

  func delete(model: Model) {
    // Files on disk, not `.installed`: an updating model reads as downloading
    // but is still installed, and its page offers Delete. Deleting stops the
    // update first (see `deleteDownloadedModel`).
    guard modelManager.hasInstalledFiles(model) else { return }
    modelManager.deleteDownloadedModel(model)
  }

  /// Starts downloading the model's changed files (see `ModelManager+Updates`).
  func update(model: Model) {
    runDownloadAction { try modelManager.updateModel(model) }
  }

  /// Discards an in-flight or paused download and its `.partial` files.
  /// Used by the red X button; works in both `.downloading` and `.paused` states.
  func cancelDownload(for model: Model) {
    modelManager.cancelModelDownload(model)
  }

  private func runDownloadAction(_ action: () throws -> Void) {
    do {
      try action()
    } catch {
      ModalPresentation.showAlert(
        style: .warning,
        title: error.localizedDescription,
        body: (error as? LocalizedError)?.recoverySuggestion)
    }
  }
}
