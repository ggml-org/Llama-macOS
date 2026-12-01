import Foundation
import os.log

/// Turns a `llama://install?repo=…` deeplink into a concrete file set:
/// a specific GGUF (possibly sharded) and an optional mmproj sidecar, all
/// expressed as HF resolve URLs we can hand to `ModelManager`.
///
/// File-selection priority:
///   1. Explicit `quant` → sibling whose `parseGGUFQuantLabel` matches.
///   2. No quant → mirror llama.cpp's `find_best_model` (try Q4_K_M tag,
///      then Q4_0, else fall back to largest fits-budget). Pre-filters
///      candidates by `memBudget` so a small Mac doesn't get handed a
///      too-big Q4_K_M; final fallback is "largest" rather than llama.cpp's
///      "first listed" (alphabetical) which would systematically pick BF16.
enum HFRepoResolver {

  private static let logger = Logger(subsystem: Logging.subsystem, category: "HFRepoResolver")

  /// Everything needed to start a download for a resolved deeplink.
  struct Resolved {
    /// Stable id from `Model.makeId` — the verbatim `"{org}/{repo}:{TAG}"`.
    /// Matches the id shape `HFCache.buildSideloadedEntry` produces, so
    /// post-install the row keeps the same identity without any handoff.
    let modelId: String
    /// Main GGUF URL (goes into `Model.downloadUrl`).
    let mainUrl: URL
    /// Sharded parts, if any (`-00002-of-NNNNN.gguf`, ...).
    let additionalParts: [URL]
    /// Optional mmproj sidecar.
    let mmprojUrl: URL?
    /// Optional draft-head sidecar (`dflash-….gguf`, else `mtp-….gguf`),
    /// quant-matched to the main.
    let draftUrl: URL?
    /// Size in bytes if the HF API disclosed it (aggregated across main+shards+mmproj).
    /// 0 when the API didn't return per-file sizes. We start the download either way;
    /// `fetchHFDownloadPlan` does HEAD requests that produce real byte counts.
    let approximateBytes: Int64
  }

  /// User-facing errors. All map to `NSAlert` surface text in `DeeplinkHandler`.
  enum ResolveError: LocalizedError {
    case invalidQuant(String)
    case repoNotFound(String)
    case gated(String)
    case networkUnavailable(String)
    case noGgufFiles(String)
    case quantNotFound(repo: String, quant: String)
    case shardMissing(repo: String, shard: String)
    /// Every quant in the repo is over this Mac's memory budget. Carries the
    /// smallest one so the alert can name it.
    case noCompatibleFile(repo: String, smallestQuant: String, smallestBytes: Int64)

    var errorDescription: String? {
      switch self {
      case .invalidQuant(let q):
        return "“\(q)” isn’t a known GGUF quantization label."
      case .repoNotFound(let repo):
        return "Hugging Face returned 404 for \(repo)."
      case .gated(let repo):
        return "\(repo) is gated or private."
      case .networkUnavailable:
        return "Couldn’t reach Hugging Face."
      case .noGgufFiles(let repo):
        return "\(repo) doesn’t contain any GGUF files."
      case .quantNotFound(let repo, let quant):
        return "No \(quant) file found in \(repo)."
      case .shardMissing(let repo, let shard):
        return "Shard \(shard) is missing from \(repo)."
      case .noCompatibleFile(let repo, _, _):
        return "\(repo) is too large for this Mac."
      }
    }

    var recoverySuggestion: String? {
      switch self {
      case .gated:
        return "Open Settings > Advanced and paste a Hugging Face access token that has access to this repo."
      case .networkUnavailable:
        return "Check your internet connection and try again."
      case .noCompatibleFile(_, let quant, let bytes):
        // An explanation, not a next step. This error means no quant in the
        // repo fits, and the download step would refuse any of them, so
        // there's nothing to pick -- sending people to the repo page to choose
        // one only led them to the browser's Download button, which saves to
        // ~/Downloads where the app never looks.
        // Non-breaking space so the alert never wraps between "243.6" and "GB".
        let size = Format.gigabytes(bytes).replacingOccurrences(of: " ", with: "\u{00A0}")
        return
          "Its smallest quant, \(quant) (\(size)), needs more memory than this Mac can give a model."
      default:
        return nil
      }
    }
  }

