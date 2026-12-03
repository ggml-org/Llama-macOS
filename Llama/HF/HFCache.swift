import CryptoKit
import Foundation
import os.log

/// Utility for working with the standard HuggingFace Hub cache layout.
///
/// Layout:
/// ```
/// ~/.cache/huggingface/hub/
/// └── models--{org}--{repo}/
///     ├── blobs/
///     │   └── {sha256}              # actual file, named by content hash
///     ├── refs/
///     │   └── main                  # text file containing commit hash
///     └── snapshots/
///         └── {commit}/
///             └── filename.gguf -> ../../blobs/{sha256}
/// ```
enum HFCache {

  private static let logger = Logger(subsystem: Logging.subsystem, category: "HFCache")

  /// Name of the hidden dir under the HF cache that holds in-progress `.partial`
  /// files. Tied to the app's "llama" identity; `RenameMigration` moves the
  /// pre-rename `.llamabarn-partial` dir here on first launch.
  static let partialRootDirName = ".llama-partial"

  // MARK: - Path Helpers (pure, no I/O)

  /// Parses a HF download URL and returns the repo directory name.
  /// e.g. `https://huggingface.co/unsloth/Qwen3.5-2B-GGUF/resolve/main/file.gguf`
  /// → `"models--unsloth--Qwen3.5-2B-GGUF"`
  static func repoDirName(from url: URL) -> String? {
    // Path components: ["", "unsloth", "Qwen3.5-2B-GGUF", "resolve", "main", "file.gguf"]
    let components = url.pathComponents
    guard components.count >= 4,
      components[3] == "resolve"
    else { return nil }
    let org = components[1]
    let repo = components[2]
    return "models--\(org)--\(repo)"
  }

  /// The `org/name` repo id from a HF download URL, e.g.
  /// `https://huggingface.co/unsloth/Qwen3.5-2B-GGUF/resolve/main/file.gguf`
  /// → `"unsloth/Qwen3.5-2B-GGUF"`. Nil for URLs that don't match the HF
  /// resolve shape.
  static func repoId(from url: URL) -> String? {
    let components = url.pathComponents
    guard components.count >= 4, components[3] == "resolve" else { return nil }
    return "\(components[1])/\(components[2])"
  }

  /// The repo-relative path a HF download URL points at (everything past
  /// `resolve/{branch}/`), preserving subdir structure. e.g.
  /// `https://huggingface.co/org/repo/resolve/main/Q4_K_M/model.gguf`
  /// → `"Q4_K_M/model.gguf"`.
  /// Returns nil for URLs that don't match the HF resolve shape.
  static func repoRelativePath(from url: URL) -> String? {
    // ["", org, repo, "resolve", branch, ...rest]
    let components = url.pathComponents
    guard components.count >= 6,
      components[3] == "resolve"
    else { return nil }
    return components[5...].joined(separator: "/")
  }

  /// Splits a snapshot path (`…/snapshots/{commit}/{relative path}`) into its
  /// commit and the repo-relative path. Nil for a path outside a snapshot.
  static func snapshotLocation(of path: String) -> (commit: String, relativePath: String)? {
    guard let range = path.range(of: "/snapshots/") else { return nil }
    let parts = path[range.upperBound...].split(separator: "/", maxSplits: 1)
    guard parts.count == 2 else { return nil }
    return (String(parts[0]), String(parts[1]))
  }

  /// The blob a snapshot symlink points at, by name -- the file's SHA256 for
  /// every LFS file (GGUFs all are). Nil when `path` isn't a symlink.
  static func blobName(ofSymlink path: String) -> String? {
    guard let dest = try? FileManager.default.destinationOfSymbolicLink(atPath: path) else {
      return nil
    }
    return URL(fileURLWithPath: dest).lastPathComponent
  }

  /// Whether `blobs/{hash}` is on disk -- the content is in the cache, so a
  /// snapshot needing it can link it instead of downloading it.
  static func blobExists(cacheDir: URL, repoDir: String, hash: String) -> Bool {
    FileManager.default.fileExists(
      atPath: cacheDir.appendingPathComponent(repoDir)
        .appendingPathComponent("blobs").appendingPathComponent(hash).path)
  }

  /// Directory that holds in-progress `.partial` files for a model.
  /// Lives under the HF cache so promoting `.partial` → `blobs/<hash>` stays on the
  /// same filesystem (moveItem is atomic).
  static func partialDir(cacheDir: URL, modelId: String) -> URL {
    cacheDir
      .appendingPathComponent(partialRootDirName)
      .appendingPathComponent(modelId)
  }

  /// Path to an in-progress `.partial` file for a single remote file.
  static func partialPath(cacheDir: URL, modelId: String, filename: String) -> URL {
    partialDir(cacheDir: cacheDir, modelId: modelId)
      .appendingPathComponent("\(filename).partial")
  }

