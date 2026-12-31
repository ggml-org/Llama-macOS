import Foundation

/// A GGUF the cache holds that the model page's Draft/LoRA rows can offer --
/// so picking one is a tap on a detected file, not a trip through folders.
struct CacheCandidate {
  /// Absolute path to the cache's snapshot entry -- a symlink into `blobs`.
  /// Kept as the snapshot path, not the resolved blob: the filename is the
  /// file's identity (draft heads are classified by basename prefix, see
  /// `DraftHead`; the picker titles candidates by it), and `models.ini`
  /// already carries snapshot paths for models today (see
  /// `HFCache.buildSideloadedEntry`). The engine follows the link.
  let path: String
  /// `org/repo` the file lives in, from the cache's repo directory name.
  let repo: String
  let sizeBytes: Int64
}

/// Finds the Draft-head and LoRA candidates in the user's Hugging Face cache.
///
/// The two are found by different signals, each the strongest one that
/// applies. A draft head is a *sidecar*, named by the convention llama.cpp
/// and `SidecarPicker` key on (`dflash-`, `mtp-`, `eagle3-`, `dspark-`
/// prefixes), so names find them without reading a byte. A LoRA adapter
/// follows no naming convention and has to be read: `general.type = adapter`
/// in the GGUF header (`GGUFMetadata.isLoRAAdapter`) is what the converters
/// stamp -- a filename would miss whatever isn't called "lora" and include
/// whatever is.
///
/// Only usable files come back. A candidate must exist on disk (a dangling
/// cache symlink is a failed download, not an option) and have non-zero
/// size; a failed copy never consumes the dedupe key, so a valid twin in
/// another revision is still offered. Anything the engine can't load never
/// enters the picture: drafts are scanned as `.gguf` only, so a safetensors
/// draft repo -- which the engine cannot serve -- is filtered out by the
/// scan itself rather than offered and rejected later.
///
/// When a repo is cached at more than one revision, the one `refs/main`
/// points at wins, then the newest snapshot -- a re-uploaded adapter should
/// be offered as itself, not as the stale copy an alphabetical hash order
/// would pick.
///
/// Cost is bounded and paid on demand: the picker scans once per visit, not
/// per menu build -- rebuilds can fire while the page is up (server state,
/// settings), and re-walking headers each time would freeze the menu
/// mid-tracking. Header reads are memory-mapped (~10ms each), so a realistic
/// cache scans in well under a second. Fail-soft throughout -- an unreadable
/// file is skipped, never fatal; a missing candidate costs a "Choose
/// file…", a crash would cost the menu.
enum DraftLoraScanner {
  /// Draft-head sidecars anywhere in the cache, by filename convention.
  static func draftHeads() -> [CacheCandidate] {
    allGGUFs()
      .filter { SidecarPicker.isDraftHead($0.path) }
      .map { CacheCandidate(path: $0.path, repo: $0.repo, sizeBytes: $0.sizeBytes) }
  }

  /// LoRA adapters in the cache, by GGUF header. Projector sidecars drop out
  /// before the read -- they're never adapters, and a header walk isn't free.
  static func loraAdapters() -> [CacheCandidate] {
    allGGUFs()
      .filter {
        !SidecarPicker.isMmproj($0.path) && GGUFMetadata.read(path: $0.path)?.isLoRAAdapter == true
      }
      .map { CacheCandidate(path: $0.path, repo: $0.repo, sizeBytes: $0.sizeBytes) }
  }

  // MARK: - Scanning

  /// Every usable `.gguf` under the cache's `models--*/snapshots` trees, with
  /// its repo's `org/repo`, in a stable order (repo, then path).
  private static func allGGUFs() -> [(path: String, repo: String, sizeBytes: Int64)] {
    let fm = FileManager.default
    guard let repoDirs = try? fm.contentsOfDirectory(
      at: UserSettings.hfCacheDirectory, includingPropertiesForKeys: nil)
    else { return [] }

    var found: [(path: String, repo: String, sizeBytes: Int64)] = []
    var seenKeys = Set<String>()
    for repoDir in repoDirs.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
      guard let parsed = HFRepoParser.parse(repoDir: repoDir.lastPathComponent) else { continue }
      let repo = "\(parsed.org)/\(parsed.repo)"

      // One entry per repo+filename -- several cached revisions of the same
      // repo would otherwise offer the same name more than once -- and the
      // key is claimed only after the file validates, so a failed copy can't
      // block a valid twin. `validatedFiles` already orders revisions
      // best-first, so the first insert is the one worth keeping.
      for file in validatedFiles(in: repoDir) {
        let key = "\(repo)|\(file.path as NSString).lastPathComponent"
        guard seenKeys.insert(key).inserted else { continue }
        found.append((file.path, repo, file.sizeBytes))
      }
    }
    return found.sorted { ($0.repo, $0.path) < ($1.repo, $1.path) }
  }

  /// The usable GGUFs of one repo's cached snapshots, best revision first:
  /// the commit `refs/main` points at, then the newest snapshot by mtime.
  ///
  /// Snapshots hold symlinks into `blobs`, and the size has to be read
  /// through the link -- `attributesOfItem` reports the symlink's own size
  /// otherwise, the same dance `HFCache` does for its totals. The snapshot
  /// path is what comes back (see `CacheCandidate.path`); the resolved blob
  /// is used only for the existence and size checks, and a dangling link --
  /// a failed download -- drops out here.
  private static func validatedFiles(in repoDir: URL) -> [(path: String, sizeBytes: Int64)] {
    let fm = FileManager.default
    let snapshots = repoDir.appendingPathComponent("snapshots")
    guard let revisions = try? fm.contentsOfDirectory(
      at: snapshots, includingPropertiesForKeys: [.contentModificationDateKey])
    else { return [] }

    // The commit this cache believes is main; nil when `refs/main` is
    // missing or unreadable, in which case recency alone orders them.
    let mainRef = (try? String(
      contentsOf: repoDir.appendingPathComponent("refs/main"), encoding: .utf8))?
      .trimmingCharacters(in: .whitespacesAndNewlines)

    let ordered = revisions.sorted { lhs, rhs in
      let lhsMain = lhs.lastPathComponent == mainRef
      let rhsMain = rhs.lastPathComponent == mainRef
      if lhsMain != rhsMain { return lhsMain }
      let lhsDate = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]))?
        .contentModificationDate ?? .distantPast
      let rhsDate = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]))?
        .contentModificationDate ?? .distantPast
      return lhsDate > rhsDate
    }

    var out: [(path: String, sizeBytes: Int64)] = []
    for revision in ordered {
      guard let enumerator = fm.enumerator(
        at: revision, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
      ) else { continue }
      for case let file as URL in enumerator {
        guard file.pathExtension.lowercased() == "gguf" else { continue }
        let blob = file.resolvingSymlinksInPath().path
        guard fm.fileExists(atPath: blob),
          let size = (try? fm.attributesOfItem(atPath: blob))?[.size] as? Int64,
          size > 0
        else { continue }
        out.append((file.path, size))
      }
    }
    return out
  }
}