  /// Resolves against the live HF API. Authenticates with the configured HF
  /// token so gated repos with a valid token succeed.
  static func resolve(
    repo: String,
    quant: String?,
    token: String?
  ) async throws -> Resolved {
    // Up-front validation: a malformed but present quant is a hard reject.
    // Otherwise a tampered link could silently install a different file by
    // falling through to default-quant resolution.
    if let quant, GGUFQuant.parseLabel(quant) == nil {
      throw ResolveError.invalidQuant(quant)
    }

    let siblings = try await fetchSiblings(repo: repo, token: token)
    guard !siblings.isEmpty else {
      throw ResolveError.noGgufFiles(repo)
    }

    let budgetMb = Model.deviceMemoryBudgetMb

    // File selection: pick the main GGUF (plus its canonical quant tag).
    let pick = try selectMain(
      repo: repo, requestedQuant: quant,
      siblings: siblings, budgetMb: budgetMb
    )

    // Expand shards + attach mmproj + attach the quant-matched draft head.
    let shards = try expandShards(main: pick.rfilename, siblings: siblings, repo: repo)
    let mmproj = pickMmproj(main: pick.rfilename, siblings: siblings)
    let draft = pickDraftHead(main: pick.rfilename, siblings: siblings, mainQuant: pick.tag)

    // Aggregate size (main + shards + mmproj + draft), dropping unknown entries.
    var allPicked: [String] = shards  // includes the main shard at index 0
    if let m = mmproj { allPicked.append(m.rfilename) }
    if let d = draft { allPicked.append(d.rfilename) }
    let sizeByPath: [String: Int64] = Dictionary(
      uniqueKeysWithValues: siblings.map { ($0.rfilename, $0.size ?? 0) })
    let approxBytes = allPicked.reduce(Int64(0)) { $0 + (sizeByPath[$1] ?? 0) }

    // Run the repo through the shared id grammar so native (ggml-org) models
    // get the same short id here as in the post-install scan.
    let modelId = Model.makeId(orgSlashRepo: repo, tag: pick.tag)

    let mainUrl = resolveUrl(repo: repo, path: pick.rfilename)
    let extraUrls = shards.dropFirst().map { resolveUrl(repo: repo, path: $0) }
    let mmprojUrl = mmproj.map { resolveUrl(repo: repo, path: $0.rfilename) }
    let draftUrl = draft.map { resolveUrl(repo: repo, path: $0.rfilename) }

    return Resolved(
      modelId: modelId,
      mainUrl: mainUrl,
      additionalParts: Array(extraUrls),
      mmprojUrl: mmprojUrl,
      draftUrl: draftUrl,
      approximateBytes: approxBytes
    )
  }

  // MARK: - HF API

  /// Minimal sibling representation — `rfilename` is repo-relative path
  /// (e.g. `Q4_K_M/model.gguf`), `size` is bytes when the API supplies it.
  struct Sibling: Decodable {
    let rfilename: String
    let size: Int64?
    /// Present for files stored in LFS -- every GGUF is.
    let lfs: LFS?

    struct LFS: Decodable {
      /// The file's content hash -- the name its blob has in the HF cache,
      /// which is what the update check compares installed files against.
      let sha256: String
    }
  }

  private struct ModelInfoResponse: Decodable {
    let siblings: [Sibling]?
  }

