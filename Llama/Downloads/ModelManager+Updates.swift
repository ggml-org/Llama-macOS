import Foundation

/// An installed model whose files changed on Hugging Face since it was
/// downloaded -- a re-upload under the same name, typically a fixed chat
/// template or a re-quantization.
struct ModelUpdate {
  /// The installed model as a download: each of its files' resolve URL. What
  /// `ModelManager.downloadModel` gets to run the update.
  let remote: Model
  /// What the update downloads: the changed files whose new content isn't in
  /// the cache already.
  let downloadBytes: Int64
}

/// The model update check: which installed models have files that changed on
/// Hugging Face, and the update that replaces them.
///
/// One `GET /api/models/{repo}?blobs=true` per installed repo returns every
/// file's SHA256, and an installed file's blob is named by its SHA256 -- so a
/// file changed when the two differ. Not the repo's commit: a README edit
/// moves it too, and that's most commits on a GGUF repo.
///
/// An update runs through the normal download path, into the snapshot of the
/// repo's current commit; unchanged files are linked there from their blobs
/// rather than downloaded again. The installed copy keeps serving until the
/// update completes, then its files are removed and the re-scan switches the
/// model over. `models.ini` changes with the paths, and the server unloads a
/// loaded model whose file changed, so its next request loads the new weights.
extension ModelManager {
  /// How often the check repeats while the app runs. Re-uploads are a few a
  /// month on the busiest repos, so daily is plenty.
  private static let updateCheckInterval: TimeInterval = 24 * 60 * 60

  /// Delay before the first check after launch -- at login the network often
  /// isn't up yet, and a failed check would wait a full day for the next.
  private static let firstUpdateCheckDelay: TimeInterval = 60

  /// Schedules the check: shortly after launch, then daily.
  func startUpdateChecks() {
    let timer = Timer(
      fire: Date().addingTimeInterval(Self.firstUpdateCheckDelay),
      interval: Self.updateCheckInterval, repeats: true
    ) { [weak self] _ in
      MainActor.assumeIsolated { self?.checkForUpdates() }
    }
    RunLoop.main.add(timer, forMode: .common)
    updateCheckTimer = timer
  }

  /// Fetches each installed repo's file list and recomputes `updates`. A repo
  /// that fails (offline, gated, removed) keeps its last result, so a blip
  /// doesn't hide an update the menu was already showing.
  func checkForUpdates() {
    let repos = Set(resolvedPaths.values.compactMap(Self.repoId(of:)))
    guard !repos.isEmpty else { return }

    // Inherits the main actor; only the requests run off it.
    Task {
      let token = await HFAuth.token()
      for repo in repos.sorted() {
        // One at a time: it's a background check, and a burst of requests
        // is what trips HF's rate limit.
        guard let siblings = try? await HFRepoResolver.fetchSiblings(repo: repo, token: token)
        else { continue }
        upstreamFiles[repo] = Dictionary(
          siblings.map { ($0.rfilename, $0) }, uniquingKeysWith: { first, _ in first })
      }
      recomputeUpdates()
      logger.info("Model update check: \(self.updates.count) update(s) available")
      NotificationCenter.default.post(name: .LBModelDownloadedListDidChange, object: self)
    }
  }

  /// Compares every installed model's files with the last check's. Runs after
  /// each check and each scan -- an update, a delete or a new install changes
  /// the installed side.
  func recomputeUpdates() {
    var result: [String: ModelUpdate] = [:]
    for model in downloadedModels {
      guard let paths = resolvedPaths[model.id],
        let repo = Self.repoId(of: paths),
        let upstream = upstreamFiles[repo],
        let update = Self.update(for: model, paths: paths, repo: repo, upstream: upstream)
      else { continue }
      result[model.id] = update
    }
    updates = result
  }

  /// The update for one model, nil when none of its files changed.
  ///
  /// Every file the model has installed must still be in the repo under the
  /// same name. Otherwise there's no update to offer: a re-split model's
  /// shards are all new names, and a sidecar missing upstream would leave the
  /// updated model without it (no image input, no drafting).
  private static func update(
    for model: Model, paths: ResolvedPaths, repo: String,
    upstream: [String: HFRepoResolver.Sibling]
  ) -> ModelUpdate? {
    let cacheDir = UserSettings.hfCacheDirectory
    var changed = false
    var downloadBytes: Int64 = 0
    var totalBytes: Int64 = 0
    var urls: [String: URL] = [:]  // installed path → resolve URL

    for path in paths.allPaths {
      guard let relativePath = HFCache.snapshotLocation(of: path)?.relativePath,
        let file = upstream[relativePath],
        let upstreamHash = file.lfs?.sha256,
        // A file that isn't a link to a blob wasn't put there by a download,
        // and has no hash to compare without reading all of it.
        let installedHash = HFCache.blobName(ofSymlink: path)
      else { return nil }

      urls[path] = HFRepoResolver.resolveUrl(repo: repo, path: relativePath)
      totalBytes += file.size ?? 0
      if installedHash != upstreamHash {
        changed = true
        if !HFCache.blobExists(
          cacheDir: cacheDir, repoDir: paths.hfRepoDirName, hash: upstreamHash)
        {
          downloadBytes += file.size ?? 0
        }
      }
    }
    guard changed, let mainUrl = urls[paths.modelFile] else { return nil }

    let remote = Model(
      id: model.id,
      ctxWindow: model.ctxWindow,
      fileSize: totalBytes,
      downloadUrl: mainUrl,
      additionalParts: paths.additionalParts.isEmpty
        ? nil : paths.additionalParts.compactMap { urls[$0] },
      mmprojUrl: paths.mmprojFile.flatMap { urls[$0] },
      draftUrl: paths.draftSidecarFile.flatMap { urls[$0] },
      // Carried over so a paused update's placeholder still knows what the
      // model is, like the installed entry does.
      scannedDraftHead: model.scannedDraftHead,
      scannedMediaInputs: model.scannedMediaInputs,
      kind: model.kind
    )
    return ModelUpdate(remote: remote, downloadBytes: downloadBytes)
  }

  /// Starts the update of an installed model; no-op when it has none.
  func updateModel(_ model: Model) throws {
    guard let update = updates[model.id] else { return }
    try downloadModel(update.remote)
  }

  /// Off the main actor, removes a model's files from every snapshot but
  /// `commit` (see `HFCache.removeOtherSnapshotCopies`), keeping what the other
  /// installed models use; then runs `then` back on it.
  func removeOtherSnapshotCopies(
    of modelId: String, repoDir: String, commit: String, relativePaths: [String],
    then: (@MainActor @Sendable () -> Void)? = nil
  ) {
    let inUse = resolvedPaths.filter { $0.key != modelId }.values.flatMap(\.allPaths)
    let cacheDir = UserSettings.hfCacheDirectory
    Task.detached { [logger = self.logger] in
      do {
        try HFCache.removeOtherSnapshotCopies(
          cacheDir: cacheDir, repoDir: repoDir, relativePaths: relativePaths, commit: commit,
          keeping: inUse)
      } catch {
        logger.error(
          "Failed to remove other copies of \(modelId): \(error.localizedDescription)")
      }
      await then?()
    }
  }

  /// `org/repo` for an installed model's repo dir.
  private static func repoId(of paths: ResolvedPaths) -> String? {
    HFRepoParser.parse(repoDir: paths.hfRepoDirName).map { "\($0.org)/\($0.repo)" }
  }
}
