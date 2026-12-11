import Foundation

/// Resolved file paths for a downloaded model.
/// Separates "what is this model" (`Model`) from "where is it on disk".
struct ResolvedPaths {
  /// Absolute path to the main model file
  let modelFile: String
  /// Absolute paths to additional shard files (multi-part models)
  let additionalParts: [String]
  /// Absolute path to the mmproj file (vision models), nil if not applicable
  let mmprojFile: String?
  /// Absolute path to a *sidecar* draft head (`dflash-….gguf` or `mtp-….gguf`)
  /// shipped beside the main weights, nil when absent. When set we pass it to
  /// llama-server as `spec-draft-model` alongside `model.draftHead`'s `spec-type`.
  let draftSidecarFile: String?
  /// Whether llama-server has to take each input to this model in a single
  /// batch, which makes the batch size -- not the context -- the longest input
  /// it accepts. True for embedding models (they attend in both directions)
  /// and for decision models llama.cpp scores from its embeddings output in
  /// one pass (`laya`, `clef`, `lfm2-d1-omni` -- see
  /// `common_init_result` in llama.cpp's `common.cpp`). `models.ini` sizes
  /// their batches to the context.
  let batchesWholeInput: Bool
  /// HF cache repo directory name (e.g. "models--bartowski--Llama-3.2-1B-Instruct-GGUF").
  /// Used by deletion to clean up the per-repo directory tree.
  let hfRepoDirName: String

  init(
    modelFile: String,
    additionalParts: [String],
    mmprojFile: String?,
    draftSidecarFile: String? = nil,
    batchesWholeInput: Bool = false,
    hfRepoDirName: String
  ) {
    self.modelFile = modelFile
    self.additionalParts = additionalParts
    self.mmprojFile = mmprojFile
    self.draftSidecarFile = draftSidecarFile
    self.batchesWholeInput = batchesWholeInput
    self.hfRepoDirName = hfRepoDirName
  }

  /// All file paths this model occupies on disk
  var allPaths: [String] {
    var paths = [modelFile]
    paths.append(contentsOf: additionalParts)
    if let mmproj = mmprojFile {
      paths.append(mmproj)
    }
    if let draft = draftSidecarFile {
      paths.append(draft)
    }
    return paths
  }
}