  /// Lists a repo's files. Also what the model update check calls, once per
  /// installed repo: the one request carries every file's hash.
  static func fetchSiblings(repo: String, token: String?) async throws -> [Sibling] {
    // `?blobs=true` asks HF to populate `siblings[].size` (and `lfs.sha256`)
    // alongside filenames. Without it, many responses omit sizes and we'd have
    // to HEAD every candidate just to rank them.
    guard let url = URL(string: "https://huggingface.co/api/models/\(repo)?blobs=true") else {
      throw ResolveError.repoNotFound(repo)
    }
    var req = HFRequest.make(url, token: token)
    req.setValue("application/json", forHTTPHeaderField: "Accept")

    let data: Data
    let response: URLResponse
    do {
      (data, response) = try await URLSession.shared.data(for: req)
    } catch {
      logger.error("HF API fetch failed for \(repo): \(error.localizedDescription)")
      throw ResolveError.networkUnavailable(repo)
    }

    guard let http = response as? HTTPURLResponse else {
      throw ResolveError.networkUnavailable(repo)
    }
    switch http.statusCode {
    case 200...299: break
    case 401, 403: throw ResolveError.gated(repo)
    case 404: throw ResolveError.repoNotFound(repo)
    default:
      logger.error("HF API \(http.statusCode) for \(repo)")
      throw ResolveError.networkUnavailable(repo)
    }

    guard let decoded = try? JSONDecoder().decode(ModelInfoResponse.self, from: data),
      let siblings = decoded.siblings
    else {
      return []
    }
    return siblings
  }

  // MARK: - Selection

  /// Outcome of the main-file pick.
  private struct Pick {
    let rfilename: String  // repo-relative path
    let tag: String  // canonical quant tag (goes into the model id)
  }

