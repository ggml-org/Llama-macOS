import Foundation
import os.log

/// The generated `models.ini`, which tells llama-server (in Router Mode) which
/// models there are and how to run each: one section per installed model, with
/// the user's `models.user.ini` (`UserModelOverrides`) and aliases
/// (`ModelAliases`) merged in.
@MainActor
enum ModelsFile {
  private static let logger = Logger(subsystem: Logging.subsystem, category: "ModelsFile")

  nonisolated static let url = UserSettings.appSupportDir.appendingPathComponent("models.ini")

  /// Regenerates the file from the installed `models` and where their files are.
  /// Returns true if the file was changed, false if content was identical.
  static func update(models: [Model], resolvedPaths: [String: ResolvedPaths]) -> Bool {
    let content = content(models: models, resolvedPaths: resolvedPaths)

    // Skip write if content is identical
    if let existingData = try? Data(contentsOf: url),
      let existingContent = String(data: existingData, encoding: .utf8),
      existingContent == content
    {
      return false
    }

    do {
      try content.write(to: url, atomically: true, encoding: .utf8)
      logger.info("Updated models.ini at \(url.path)")
      return true
    } catch {
      logger.error("Failed to write models.ini: \(error)")
      return false
    }
  }

  private static func content(models: [Model], resolvedPaths: [String: ResolvedPaths]) -> String {
    // User overrides are layered on top of everything the scan produces, so the
    // generated values below are only ever defaults. See `UserModelOverrides`.
    UserModelOverrides.reload()
    let merged = ModelAliases.removeConflicts(
      from: UserModelOverrides.apply(
        to: generatedSections(models: models, resolvedPaths: resolvedPaths),
        overrides: UserModelOverrides.current))
    return UserModelOverrides.generatedFileHeader + merged.map { $0.serialized() }.joined()
  }

  /// The app's own view of `models.ini`, derived purely from the cache scan and
  /// memory profiling -- before any user overrides are applied.
  private static func generatedSections(
    models: [Model], resolvedPaths: [String: ResolvedPaths]
  ) -> [UserModelOverrides.Section] {
    var sections: [UserModelOverrides.Section] = []

    // Enable larger batch size for better performance on high-memory devices (>=32 GB RAM)
    let useLargeBatch = Double(SystemMemory.memoryMb) / 1024.0 >= 32.0

    for model in models {
      // Use the effective tier (user selection or default)
      guard let tier = model.effectiveCtxTier else { continue }

      guard let paths = resolvedPaths[model.id] else { continue }
      let modelPath = paths.modelFile
      let mmprojPath = paths.mmprojFile

      var section = UserModelOverrides.Section(name: model.id, pairs: [])
      section.set("model", modelPath)
      section.set("ctx-size", "\(tier.rawValue)")

      if let mmprojPath {
        section.set("mmproj", mmprojPath)
      }

      // Wire up speculative decoding -- a free speedup on models that ship a
      // draft head (Qwen3.6/3.8 etc.). Two shapes: a separate sidecar
      // (`dflash-….gguf` or `mtp-….gguf`, passed as the draft model), or an
      // MTP head embedded in the main weights (reused via its own MTP context,
      // no draft file). Sidecar wins when both look present. Each kind gets
      // its own draft depth (`DraftHead.draftNMax`).
      if let draftKind = model.draftHead {
        section.set("spec-type", draftKind.specType)
        if let sidecar = paths.draftSidecarFile {
          section.set("spec-draft-model", sidecar)
        }
        section.set("spec-draft-n-max", "\(draftKind.draftNMax)")
      }

      if useLargeBatch {
        section.set("ubatch-size", "2048")
      }

      // What kind of model this is, for clients reading `/v1/models`: the
      // OpenAI-style listing has no field for it, and its `architecture`
      // modalities read text-in/text-out for every kind alike.
      // llama-server passes `tags` through to each listing entry verbatim
      // (it doesn't route on them), so a client can offer only `chat` models
      // in a chat picker. Untagged models -- written by earlier app versions
      // -- were all chat models, so clients can read a missing tag as `chat`.
      section.set("tags", model.kind.rawValue)

      // llama-server only serves `/v1/embeddings` for a model started with
      // `--embeddings`. The flag also restricts the instance to embedding
      // (it can't generate), which is all an embedding model does anyway.
      if model.kind == .embedding {
        section.set("embeddings", "true")
      }

      // Some models have to take each input in one batch (embedding models,
      // and decision models like Laya and Clef -- see
      // `ResolvedPaths.batchesWholeInput`), so the longest input they accept
      // is the batch size, not the context ("input is too large to process.
      // increase the physical batch size"). Left at the defaults that's 512
      // tokens (2048 with the large ubatch above), well under the context.
      // Sizing both batches to the context makes the context the real input
      // limit. It costs memory, so these models stay at 4k
      // (see `Model.effectiveCtxTier`). A `ctx-size` in models.user.ini is
      // followed, so raising it there raises the input limit with it.
      if paths.batchesWholeInput {
        let ctx = UserModelOverrides.overriddenCtxSize(for: model.id) ?? "\(tier.rawValue)"
        section.set("batch-size", ctx)
        section.set("ubatch-size", ctx)
      }

      // Names the user pointed at this model in Settings > Aliases.
      ModelAliases.apply(to: &section)

      sections.append(section)
    }
    return sections
  }
}