  /// Removes the model's partial directory (and any files under it).
  /// Silently ignores missing dirs — used by cancel/delete/cleanup paths.
  static func removePartials(cacheDir: URL, modelId: String) {
    let dir = partialDir(cacheDir: cacheDir, modelId: modelId)
    try? FileManager.default.removeItem(at: dir)

    // A model id has a slash (`org/repo:quant`), so its dir sits inside an org
    // dir that would otherwise be left behind empty. Remove that one level, but
    // only if it's empty -- POSIX `rmdir` refuses a non-empty dir, so this
    // can't take another download's partials with it, even one that creates
    // its dir under the same org between our check and the delete (which
    // `FileManager.removeItem`, being recursive, could).
    let orgDir = dir.deletingLastPathComponent()
    if orgDir.path != cacheDir.appendingPathComponent(partialRootDirName).path {
      rmdir(orgDir.path)
    }
  }

  /// Bytes downloaded so far across a single model's `.partial` files.
  /// Returns 0 if the dir doesn't exist or contains no `.partial` files.
  static func partialBytes(cacheDir: URL, modelId: String) -> Int64 {
    partialProgress(cacheDir: cacheDir, modelId: modelId).done
  }

  /// Bytes downloaded so far (`done`) and the full size of the files being
  /// downloaded (`total`), across a single model's `.partial` files. Both 0
  /// if the dir doesn't exist or contains no `.partial` files.
  ///
  /// `total` is what a paused update fetches -- only the changed files have
  /// partials -- so its row can show it after a relaunch, before the update
  /// check has said what changed. Every file's state, with its size, is saved
  /// before its first byte, so all of an update's files are counted.
  ///
  /// Counts from each file's saved segment state (`PartialState`): a
  /// `.partial` fills at several offsets at once, so its length is no measure.
  /// One without saved state was written front to back by an earlier app
  /// version, so there the length is the count.
  ///
  /// Walks recursively — some HF repos nest GGUFs in per-quant subdirs
  /// (e.g. `Q4_K_M/model.gguf`), and the partial layout mirrors the repo
  /// layout, so partials can live one level deep.
  static func partialProgress(cacheDir: URL, modelId: String) -> (done: Int64, total: Int64) {
    let dir = partialDir(cacheDir: cacheDir, modelId: modelId)
    let fm = FileManager.default
    guard
      let enumerator = fm.enumerator(
        at: dir,
        includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
        options: [.skipsHiddenFiles]
      )
    else { return (0, 0) }

    var done: Int64 = 0
    var total: Int64 = 0
    for case let url as URL in enumerator {
      guard url.pathExtension == "partial" else { continue }
      guard
        let vals = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
        vals.isRegularFile == true
      else { continue }
      if let state = PartialState.load(for: url) {
        done += state.bytesDone
        total += state.size
      } else {
        // An earlier version's partial: its length is what's done, and its
        // full size isn't on disk, so it adds nothing to the total.
        done += Int64(vals.fileSize ?? 0)
      }
    }
    return (done, total)
  }

  /// File name of the per-download placeholder dropped next to a model's
  /// `.partial` files. Hidden (leading dot) and not a `.partial`, so
  /// `partialBytes` ignores it; it rides inside the partial dir so the existing
  /// `removePartials` cleanup disposes of it on completion/cancel.
  static let placeholderFileName = ".model.json"

  /// Path to a download's placeholder file (the serialized `Model`). Written
  /// when a download starts so the app can rebuild the paused row at launch
  /// without a network resolve; see `scanPlaceholders`.
  static func placeholderURL(cacheDir: URL, modelId: String) -> URL {
    partialDir(cacheDir: cacheDir, modelId: modelId)
      .appendingPathComponent(placeholderFileName)
  }