  private static func selectMain(
    repo: String, requestedQuant: String?,
    siblings: [Sibling], budgetMb: Double
  ) throws -> Pick {
    // Main-weight candidates only, for both selection paths below:
    // - `mtp-…`, `dflash-…` and `mmproj*` sidecars carry a quant label too, so
    //   an explicit `quant=Q8_0`/`quant=F16` request could otherwise match a
    //   sidecar instead of the main weights; imatrix files aren't runnable at
    //   all.
    // - Split-shard continuations (`-00002-of-00003.gguf`, …) parse to the same
    //   quant label as their set, and picking a non-first shard as "main"
    //   breaks the shard expansion downstream (it assumes main == first shard
    //   when building `additionalParts`).
    let allGgufs = siblings.filter { sib in
      guard isGgufCandidate(sib.rfilename),
        !SidecarPicker.isDraftHead(sib.rfilename),
        !SidecarPicker.isMmproj(sib.rfilename)
      else { return false }
      let name = (sib.rfilename as NSString).lastPathComponent
      if name.lowercased().contains("imatrix") { return false }
      return !HFRepoParser.isSplitShard(name) || HFRepoParser.isFirstShard(name)
    }
    guard !allGgufs.isEmpty else { throw ResolveError.noGgufFiles(repo) }

    // 1. Explicit quant: match any sibling whose parsed label == requested.
    // Labels come from the HF grammar first, falling back to the legacy
    // last-dash-segment parser for names outside HF's enum (e.g. ggml-org's
    // bare `Q4_K`, which `parseLabel` can't read at all).
    if let requested = requestedQuant {
      func label(_ sib: Sibling) -> String? {
        GGUFQuant.parseLabel(sib.rfilename)
          ?? HFRepoParser.parseQuant(
            filename: (sib.rfilename as NSString).lastPathComponent)
      }
      var matches = allGgufs.filter { sib in
        guard let label = label(sib) else { return false }
        return GGUFQuant.matches(label, requested)
      }
      // Second pass: compare canonical tags, so a plain `quant=Q4_K_M` request
      // still finds a repo that only ships a prefixed variant (`UD-Q4_K_M`).
      // Exact label matches take priority so a repo carrying both the plain
      // and the prefixed file resolves to the one literally asked for.
      if matches.isEmpty {
        let requestedTag = GGUFQuant.canonicalTag(requested)
        matches = allGgufs.filter { sib in
          guard let label = label(sib) else { return false }
          return GGUFQuant.matches(GGUFQuant.canonicalTag(label), requestedTag)
        }
      }
      guard let picked = largest(matches, siblings: siblings, repo: repo) else {
        throw ResolveError.quantNotFound(repo: repo, quant: requested)
      }
      if matches.count > 1 {
        logger.info(
          "Ambiguous quant \(requested) in \(repo): \(matches.count) matches; picked largest")
      }
      // Tag via the shared derivation (file-derived label first, `requested`
      // only as last resort) — the same chain the post-download sideloaded
      // scan uses, so the resulting `{org}/{repo}:{TAG}` id round-trips
      // exactly (and matches how llama-server names the model at runtime).
      return Pick(
        rfilename: picked.rfilename,
        tag: GGUFQuant.tag(forPath: picked.rfilename, requested: requested))
    }

    // 2. No quant: mirror llama.cpp's `find_best_model`
    // (`common/download.cpp:623`) — try Q4_K_M tag, then Q4_0 tag, else fall
    // back to the largest fits-budget candidate. For sharded quants,
    // compatibility uses the sum of all shard sizes when HF provided per-shard
    // sizes; otherwise we fall back to the first shard's size.
    let compatible = allGgufs.filter {
      Model.estimatedWeightFits(
        bytes: estimatedModelBytes(for: $0, siblings: siblings, repo: repo), budgetMb: budgetMb)
    }

    // Tag preference: try each in order, take the first matching candidate.
    // The boundary `[.-]` mirrors llama.cpp's regex exactly, so e.g.
    // `UD-Q4_K_XL.gguf` doesn't get treated as Q4_K_M.
    let preferred: Sibling? = ["Q4_K_M", "Q4_0"].lazy.compactMap { tag in
      compatible.first { sib in
        sib.rfilename.range(
          of: "\(tag)[.-]",
          options: [.regularExpression, .caseInsensitive]) != nil
      }
    }.first

    // Fallback: largest fits-budget candidate. We deviate from llama.cpp's
    // "first listed" (alphabetical) here — alphabetical fallback systematically
    // picks BF16/F16 over smaller quants in repos that have them, which is
    // exactly the surprise we're trying to avoid.
    guard let best = preferred ?? largest(compatible, siblings: siblings, repo: repo) else {
      // Nothing fits. A file with an unknown size counts as fitting above, so
      // every candidate has a size here; the `?? 0` never applies.
      let sized = allGgufs.map {
        ($0, estimatedModelBytes(for: $0, siblings: siblings, repo: repo) ?? 0)
      }
      let (smallest, bytes) = sized.min { $0.1 < $1.1 }!  // allGgufs is non-empty (guarded above)
      // Prefer the quant tag ("IQ3_S"); a name the parsers can't read
      // falls back to the file name rather than showing "unknown".
      let tag = GGUFQuant.tag(forPath: smallest.rfilename)
      let quant = tag == "unknown" ? (smallest.rfilename as NSString).lastPathComponent : tag
      throw ResolveError.noCompatibleFile(repo: repo, smallestQuant: quant, smallestBytes: bytes)
    }
    return Pick(
      rfilename: best.rfilename,
      tag: GGUFQuant.tag(forPath: best.rfilename))
  }

  /// Picks the largest sibling from a list, ranking sharded variants by the
  /// sum of all shard sizes when available. Ties broken by rfilename for
  /// determinism. Returns nil for empty input.
  private static func largest(
    _ sibs: [Sibling], siblings: [Sibling], repo: String
  ) -> Sibling? {
    sibs.max { a, b in
      let aBytes = estimatedModelBytes(for: a, siblings: siblings, repo: repo) ?? 0
      let bBytes = estimatedModelBytes(for: b, siblings: siblings, repo: repo) ?? 0
      if aBytes != bBytes { return aBytes < bBytes }
      return a.rfilename < b.rfilename
    }
  }

