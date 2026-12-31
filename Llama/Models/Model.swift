import Foundation

/// Represents an installed or installable AI model.
/// Built from a deeplink resolve (placeholder pre-download) or from the HF
/// cache scan (post-install). Metadata is parsed from the HF repo dir name and
/// the GGUF filename — there is no curated catalog backing this struct.
struct Model: Identifiable, Codable {
  /// Stable model id built by `makeId` — the verbatim `{org}/{repo}:{TAG}`,
  /// exactly llama-server's `-hf` shorthand, for every org. Stable across the
  /// deeplink and post-install scan paths because both derive the tag through
  /// `GGUFQuant.tag(forPath:)` and build the id through `makeId`.
  let id: String
  /// Maximum context length in tokens. 128k upper bound — clamped by the
  /// memory budget once `ctxBytesPer1kTokens` is measured.
  let ctxWindow: Int
  /// Total bytes on disk for the model (main + shards + mmproj).
  let fileSize: Int64
  /// Estimated KV-cache footprint for a 1k-token context, in bytes.
  /// 0 = MemProfile probe is pending; -1 = probe failed; >0 = measured.
  var ctxBytesPer1kTokens: Int
  /// Measured resident weight memory in bytes from the MemProfile probe.
  /// 0 means unavailable — compatibility math falls back to
  /// `fileSize * overheadMultiplier`. For MoE models this is much smaller than
  /// `fileSize`, since only active experts contribute to resident memory.
  var residentBytes: Int
  /// Remote main GGUF URL — used by the deeplink download path. Sideloaded
  /// scan-discovered entries set this to `file:///` since no remote URL is
  /// needed once files are on disk.
  let downloadUrl: URL
  /// Additional shard URLs for multi-part GGUFs (00002-of-00003.gguf etc.).
  /// `llama-server` discovers these in the same directory as the main file.
  let additionalParts: [URL]?
  /// Vision projection sidecar URL (mmproj.gguf). Pre-download placeholders
  /// from the deeplink path carry this when the resolver attaches one.
  let mmprojUrl: URL?
  /// Draft-head sidecar URL (`dflash-….gguf` or `mtp-….gguf`, see
  /// `DraftHead`). Some repos ship a speculative-decoding head alongside the
  /// main weights; when present we download it and hand it to llama-server as
  /// the draft model. Pre-download placeholders carry this when the resolver
  /// attaches one.
  let draftUrl: URL?
  /// The draft head this model runs with, as the cache scan found it on disk --
  /// an embedded MTP head in the main weights or a quant-matched sidecar. Set
  /// by the scan, which is the only place both forms are visible (see
  /// `HFCache.buildSideloadedEntry`); the deeplink path leaves it nil and
  /// carries the sidecar in `draftUrl` instead. Read it through `draftHead`.
  let scannedDraftHead: DraftHead?
  /// The media the model's projector takes, read from the projector's header
  /// by the cache scan (see `HFCache.buildSideloadedEntry`). Nil when there's
  /// no projector, and for download placeholders -- the deeplink path can't
  /// read a file it hasn't downloaded, and carries the sidecar in `mmprojUrl`
  /// instead. Read it through `hasVisionSupport` / `hasAudioInput`.
  let scannedMediaInputs: MediaInputs?
  /// What the model does, which decides how it's served and offered: a chat
  /// model generates text; a decision model scores the options of typed
  /// questions through `/v1/systemone`; an embedding model turns input into
  /// vectors through `/v1/embeddings`. Read from the GGUF header by the cache
  /// scan (see `GGUFMetadata.kind`); the deeplink path can't know it before the
  /// file is on disk, so it leaves this `.chat`.
  let kind: ModelKind

  init(
    id: String,
    ctxWindow: Int = 131_072,
    fileSize: Int64,
    ctxBytesPer1kTokens: Int = 0,
    residentBytes: Int = 0,
    downloadUrl: URL,
    additionalParts: [URL]? = nil,
    mmprojUrl: URL? = nil,
    draftUrl: URL? = nil,
    scannedDraftHead: DraftHead? = nil,
    scannedMediaInputs: MediaInputs? = nil,
    kind: ModelKind = .chat
  ) {
    self.id = id
    self.ctxWindow = ctxWindow
    self.fileSize = fileSize
    self.ctxBytesPer1kTokens = ctxBytesPer1kTokens
    self.residentBytes = residentBytes
    self.downloadUrl = downloadUrl
    self.additionalParts = additionalParts
    self.mmprojUrl = mmprojUrl
    self.draftUrl = draftUrl
    self.scannedDraftHead = scannedDraftHead
    self.scannedMediaInputs = scannedMediaInputs
    self.kind = kind
  }