  /// Finds every download placeholder under the partial root — one per
  /// interrupted/paused download from a previous session. Used at launch to
  /// rehydrate paused rows. Returns the placeholder file URLs; the caller
  /// decodes the `Model` (HFCache stays model-agnostic).
  static func scanPlaceholders(cacheDir: URL) -> [URL] {
    let root = cacheDir.appendingPathComponent(partialRootDirName)
    guard
      let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)
    else { return [] }
    var result: [URL] = []
    for case let url as URL in enumerator where url.lastPathComponent == placeholderFileName {
      result.append(url)
    }
    return result
  }

  /// Cleans up `<partialRootDirName>/<id>` subdirs for ids that are already
  /// installed (e.g. a deeplink download that landed but left its partial dir
  /// behind). Interrupted (not-yet-installed) downloads are kept and surfaced
  /// as paused rows at launch via `scanPlaceholders`.
  static func cleanInstalledPartials(cacheDir: URL, installedIds: Set<String>) {
    // Delete by id, not by listing the root: a model id contains a slash, and
    // `appendingPathComponent` treats it as a separator rather than escaping it,
    // so a partial lives at `<root>/<org>/<repo>:<quant>` -- two levels down.
    // Listing the root only ever yields org names, which never match an id.
    // Going through `partialDir` reuses the builder that created the dir, so
    // the two sides can't disagree about the layout.
    for modelId in installedIds {
      removePartials(cacheDir: cacheDir, modelId: modelId)
    }

    // Deleting the id dir can leave its org dir behind empty.
    cleanEmptyDirs(at: cacheDir.appendingPathComponent(partialRootDirName))
  }

  /// Returns true if `filename` (repo-relative) exists in any snapshot commit
  /// of the repo — i.e. the file is already installed in the cache.
  static func snapshotFileExists(cacheDir: URL, repoDir: String, filename: String) -> Bool {
    let snapshotsDir =
      cacheDir
      .appendingPathComponent(repoDir)
      .appendingPathComponent("snapshots")

    guard let commits = try? FileManager.default.contentsOfDirectory(atPath: snapshotsDir.path)
    else { return false }

    return commits.contains { commit in
      let filePath = snapshotsDir.appendingPathComponent(commit).appendingPathComponent(filename)
      return FileManager.default.fileExists(atPath: filePath.path)
    }
  }

  // MARK: - API Calls

  /// Metadata returned by a HEAD request to a HF file URL.
  struct FileMetadata {
    /// Content hash (SHA256) from X-Linked-Etag or ETag header.
    /// Nil if neither header contains a valid SHA256.
    let blobHash: String?
    /// Repo commit hash from the X-Repo-Commit header.
    /// Nil if the header is missing.
    let commitHash: String?
    /// File size in bytes, from X-Linked-Size (sent for LFS and regular files
    /// alike) or a 200's Content-Length. Nil if neither is there.
    let size: Int64?
  }

  /// A download refused because the repo is gated and the request doesn't
  /// have access. HF tags these with `X-Error-Code: GatedRepo`, and its status
  /// tells the two cases apart: 401 when the request wasn't authenticated, 403
  /// when it was but the account isn't on the repo's authorized list.
  ///
  /// Worth its own error because the generic "couldn't reach Hugging Face"
  /// sends the user after the wrong fix -- waiting out a rate limit, or
  /// signing in when they already are -- while the real one is requesting
  /// access on the model's page.
  struct GatedRepoError: LocalizedError {
    /// `org/name`
    let repo: String
    let authenticated: Bool

    var errorDescription: String? {
      // "This model", not the repo id: the alert already names the model, and
      // the id appears once anyway, in the page URL. The URL is in the text
      // because the alert this ends up in has no link.
      let page = "huggingface.co/\(repo)"
      return authenticated
        ? "Your Hugging Face account doesn’t have access to this model yet. Request access on its page, then try again once it’s granted:\n\(page)"
        : "This model is gated. Sign in to Hugging Face in Settings > Advanced, then request access on its page:\n\(page)"
    }
  }

  /// Fetches blob hash, commit hash and size for multiple files via HEAD requests.
  ///
  /// HF serves `X-Linked-Etag` (blob SHA256) and `X-Repo-Commit` (commit hash) in
  /// the response to the resolve URL. We use a same-host redirect delegate to prevent
  /// following redirects to the CDN, which would lose these headers.
  ///
  /// Uses a single URLSession for all requests (sessions are heavyweight).
  ///
  /// Throws `GatedRepoError` if HF refuses a file because the repo is gated;
  /// any other failure just leaves that file out of the result.
  static func fetchFileMetadata(
    for urls: [URL], token: String?
  ) async throws -> [URL: FileMetadata] {
    let delegate = SameHostRedirectDelegate()
    let session = URLSession(configuration: .default, delegate: delegate, delegateQueue: nil)
    defer { session.finishTasksAndInvalidate() }

    var results: [URL: FileMetadata] = [:]

    for url in urls {
      var request = HFRequest.make(url, token: token)
      request.httpMethod = "HEAD"

      guard let (_, response) = try? await session.data(for: request),
        let httpResponse = response as? HTTPURLResponse
      else { continue }

      // Every file of a repo shares its gate, so the first refusal settles it.
      if httpResponse.value(forHTTPHeaderField: "X-Error-Code") == "GatedRepo",
        let repo = repoId(from: url)
      {
        throw GatedRepoError(repo: repo, authenticated: httpResponse.statusCode == 403)
      }

      guard (200...399).contains(httpResponse.statusCode) else { continue }

      // Extract blob hash from X-Linked-Etag (preferred) or ETag (fallback)
      let blobHash: String? = {
        if let etag = httpResponse.value(forHTTPHeaderField: "X-Linked-Etag") {
          return etag.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
        }
        if let etag = httpResponse.value(forHTTPHeaderField: "ETag") {
          let cleaned =
            etag
            .replacingOccurrences(of: "W/", with: "")
            .trimmingCharacters(in: CharacterSet(charactersIn: "\""))
          // Only use if it looks like a SHA256 (64 hex chars)
          if cleaned.count == 64, cleaned.allSatisfy({ $0.isHexDigit }) {
            return cleaned
          }
        }
        return nil
      }()

      let commitHash = httpResponse.value(forHTTPHeaderField: "X-Repo-Commit")
      // An LFS file's response is the redirect to the CDN, whose Content-Length
      // is the redirect body's -- so it only counts on a 200.
      let size =
        httpResponse.value(forHTTPHeaderField: "X-Linked-Size").flatMap { Int64($0) }
        ?? (httpResponse.statusCode == 200
          ? httpResponse.value(forHTTPHeaderField: "Content-Length").flatMap { Int64($0) } : nil)
      results[url] = FileMetadata(blobHash: blobHash, commitHash: commitHash, size: size)
    }

    return results
  }

  // MARK: - File Operations

  /// Writes a downloaded file into the HF cache layout.
  ///
  /// 1. Moves temp file → blobs/{sha256}
  /// 2. Links it into the snapshot (see `linkBlob`)
  static func writeBlobAndLink(
    cacheDir: URL,
    repoDir: String,
    commit: String,
    blobHash: String,
    filename: String,
    from tempFile: URL
  ) throws {
    let fm = FileManager.default

    let blobsDir = cacheDir.appendingPathComponent(repoDir).appendingPathComponent("blobs")
    try fm.createDirectory(at: blobsDir, withIntermediateDirectories: true)

    // Move temp file to blob (atomic within same filesystem).
    // If blob already exists (identical content from concurrent download), just clean up temp.
    let blobDest = blobsDir.appendingPathComponent(blobHash)
    if fm.fileExists(atPath: blobDest.path) {
      try? fm.removeItem(at: tempFile)
    } else {
      try fm.moveItem(at: tempFile, to: blobDest)
    }

    try linkBlob(
      cacheDir: cacheDir, repoDir: repoDir, commit: commit, blobHash: blobHash, filename: filename)

    logger.info("Wrote HF cache: \(repoDir)/blobs/\(blobHash) + snapshot symlink for \(filename)")
  }

  /// Links a blob that's already in the cache into `snapshots/{commit}/`
  /// without downloading it again -- what `llama serve -hf` and
  /// `huggingface_hub` do for a file an earlier download already brought in.
  /// Returns false, linking nothing, when `blobs/{blobHash}` isn't on disk.
  static func linkCachedBlob(
    cacheDir: URL,
    repoDir: String,
    commit: String,
    blobHash: String,
    filename: String
  ) throws -> Bool {
    let blob =
      cacheDir
      .appendingPathComponent(repoDir)
      .appendingPathComponent("blobs")
      .appendingPathComponent(blobHash)
    guard FileManager.default.fileExists(atPath: blob.path) else { return false }

    try linkBlob(
      cacheDir: cacheDir, repoDir: repoDir, commit: commit, blobHash: blobHash, filename: filename)

    logger.info("Linked cached blob \(repoDir)/blobs/\(blobHash) into snapshot for \(filename)")
    return true
  }

  /// 1. Creates symlink snapshots/{commit}/{filename} → ../../blobs/{sha256}
  ///    (replacing whatever is there)
  /// 2. Writes refs/main with the commit hash
  private static func linkBlob(
    cacheDir: URL,
    repoDir: String,
    commit: String,
    blobHash: String,
    filename: String
  ) throws {
    let fm = FileManager.default

    let repoBase = cacheDir.appendingPathComponent(repoDir)
    let snapshotDir = repoBase.appendingPathComponent("snapshots").appendingPathComponent(commit)
    let refsDir = repoBase.appendingPathComponent("refs")

    // Create directories
    try fm.createDirectory(at: snapshotDir, withIntermediateDirectories: true)
    try fm.createDirectory(at: refsDir, withIntermediateDirectories: true)

    // Create symlink: snapshots/{commit}/{filename} → ../../blobs/{sha256}
    // `filename` is repo-relative and may contain a subdir (e.g.
    // `Q4_K_M/model.gguf`). In that case:
    //   - the symlink's parent (`snapshots/{commit}/Q4_K_M/`) has to exist, and
    //   - the relative target needs one extra `..` per extra path component
    //     because we're one directory deeper than the flat case.
    let symlinkPath = snapshotDir.appendingPathComponent(filename)
    try fm.createDirectory(
      at: symlinkPath.deletingLastPathComponent(),
      withIntermediateDirectories: true)
    if fm.fileExists(atPath: symlinkPath.path)
      || (try? fm.destinationOfSymbolicLink(atPath: symlinkPath.path)) != nil
    {
      try? fm.removeItem(at: symlinkPath)
    }
    let depth = filename.split(separator: "/").count - 1  // 0 for flat, 1 for one subdir, etc.
    let relativeTarget = String(repeating: "../", count: 2 + depth) + "blobs/\(blobHash)"
    try fm.createSymbolicLink(atPath: symlinkPath.path, withDestinationPath: relativeTarget)

    // Write refs/main with commit hash
    let refsMainFile = refsDir.appendingPathComponent("main")
    try commit.write(to: refsMainFile, atomically: true, encoding: .utf8)
  }

  /// Lowercase hex of a SHA256 digest -- the form HF names blobs by.
  static func hex(_ digest: SHA256.Digest) -> String {
    digest.map { String(format: "%02x", $0) }.joined()
  }

  /// Feeds the entire contents of `fileURL` into `hasher` in 1 MB chunks.
  /// Used to verify a finished download: its segments land out of order, so
  /// the file can only be hashed once it's all there (~3 GB/s on an M5 Max).
  static func feedHasher(_ hasher: inout SHA256, from fileURL: URL) throws {
    let handle = try FileHandle(forReadingFrom: fileURL)
    defer { try? handle.close() }
    let chunkSize = 1_048_576  // 1 MB
    while autoreleasepool(invoking: {
      let data = handle.readData(ofLength: chunkSize)
      guard !data.isEmpty else { return false }
      hasher.update(data: data)
      return true
    }) {}
  }

  // MARK: - Deletion

  /// Deletes a model's files from the HF cache.
  /// Removes blobs (resolved from symlinks), snapshot symlinks, and cleans up empty dirs.
  ///
  /// Leaves alone anything in `inUse` -- the paths of the other installed
  /// models. Quants of one repo share their mmproj and draft head: the very
  /// same snapshot symlink when installed at one commit, the same blob when
  /// installed at different ones. Deleting one quant mustn't take the other's
  /// sidecars with it -- the scan would then pair the other with nothing, and
  /// it'd lose image input (or drafting) without a word.
  static func deleteModelFiles(
    cacheDir: URL, repoDir: String, paths: [String], keeping inUse: [String]
  ) throws {
    let fm = FileManager.default
    var blobsToDelete: Set<String> = []
    var symlinksToDelete: [String] = []

    let keptPaths = Set(inUse)
    let keptBlobs = Set(inUse.compactMap(blobPath(ofSymlink:)))

    // Collect blob paths by following symlinks
    for path in paths where !keptPaths.contains(path) {
      // Check if it's a symlink and resolve the blob
      if let blob = blobPath(ofSymlink: path) {
        blobsToDelete.insert(blob)
        symlinksToDelete.append(path)
      } else if fm.fileExists(atPath: path) {
        // Direct file (not a symlink) — just delete it
        try fm.removeItem(atPath: path)
      }
    }

    // Delete symlinks first, then blobs
    for symlink in symlinksToDelete {
      try? fm.removeItem(atPath: symlink)
    }
    for blob in blobsToDelete.subtracting(keptBlobs) {
      if fm.fileExists(atPath: blob) {
        try fm.removeItem(atPath: blob)
      }
    }

    // Clean up empty directories
    let repoBase = cacheDir.appendingPathComponent(repoDir)
    cleanEmptyDirs(at: repoBase)
  }

  /// Removes a model's files from every snapshot of its repo except `commit`,
  /// the one it now lives in. After a model update, that's the replaced
  /// version -- which the scan could otherwise keep picking, and which holds
  /// the disk space the update was meant to give back; after a cancelled one,
  /// it's the links the update made in its new snapshot.
  ///
  /// `relativePaths` are the model's files, repo-relative. Their copies in
  /// `commit` are kept, and so is anything in `inUse` (the other installed
  /// models' paths), as for a delete: a sidecar another quant shares stays,
  /// and so does a blob the kept snapshot still links.
  static func removeOtherSnapshotCopies(
    cacheDir: URL, repoDir: String, relativePaths: [String], commit: String,
    keeping inUse: [String]
  ) throws {
    let snapshotsDir = cacheDir.appendingPathComponent(repoDir)
      .appendingPathComponent("snapshots")
    let fm = FileManager.default
    guard let commits = try? fm.contentsOfDirectory(atPath: snapshotsDir.path) else { return }

    let kept = relativePaths.map {
      snapshotsDir.appendingPathComponent(commit).appendingPathComponent($0).path
    }
    var stale: [String] = []
    for other in commits where other != commit {
      for relativePath in relativePaths {
        let path = snapshotsDir.appendingPathComponent(other).appendingPathComponent(relativePath)
          .path
        // `fileExists` follows the link, so a dangling one is caught by the second check.
        if fm.fileExists(atPath: path) || blobName(ofSymlink: path) != nil {
          stale.append(path)
        }
      }
    }
    guard !stale.isEmpty else { return }
    try deleteModelFiles(
      cacheDir: cacheDir, repoDir: repoDir, paths: stale, keeping: inUse + kept)
  }

  /// The absolute path of the blob a snapshot symlink points at, nil when
  /// `path` isn't a symlink. Both sides of `deleteModelFiles`' in-use check go
  /// through here, so the paths they compare are built the same way.
  private static func blobPath(ofSymlink path: String) -> String? {
    guard let dest = try? FileManager.default.destinationOfSymbolicLink(atPath: path) else {
      return nil
    }
    // dest is relative like "../../blobs/{hash}", resolve it
    let symlinkDir = URL(fileURLWithPath: path).deletingLastPathComponent()
    return symlinkDir.appendingPathComponent(dest).standardized.path
  }

  /// Recursively removes empty directories under the given path.
  /// Removes the path itself if it becomes empty.
  private static func cleanEmptyDirs(at url: URL) {
    let fm = FileManager.default
    guard let contents = try? fm.contentsOfDirectory(atPath: url.path) else { return }

    for item in contents {
      let itemUrl = url.appendingPathComponent(item)
      var isDir: ObjCBool = false
      if fm.fileExists(atPath: itemUrl.path, isDirectory: &isDir), isDir.boolValue {
        cleanEmptyDirs(at: itemUrl)
      }
    }

    // Check again after cleaning subdirs
    if let remaining = try? fm.contentsOfDirectory(atPath: url.path), remaining.isEmpty {
      try? fm.removeItem(at: url)
    }
  }

  // MARK: - Discovery

  /// Scans the HF cache for GGUF files and builds a `Model` + `ResolvedPaths`
  /// per discovered file (or shard group).
  ///
  /// For each GGUF, metadata is parsed from the repo directory name and
  /// filename using the same approach as llama.cpp's WebUI model selector.
  /// Split GGUFs (e.g. -00001-of-00003.gguf) are grouped as single entries.
  static func scanForSideloaded(
    cacheDir: URL
  ) -> [(entry: Model, paths: ResolvedPaths)] {
    let fm = FileManager.default
    var results: [(entry: Model, paths: ResolvedPaths)] = []

    guard let repoDirs = try? fm.contentsOfDirectory(atPath: cacheDir.path) else {
      return results
    }

    for repoDir in repoDirs {
      guard repoDir.hasPrefix("models--") else { continue }

      let snapshotsDir =
        cacheDir
        .appendingPathComponent(repoDir)
        .appendingPathComponent("snapshots")

      guard let commits = try? fm.contentsOfDirectory(atPath: snapshotsDir.path) else {
        continue
      }

      // The same model can be in more than one snapshot -- in the middle of
      // an update, it's in the old one and, file by file, the new one. Keep
      // the copy with the most files: a half-updated snapshot (say, the
      // weights without their mmproj yet) then can't win over the complete
      // one, which a first-listed rule left to the order the directory lists
      // in. A shard group only counts once complete (below), so it can't
      // either. Complete in both is the moment the update finishes, before the
      // old copy is removed -- either is right then.
      var found: [String: (entry: Model, paths: ResolvedPaths)] = [:]
      func keep(_ result: (entry: Model, paths: ResolvedPaths)) {
        if let existing = found[result.entry.id],
          existing.paths.allPaths.count >= result.paths.allPaths.count
        {
          return
        }
        found[result.entry.id] = result
      }

      // Check all snapshot commits, not just the first — a repo may have
      // multiple commits with different files.
      for commit in commits {
        let snapshotDir = snapshotsDir.appendingPathComponent(commit)
        // `allFiles` keeps the sidecars the runnable list drops -- the sidecar
        // pickers rank across the whole snapshot, not just one directory.
        let allFiles = allGgufFiles(in: snapshotDir, fm: fm)
        let ggufFiles = allFiles.filter(isRunnableModel)
        guard !ggufFiles.isEmpty else { continue }

        // Group split shards: "model-00001-of-00003.gguf" etc.
        // Key: shard base name → [all shard filenames sorted]
        var shardGroups: [String: [String]] = [:]
        var standaloneFiles: [String] = []

        for filename in ggufFiles {
          if HFRepoParser.isSplitShard(filename) {
            if let baseName = HFRepoParser.splitShardBaseName(filename) {
              shardGroups[baseName, default: []].append(filename)
            }
          } else {
            standaloneFiles.append(filename)
          }
        }

        // Process standalone GGUF files (one entry per file)
        for filename in standaloneFiles {
          if let result = buildSideloadedEntry(
            repoDir: repoDir, filename: filename, shardFiles: nil,
            snapshotDir: snapshotDir, siblings: allFiles, fm: fm
          ) {
            keep(result)
          }
        }

        // Process split shard groups (one entry per group, using first shard)
        for (_, shardFilenames) in shardGroups {
          let sorted = shardFilenames.sorted()
          // Only include complete groups: first shard present AND every shard of
          // the declared `-of-NNNNN` count on disk. Shards are promoted into the
          // snapshot one by one as each finishes downloading, so a mid-download
          // scan can see a partial set — treating that as installed would make
          // the model appear twice (installed + downloading) and lets the
          // partials GC delete the in-flight download's staging files.
          guard let firstShard = sorted.first,
            HFRepoParser.isFirstShard(firstShard),
            sorted.count == HFRepoParser.shardTotal(firstShard)
          else { continue }

          if let result = buildSideloadedEntry(
            repoDir: repoDir, filename: firstShard, shardFiles: sorted,
            snapshotDir: snapshotDir, siblings: allFiles, fm: fm
          ) {
            keep(result)
          }
        }
      }
      results.append(contentsOf: found.values)
    }

    return results
  }

  /// Collects every GGUF in a snapshot dir and one level of subdirs, sidecars
  /// included. Some repos (e.g. unsloth) store sharded quants in per-quant
  /// subdirs like Q4_K_M/model-00001-of-00003.gguf. Returned paths are relative
  /// to `snapshotDir` (e.g. "file.gguf" or "Q4_K_M/file.gguf").
  private static func allGgufFiles(in snapshotDir: URL, fm: FileManager) -> [String] {
    guard let topFiles = try? fm.contentsOfDirectory(atPath: snapshotDir.path) else {
      return []
    }

    var allFiles: [String] = []
    for item in topFiles {
      let itemPath = snapshotDir.appendingPathComponent(item).path
      var isDir: ObjCBool = false
      if fm.fileExists(atPath: itemPath, isDirectory: &isDir), isDir.boolValue {
        if let subFiles = try? fm.contentsOfDirectory(atPath: itemPath) {
          for subFile in subFiles {
            allFiles.append("\(item)/\(subFile)")
          }
        }
      } else {
        allFiles.append(item)
      }
    }

    return allFiles.filter { $0.lowercased().hasSuffix(".gguf") }
  }

  /// True for a GGUF that can stand on its own as a model entry.
  ///
  /// Skips mmproj (vision projection) and every speculative draft head -- none
  /// is a runnable model on its own. A draft head parses to the same quant tag
  /// as the main weights it ships beside, so leaving one in here doesn't just
  /// add a bogus entry: it collides on `{org}/{repo}:{TAG}` and the dedupe
  /// downstream can keep the sidecar and drop the real model.
  private static func isRunnableModel(_ relativePath: String) -> Bool {
    !SidecarPicker.isMmproj(relativePath) && !SidecarPicker.isDraftHead(relativePath)
  }

  /// Builds a `Model` + `ResolvedPaths` from a discovered GGUF file.
  ///
  /// Quant tags come from `GGUFQuant.tag(forPath:)` — the same derivation the
  /// deeplink resolver uses, so deeplink-originated installs and
  /// scan-discovered installs agree on `{org}/{repo}:{TAG}` and round-trip.
  private static func buildSideloadedEntry(
    repoDir: String,
    filename: String,
    shardFiles: [String]?,
    snapshotDir: URL,
    siblings: [String],
    fm: FileManager
  ) -> (entry: Model, paths: ResolvedPaths)? {
    // Org and repo from the repo dir name
    guard let parsed = HFRepoParser.parse(repoDir: repoDir) else { return nil }

    // Derive the quant tag. This is load-bearing for identity: the deeplink
    // resolver builds `{org}/{repo}:{TAG}` through the same function, and
    // `updateDownloadedModels` cleans up pending rows by id match — a
    // diverging derivation here means pending entries never get reaped.
    let quant = GGUFQuant.tag(forPath: filename)

    // Locate the vision projector (`mmproj*.gguf`) sidecar, if the repo ships
    // one. Vision models can't do image input without it, and this scan path is
    // the sole source of `resolvedPaths` for `models.ini` — so if we don't
    // attach it here, the `mmproj =` line never gets written and vision
    // silently fails even though the sidecar is on disk.
    let mmprojFile = SidecarPicker.mmproj(among: siblings, mainPath: filename)
      .map { snapshotDir.appendingPathComponent($0).path }

    // Calculate file size (sum all shards if split, plus the mmproj sidecar so
    // it matches `Model.fileSize`'s contract: main + shards + mmproj).
    var filePaths: [String]
    if let shardFiles {
      filePaths = shardFiles.map { snapshotDir.appendingPathComponent($0).path }
    } else {
      filePaths = [snapshotDir.appendingPathComponent(filename).path]
    }
    if let mmprojFile {
      filePaths.append(mmprojFile)
    }

    // Resolve symlinks before reading attributes — HF cache stores symlinks in
    // snapshot dirs pointing to blobs, and attributesOfItem returns the symlink
    // size (not the target file size) for symlinks.
    let totalFileSize: Int64 = filePaths.reduce(0) { sum, path in
      let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
      return sum + fm.fileSize(atPath: resolved)
    }

    // Generate the stable ID via the shared grammar: the verbatim
    // "{org}/{repo}:{QUANT}", matching llama-server's `-hf` shorthand so power
    // users can switch b/w llama-server and Llama w/o changing model IDs in
    // their code.
    let modelId = Model.makeId(org: parsed.org, repo: parsed.repo, tag: quant)

    // The model's native context window, read from the GGUF header (metadata
    // lives in the first shard, which `filename` points at for split models).
    // This drives which tiers the picker offers -- without it every model was
    // capped at 128k regardless of what it natively supports.
    //
    // The two nil cases mean different things. A header we couldn't parse falls
    // back to 128k, matching the prior fixed behavior -- misreading a file must
    // never hide a model. But a header that parsed cleanly and simply has no
    // `<arch>.context_length` is a GGUF llama.cpp can't run: the key is required
    // for every arch it supports, so its absence marks a non-LLM sharing the
    // cache (speech-to-text models dropped there by other apps, say). Those get
    // skipped -- we can't serve them, and their memory estimates are nonsense.
    let mainFilePath = snapshotDir.appendingPathComponent(filename).path
    // Parsed once and asked everything below (nil = header unparseable).
    let metadata = GGUFMetadata.read(path: mainFilePath)

    let ctxWindow: Int
    if let metadata {
      guard let length = metadata.contextLength else { return nil }  // not an LLM
      ctxWindow = length
    } else {
      ctxWindow = 131_072  // header unparseable -- fall back
    }

    // A sidecar draft head shipped beside the main weights, if any -- DFlash
    // before MTP, quant-matched to the main (see `SidecarPicker.draftHead`).
    // Present takes precedence over an embedded head. An install from before
    // DFlash support has only the MTP sidecar on disk and keeps drafting
    // with it; this picks up a DFlash sidecar as soon as one lands.
    let draftSidecar = SidecarPicker.draftHead(among: siblings, mainPath: filename, tag: quant)
      .map { snapshotDir.appendingPathComponent($0).path }

    // Embedded-head detection reads the GGUF metadata (the ground truth --
    // unsloth's MTP builds carry no filename marker at all), falling back to
    // the filename heuristic only when the header can't be parsed. This must
    // stay conservative: wrongly emitting `spec-type = draft-mtp` for a
    // headless model makes llama-server fail to load it entirely.
    let hasEmbeddedHead =
      metadata?.hasEmbeddedMTPHead
      ?? fileHasMTPHead(URL(fileURLWithPath: filename).lastPathComponent)

    // Decision and embedding models don't chat -- they answer `/v1/systemone`
    // and `/v1/embeddings`. The menu hides chat actions for them, and
    // `models.ini` tags them apart and turns embeddings on (see
    // `ModelManager.generatedModelSections`).
    // An unparseable header reads as a chat model -- the behavior every model
    // had before kinds existed.
    let kind = metadata?.kind ?? .chat
    // Models llama.cpp takes in one batch per input (see
    // `ResolvedPaths.batchesWholeInput`): embedding models, and the decision
    // types it scores from the embeddings output in a single pass.
    let batchesWholeInput =
      kind == .embedding
      || (kind == .decision
        && ["laya", "clef", "lfm2-d1-omni"].contains(metadata?.decisionType))

    let entry = Model(
      id: modelId,
      ctxWindow: ctxWindow,
      fileSize: totalFileSize,
      // ctxBytesPer1kTokens stays 0 until the async MemProfile probe runs.
      downloadUrl: URL(string: "file:///")!,
      // Either shape counts for the row's chip; `ResolvedPaths` below keeps
      // them apart because they produce different `models.ini` lines.
      scannedDraftHead: draftSidecar.flatMap { DraftHead(sidecarPath: $0) }
        ?? (hasEmbeddedHead ? .mtp : nil),
      // What the projector takes -- images, audio or both -- for the row's
      // markers. When its header can't be read, assume images: the common
      // case, and how a projector was read before its header was checked.
      scannedMediaInputs: mmprojFile.map {
        GGUFMetadata.read(path: $0)?.projectorInputs ?? Model.MediaInputs(image: true, audio: false)
      },
      kind: kind
    )

    // Build resolved paths
    let additionalParts: [String]
    if let shardFiles, shardFiles.count > 1 {
      // Additional shards = everything except the first shard
      additionalParts = shardFiles.dropFirst().map {
        snapshotDir.appendingPathComponent($0).path
      }
    } else {
      additionalParts = []
    }

    let paths = ResolvedPaths(
      modelFile: mainFilePath,
      additionalParts: additionalParts,
      mmprojFile: mmprojFile,
      usesMTP: draftSidecar == nil && hasEmbeddedHead,
      draftSidecarFile: draftSidecar,
      batchesWholeInput: batchesWholeInput,
      hfRepoDirName: repoDir
    )

    return (entry: entry, paths: paths)
  }

  /// Filename fallback for embedded-MTP detection, used only when the GGUF
  /// header can't be parsed (see `GGUFMetadata.hasEmbeddedMTPHead`). Some
  /// builds tag themselves with an `mtp` token delimited by the usual filename
  /// separators -- e.g. `Qwen3.6-27B-Q4_K_M-mtp.gguf` or
  /// `Qwen3.6-27B-MTP-Q8_0.gguf`. We match the delimited token (not a bare
  /// substring) so an unrelated name can't trip it. There's no separate sidecar
  /// to download: the head rides inside the main file.
  private static func fileHasMTPHead(_ fileBaseName: String) -> Bool {
    fileBaseName.range(
      of: #"(^|[-_.])mtp([-_.]|$)"#,
      options: [.regularExpression, .caseInsensitive]) != nil
  }

}

// MARK: - Same-Host Redirect Delegate

/// URLSession delegate that blocks cross-host redirects.
/// HF redirects file URLs to a CDN for the actual download. The CDN response
/// won't have HF-specific headers (X-Linked-Etag, X-Repo-Commit). By blocking
/// the redirect, the HEAD request returns HF's 302 response with those headers intact.
private class SameHostRedirectDelegate: NSObject, URLSessionTaskDelegate {
  func urlSession(
    _ session: URLSession,
    task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest,
    completionHandler: @escaping (URLRequest?) -> Void
  ) {
    // Allow same-host redirects (e.g., HTTP → HTTPS), block cross-host (HF → CDN)
    if task.originalRequest?.url?.host == request.url?.host {
      completionHandler(request)
    } else {
      completionHandler(nil)
    }
  }
}