  /// Estimated bytes for a runnable quant. If `main` is the first shard of a
  /// split model and all sibling sizes are known, returns the total across all
  /// shards; otherwise falls back to the main file's size.
  private static func estimatedModelBytes(
    for main: Sibling, siblings: [Sibling], repo: String
  ) -> Int64? {
    guard let shardPaths = try? expandShards(main: main.rfilename, siblings: siblings, repo: repo)
    else { return main.size }
    guard shardPaths.count > 1 else { return main.size }

    let sizeByPath = Dictionary(
      uniqueKeysWithValues: siblings.compactMap { sibling in
        sibling.size.map { (sibling.rfilename, $0) }
      })

    var total: Int64 = 0
    for path in shardPaths {
      guard let size = sizeByPath[path] else { return main.size }
      total += size
    }
    return total
  }

  // MARK: - Shard + mmproj expansion

  /// Returns the ordered list of shard filenames (including the main file) if
  /// `main` is part of a sharded set, else just `[main]`. Throws if any shard
  /// in the `1..M` range is missing.
  private static func expandShards(
    main: String, siblings: [Sibling], repo: String
  ) throws -> [String] {
    // Parse the `-<N>-of-<M>.gguf` tail. Both shard indices are 5-digit zero-
    // padded, same as llama.cpp's sharder.
    let basename = (main as NSString).lastPathComponent
    guard let total = HFRepoParser.shardTotal(basename),
      let stemBeforeShard = HFRepoParser.splitShardBaseName(basename)
    else { return [main] }

    // `main` may be nested in a subdir — preserve the prefix when reconstructing siblings.
    let prefix: String = {
      if let slash = main.lastIndex(of: "/") {
        return String(main[..<main.index(after: slash)])
      }
      return ""
    }()

    // Rebuild each shard name from the stem with a varying index.
    let siblingSet = Set(siblings.map(\.rfilename))
    var shards: [String] = []
    for i in 1...total {
      let idx = String(format: "%05d", i)
      let tot = String(format: "%05d", total)
      let shard = "\(stemBeforeShard)-\(idx)-of-\(tot).gguf"
      let full = prefix + shard
      guard siblingSet.contains(full) else {
        throw ResolveError.shardMissing(repo: repo, shard: shard)
      }
      shards.append(full)
    }
    return shards
  }

  /// Picks the mmproj sidecar among the repo's siblings. Selection policy lives
  /// in `SidecarPicker.mmproj`, shared with the cache scan.
  private static func pickMmproj(main: String, siblings: [Sibling]) -> Sibling? {
    let names = siblings.map(\.rfilename)
    guard let picked = SidecarPicker.mmproj(among: names, mainPath: main) else { return nil }
    return siblings.first { $0.rfilename == picked }
  }

  /// Picks the draft-head sidecar for the chosen main quant. Selection policy
  /// lives in `SidecarPicker.draftHead`, shared with the cache scan.
  private static func pickDraftHead(main: String, siblings: [Sibling], mainQuant: String)
    -> Sibling?
  {
    let names = siblings.map(\.rfilename)
    guard let picked = SidecarPicker.draftHead(among: names, mainPath: main, tag: mainQuant)
    else { return nil }
    return siblings.first { $0.rfilename == picked }
  }

  // MARK: - Helpers

  private static func isGgufCandidate(_ path: String) -> Bool {
    path.lowercased().hasSuffix(".gguf")
  }

  static func resolveUrl(repo: String, path: String) -> URL {
    // Encode each path segment separately so `/` stays a delimiter.
    let encodedPath =
      path
      .split(separator: "/", omittingEmptySubsequences: false)
      .map { $0.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? String($0) }
      .joined(separator: "/")
    return URL(string: "https://huggingface.co/\(repo)/resolve/main/\(encodedPath)")!
  }
}