  /// Decoding treats `kind` and the `scanned…` fields as optional:
  /// download placeholders are `Model`s written to disk by earlier app
  /// versions, and a required key would make every paused download from before
  /// the field existed fail to decode and silently drop out of the list.
  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    id = try c.decode(String.self, forKey: .id)
    ctxWindow = try c.decode(Int.self, forKey: .ctxWindow)
    fileSize = try c.decode(Int64.self, forKey: .fileSize)
    ctxBytesPer1kTokens = try c.decode(Int.self, forKey: .ctxBytesPer1kTokens)
    residentBytes = try c.decode(Int.self, forKey: .residentBytes)
    downloadUrl = try c.decode(URL.self, forKey: .downloadUrl)
    additionalParts = try c.decodeIfPresent([URL].self, forKey: .additionalParts)
    mmprojUrl = try c.decodeIfPresent(URL.self, forKey: .mmprojUrl)
    // Placeholders from before DFlash support stored the sidecar as `mtpUrl`
    // (and an always-false `hasMTPHead`, which is safe to drop -- placeholders
    // come from the deeplink path, which never sets it). The same goes for the
    // always-false `isDecisionModel` that `kind` replaced.
    let legacy = try decoder.container(keyedBy: LegacyCodingKeys.self)
    draftUrl =
      try c.decodeIfPresent(URL.self, forKey: .draftUrl)
      ?? legacy.decodeIfPresent(URL.self, forKey: .mtpUrl)
    scannedDraftHead = try c.decodeIfPresent(DraftHead.self, forKey: .scannedDraftHead)
    scannedMediaInputs = try c.decodeIfPresent(MediaInputs.self, forKey: .scannedMediaInputs)
    kind = try c.decodeIfPresent(ModelKind.self, forKey: .kind) ?? .chat
  }

  /// Keys older app versions wrote that the current shape no longer has.
  private enum LegacyCodingKeys: String, CodingKey {
    case mtpUrl
  }

  /// Builds the stable model id shared by the deeplink and post-install scan
  /// paths: the verbatim `{org}/{repo}:{TAG}`, matching llama-server's `-hf`
  /// shorthand for every org — no lowercasing, no `-GGUF` stripping, no org
  /// dropped. One grammar means every id round-trips through `-hf` and matches
  /// llama-server's own cache-scan naming; row-length concerns are handled by
  /// the display layer (`ModelIdParser`), not the id.
  static func makeId(org: String, repo: String, tag: String) -> String {
    "\(org)/\(repo):\(tag)"
  }

  /// `makeId` for a combined `{org}/{repo}` string, as deeplinks carry it.
  static func makeId(orgSlashRepo: String, tag: String) -> String {
    "\(orgSlashRepo):\(tag)"
  }

  /// The pre-colon portion of this model's id (e.g.
  /// "unsloth/GLM-4.7-Flash-GGUF"). Hints, alerts, and logs show it raw; menu
  /// rows render a parsed view of the id (`ModelIdParser`) — a deterministic
  /// rendering, not a second name, so every surface still derives from the
  /// one id string.
  var idBase: String {
    guard let colonIdx = id.lastIndex(of: ":") else { return id }
    return String(id[..<colonIdx])
  }

  /// Display name — the id base. Kept as a semantic alias so call sites read
  /// as "the model's name" rather than "an id fragment".
  var displayName: String {
    idBase
  }

  /// Brand logo asset name in `Assets.xcassets/ModelLogos`, matched from the
  /// name the row shows (`ModelIdParser`). Nil when it doesn't match a known
  /// brand — the row then falls back to a generic system symbol.
  var brandLogoAsset: String? {
    ModelLogos.asset(matching: ModelIdParser.parse(id).name)
  }

  /// Human-readable total file size for the metadata line.
  var totalSize: String {
    Format.gigabytes(fileSize)
  }

  /// The inputs a projector sidecar adds on top of text.
  struct MediaInputs: Codable, Equatable {
    let image: Bool
    let audio: Bool
  }

  /// Whether the model takes images: what the scan read from the projector on
  /// disk, else -- for a download placeholder -- whether one will be
  /// downloaded (a projector is assumed to be for images until its header can
  /// be read).
  var hasVisionSupport: Bool {
    scannedMediaInputs?.image ?? (mmprojUrl != nil)
  }

  /// Whether the model takes audio (speech, sounds). Only known once the
  /// projector is on disk, so placeholders never claim it.
  var hasAudioInput: Bool {
    scannedMediaInputs?.audio ?? false
  }

  /// The draft head this model runs speculative decoding with, if any, from
  /// either view: a head detected on disk by the cache scan
  /// (`scannedDraftHead`) or a sidecar the deeplink path will download
  /// (`draftUrl`, kind read from its filename). Mirrors `hasVisionSupport` —
  /// one capability question the row can ask without reaching for
  /// `ResolvedPaths`.
  var draftHead: DraftHead? {
    scannedDraftHead ?? draftUrl.flatMap { DraftHead(sidecarPath: $0.lastPathComponent) }
  }

  /// The draft head actually in effect for this model: a draft pinned in
  /// `models.user.ini` when the file owns one -- that's what the server
  /// gets -- else the user's manual pick when set (its file still on disk
  /// and recognizable as a head), else the auto-detected one. Mirrors
  /// `effectiveCtxTier`: the user's choice wins, detection is the fallback.
  ///
  /// A manual pick whose file went missing reads as nil rather than falling
  /// back to detection: generation writes no draft keys in that case (the
  /// model page's Draft row says which), and a chip claiming a head that
  /// isn't drafting would be a lie. The chip's vocabulary is MTP and DFlash
  /// only -- picks that are neither (`ManualDraft`'s `draft-simple`, a
  /// dspark-/eagle3- head the app doesn't label) also read nil, and the
  /// Draft row carries the rest.
  var effectiveDraftHead: DraftHead? {
    // A pinned draft is the file's to own: the row shows the pin read-only,
    // and the chip should name what the server is actually drafting with.
    if let pinned = UserModelOverrides.overriddenValue("spec-draft-model", for: id) {
      return DraftHead(sidecarPath: pinned)
    }
    if let manual = UserSettings.manualDraftPath(for: id) {
      guard FileManager.default.fileExists(atPath: manual) else { return nil }
      return DraftHead(sidecarPath: manual)
    }
    return draftHead
  }

  /// All remote URLs this model needs to download (main + shards + mmproj).
  var allDownloadUrls: [URL] {
    var urls = [downloadUrl]
    if let additional = additionalParts {
      urls.append(contentsOf: additional)
    }
    if let mmproj = mmprojUrl {
      urls.append(mmproj)
    }
    if let draft = draftUrl {
      urls.append(draft)
    }
    return urls
  }

  /// HF cache repo directory name (e.g. "models--unsloth--Qwen3.5-2B-GGUF").
  /// Derived from `downloadUrl` for placeholder rows that came from a deeplink.
  /// Nil for scan-discovered entries (whose `downloadUrl` is `file:///`); those
  /// carry the dir name in `ResolvedPaths.hfRepoDirName` instead.
  var hfRepoDir: String? {
    HFCache.repoDirName(from: downloadUrl)
  }

  /// Sort key — the row's rendering: non-default orgs keep their `org/`
  /// prefix (see `ModelIdParser.Parsed.displayOrg`), so prefixed rows sort by
  /// the org and cluster together, and the list's left edge stays
  /// alphabetical. Default-org models key on the bare name, matching their
  /// bare rendering.
  private var sortKey: String {
    ModelIdParser.parse(id).qualifiedName
  }

  /// Sort order — by displayed name, then by id for stability. Parameter
  /// counts and full-precision rankings are no longer available without a
  /// curated catalog, so id is the tie-breaker.
  static func displayOrder(_ lhs: Model, _ rhs: Model) -> Bool {
    // Keys are compared case-insensitively so differently-cased names
    // (e.g. "gemma-4", "embeddinggemma") sort alongside their capitalized
    // siblings rather than clustering at the end of the list. Ties (same
    // key ignoring case) fall back to the id for a stable order.
    let keyOrder = lhs.sortKey.caseInsensitiveCompare(rhs.sortKey)
    if keyOrder != .orderedSame { return keyOrder == .orderedAscending }
    return lhs.id < rhs.id
  }
}

/// What a model does. The raw value is also its `tags` entry in `models.ini`,
/// which llama-server passes through to `/v1/models` -- the only place there a
/// client can tell a chat model from the others (all read text-in/text-out in
/// the listing's `architecture` modalities).
enum ModelKind: String, Codable {
  case chat
  case decision
  case embedding

  /// The row chip for a model that can't chat; nil for chat models, which are
  /// the default and need no label.
  var chipLabel: String? {
    switch self {
    case .chat: nil
    case .decision: "Decision"
    case .embedding: "Embedding"
    }
  }
}
