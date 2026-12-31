import Foundation

/// The speculative-decoding setup for a draft file the user picked by hand
/// on a model's page, as opposed to a head the app detected itself (see
/// `DraftHead`).
///
/// A sidecar-style head is named by its filename prefix -- the same
/// convention llama.cpp and `SidecarPicker.draftHeadPrefixes` key on -- and
/// the prefix decides the `spec-type`. The app only *drives* MTP and DFlash
/// heads automatically, but a manually chosen dspark/eagle3 head still gets
/// its kind's spec-type; only the recommended draft depth
/// (`spec-draft-n-max`) is limited to the kinds the app has numbers for.
///
/// Any other GGUF is a plain draft model: a smaller model sharing the
/// target's tokenizer, whose drafted tokens the target verifies
/// (`draft-simple`). Whether the two actually pair is the chooser's
/// question -- the same bet `models.user.ini` has always carried, now with
/// a file picker in front of it.
enum ManualDraft {
  /// Filename prefix -> `spec-type`, for the sidecar head kinds the engine
  /// knows. Keep in step with `SidecarPicker.draftHeadPrefixes` -- a scheme
  /// listed there but missing here would draft as `draft-simple` instead of
  /// its kind, which the server rejects out loud rather than silently.
  private static let headSpecTypes: [(prefix: String, specType: String)] = [
    (DraftHead.dflash.sidecarPrefix, DraftHead.dflash.specType),
    (DraftHead.mtp.sidecarPrefix, DraftHead.mtp.specType),
    ("dspark-", "draft-dspark"),
    ("eagle3-", "draft-eagle3"),
  ]

  /// The `spec-type` value for a draft file at `path`: the kind named by its
  /// prefix, or `draft-simple` for a plain draft model.
  static func specType(forPath path: String) -> String {
    let name = (path as NSString).lastPathComponent.lowercased()
    return headSpecTypes.first { name.hasPrefix($0.prefix) }?.specType ?? "draft-simple"
  }

  /// The recommended `spec-draft-n-max` for the file, or nil to let the
  /// engine use its default -- only MTP and DFlash have recommended depths
  /// (see `DraftHead.draftNMax`).
  static func draftNMax(forPath path: String) -> Int? {
    DraftHead(sidecarPath: path)?.draftNMax
  }
}