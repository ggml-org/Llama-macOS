import Foundation
import Network
import Sentry
import os.log

/// Represents the current status of a model
enum ModelStatus: Equatable {
  case available
  case downloading(Progress)
  /// A `.partial` file exists on disk but no transfer is active.
  /// `bytesOnDisk` is the sum of the model's `.partial` file sizes;
  /// `totalBytes` is the resolved-from-HF full size on the `Model` entry.
  case paused(bytesOnDisk: Int64, totalBytes: Int64)
  case installed
}

/// Manages the high-level state of available and downloaded models.
@MainActor
class ModelManager: NSObject, URLSessionDataDelegate {
  static let shared = ModelManager()

  var downloadedModels: [Model] = []

  /// Resolved file paths for each downloaded model, keyed by model ID.
  /// Populated during refreshDownloadedModels(). Used for models.ini generation,
  /// deletion, and determining which files need downloading.
  var resolvedPaths: [String: ResolvedPaths] = [:]

  /// Returns a sorted list of all models that are either installed, currently
  /// downloading, or paused (have a leftover `.partial` dir from a previous
  /// session). This is the primary list shown in the "Installed" section of
  /// the menu.
  ///
  /// An installed model that's being updated is in more than one of the three
  /// lists, and gets one row: the installed one, which shows the update's
  /// transfer (see `status(for:)`).
  var managedModels: [Model] {
    let installedIds = Set(downloadedModels.map(\.id))
    let downloading = downloadingModels.filter { !installedIds.contains($0.id) }
    let paused = pausedModels.filter {
      !installedIds.contains($0.id) && activeDownloads[$0.id] == nil
    }
    return (downloadedModels + downloading + paused).sorted(by: Model.displayOrder(_:_:))
  }

  var downloadingModels: [Model] {
    activeDownloads.values.map { $0.model }
  }

  /// Entries with on-disk `.partial` bytes but no in-flight transfer.
  /// `apply(_:)` excludes ids that are actively downloading at refresh time.
  /// An installed id here is a paused update.
  var pausedModels: [Model] {
    pausedDownloads.values.map(\.model)
  }

  var activeDownloads: [String: ActiveDownload] = [:]

  /// Model id → paused-download state (bytes on disk + the `Model` the row
  /// will render from). Sources: `pauseModelDownload` (manually paused this
  /// session) and the internal failure paths (transient failures that
  /// exhausted retries). Carrying the entry here means paused deeplinks
  /// survive teardown without a separate placeholder registry.
  /// Rehydrated across restarts from the on-disk `.model.json` placeholder each
  /// download writes (see `persistPlaceholder` / `HFCache.scanPlaceholders`), so
  /// an interrupted download reappears as a paused row rather than vanishing.
  var pausedDownloads: [String: PausedDownload] = [:]

  /// In-flight segment requests and the writers they stream into. Accessed from
  /// both the URLSession delegate queue (nonisolated) and the main actor; the
  /// table serializes all access.
  nonisolated let writerTable = WriterTable()

  // Retry policy. The per-segment attempt counters live on each `ActiveDownload`
  // entry, so they're dropped automatically with the entry on teardown.
  let maxRetryAttempts = 3
  let baseRetryDelay: TimeInterval = 2.0  // Doubles each attempt: 2s, 4s, 8s

  // Connectivity gating. The backoff timer alone can't recover from a wake-from-sleep:
  // wifi reassociation after wake takes longer than the 2s/4s/8s budget, so a blind
  // timer burns all three attempts during the window where no path exists and fails
  // the download outright. Instead we watch the network path — when a transient error
  // lands while offline we don't consume an attempt; we park the download as a paused
  // row and auto-resume it once the path is restored.
  private let pathMonitor = NWPathMonitor()
  /// Latest network-path status from `pathMonitor`. Optimistically `true` until the
  /// monitor delivers its first update, so a download started before then isn't
  /// wrongly treated as offline.
  var isNetworkAvailable = true

  /// One session per segment slot: segment `i` of every file goes through
  /// `sessions[i % count]`. Within a session, URLSession multiplexes every
  /// request to a host over one HTTP/2 connection, and one connection is the
  /// bottleneck -- measured on a GitHub macOS runner, 8 ranges in one session
  /// ran no faster than 1 (~50 MB/s), while 8 sessions reached ~370 MB/s.
  private var sessions: [URLSession] = []
  let logger = Logger(subsystem: Logging.subsystem, category: "ModelManager")

  /// Minimum interval between progress notifications, to prevent excessive UI
  /// refreshes. The per-download timestamp lives on the `ActiveDownload` entry.
  let notificationThrottleInterval: TimeInterval = 0.1

  /// Each installed repo's files on Hugging Face, by repo-relative path, as
  /// the last update check fetched them. Keyed by `org/repo`.
  var upstreamFiles: [String: [String: HFRepoResolver.Sibling]] = [:]

  /// Installed models whose files changed on Hugging Face, by model id --
  /// derived from `upstreamFiles` and the installed files on every scan and
  /// check (see `ModelManager+Updates`).
  var updates: [String: ModelUpdate] = [:]

  /// Repeats the update check while the app runs.
  var updateCheckTimer: Timer?

  override init() {
    super.init()

    // URLSession delegate callbacks run on a background queue to avoid blocking the main thread
    // during file operations. The callbacks are self-contained — each writer carries the context
    // it needs (model, cache dir, plan) — so they never hop back to the main actor synchronously;
    // they only fire-and-forget `DispatchQueue.main.async` for UI/state updates. Shared writer
    // state lives in `writerTable`, which serializes access on its own queue.
    //
    // Serial, as URLSession asks of a delegate queue: a task's callbacks then
    // arrive in order, which segment writes rely on -- each chunk lands at the
    // offset its predecessors advanced to. All the pool's sessions share it.
    let queue = OperationQueue()
    queue.qualityOfService = .userInitiated
    queue.maxConcurrentOperationCount = 1

    let config = URLSessionConfiguration.default
    config.timeoutIntervalForRequest = 120  // Temporary network stalls
    config.timeoutIntervalForResource = 60 * 60 * 24  // 24 hours for large files

    sessions = (0..<PartialState.maxSegments).map { _ in
      URLSession(configuration: config, delegate: self, delegateQueue: queue)
    }

    // Watch the network path so connectivity-paused downloads can auto-resume when
    // the path is restored (e.g. after wake-from-sleep, once wifi reassociates).
    pathMonitor.pathUpdateHandler = { [weak self] path in
      let satisfied = path.status == .satisfied
      DispatchQueue.main.async {
        self?.handlePathUpdate(satisfied: satisfied)
      }
    }
    pathMonitor.start(queue: DispatchQueue.global(qos: .utility))
  }

  /// Reacts to a network-path change. On the offline→online edge, resumes any
  /// downloads we parked for connectivity (`resumeOnReconnect`). Ignores every
  /// other transition (staying online, going offline, interface swaps) so we
  /// only ever kick resumes off a genuine restoration.
  private func handlePathUpdate(satisfied: Bool) {
    let wasAvailable = isNetworkAvailable
    isNetworkAvailable = satisfied
    guard satisfied, !wasAvailable else { return }

    // downloadModel mutates pausedDownloads, so iterate a snapshot.
    let toResume = pausedDownloads.values.filter(\.resumeOnReconnect)
    guard !toResume.isEmpty else { return }

    logger.info(
      "Network path restored; resuming \(toResume.count) connectivity-paused download(s)")
    for paused in toResume {
      do {
        try downloadModel(paused.model)
      } catch {
        // downloadModel consumed the paused entry (flag included) before
        // throwing, so the model won't retry until the user resumes it by hand.
        logger.error(
          "Auto-resume failed for \(paused.model.displayName): \(error.localizedDescription)")
      }
    }
  }

  /// Downloads all required files for a model.
  /// Fetches HF metadata (commit hash, blob hashes) first, then starts URLSession tasks.
  func downloadModel(_ model: Model) throws {
    // Prevent duplicate downloads if user clicks download multiple times or if called from multiple code paths.
    // Without this check, we'd start redundant URLSession tasks, waste bandwidth, and corrupt download state.
    if activeDownloads[model.id] != nil {
      logger.info("Download already in progress for model: \(model.displayName)")
      return
    }

    // A paused update's row is the installed model, whose files are local --
    // the paused entry has the one to download, with each file's remote URL.
    let model = pausedDownloads[model.id]?.model ?? model

    // An installed model downloading again is an update: its files changed on
    // Hugging Face (see `ModelManager+Updates`).
    let isUpdate = resolvedPaths[model.id] != nil

    // Transition paused → downloading. Bytes-on-disk are already in the `.partial`
    // file, so no need to hold them in pausedDownloads once the transfer is live.
    // We do keep the byte count around to pre-seed the placeholder Progress below —
    // without it, the row flashes 0% while HF metadata is being fetched (before
    // writers open and `refreshProgress` can re-derive the real figure).
    // Consuming the entry also consumes its `resumeOnReconnect` flag — starting
    // (or resuming) supersedes any connectivity-park state; if the download fails
    // offline again the transient path parks it anew.
    let resumedBytes = pausedDownloads.removeValue(forKey: model.id)?.bytesOnDisk ?? 0

    // A fresh download skips the files the cache already has (`filesRequired`).
    // An update assumes none: once the plan says what each file is now,
    // `linkCachedFiles` links every one whose content is on disk -- all the
    // unchanged ones -- and hands back the rest to download.
    let filesToDownload: [URL]
    if isUpdate {
      try validateDiskSpace(for: model, remainingBytes: updates[model.id]?.downloadBytes ?? 0)
      filesToDownload = []
    } else {
      filesToDownload = try prepareDownload(for: model)
      guard !filesToDownload.isEmpty else { return }
    }

    logger.info("Starting download for model: \(model.displayName)")

    // Persist a placeholder so an interrupted download (app quit/crash/update
    // mid-transfer) reappears as a paused row on next launch instead of
    // silently vanishing. The `.partial` bytes already survive; this just keeps
    // the `Model` needed to render and resume the row without a network resolve.
    persistPlaceholder(for: model)

    // Add placeholder entry immediately so the model appears as "downloading"
    // in the UI before the async HF metadata fetch completes. Seed completedUnitCount
    // from the resumed bytes so the first refresh shows the correct percentage; the
    // value matches what `ActiveDownload.refreshProgress` will compute once writers open
    // (completedFilesBytes=0 + activeBytes=existing partial bytes), so there's no jump.
    let modelId = model.id
    // An update's total is only the files it fetches, not the model's.
    let totalUnitCount = max(
      isUpdate
        ? max(updates[modelId]?.downloadBytes ?? 0, resumedBytes)
        : remainingBytesRequired(for: model),
      1)
    let progress = Progress(totalUnitCount: totalUnitCount)
    progress.completedUnitCount = min(resumedBytes, totalUnitCount)
    activeDownloads[modelId] = ActiveDownload(model: model, progress: progress)
    postDownloadsDidChange()

    // Fetch HF metadata before starting download tasks.
    // HF cache is the only download destination; if metadata fetch fails, we abort —
    // there's no legacy flat fallback anymore.
    Task {
      let plan: HFDownloadPlan?
      // Set when HF refused the files as gated -- the one failure here with a
      // specific fix, so it gets its own message instead of the generic one.
      var gatedError: HFCache.GatedRepoError?
      do {
        plan = try await self.fetchHFDownloadPlan(for: model)
      } catch {
        plan = nil
        gatedError = error as? HFCache.GatedRepoError
      }
      await MainActor.run {
        // A cancelled or replaced download no longer owns this metadata result.
        guard self.activeDownloads[modelId]?.progress === progress else { return }
        guard let plan else {
          self.failDownload(
            model: model,
            reason: gatedError?.errorDescription
              ?? "Couldn't reach Hugging Face to start the download. This is usually a temporary rate limit or outage — try again in a few minutes, or sign in to Hugging Face in Settings to lift the limit."
          )
          return
        }
        self.activeDownloads[modelId]?.plan = plan
        self.logger.info("HF download plan ready for \(model.displayName): \(plan.repoDir)")
        let unlinked = self.linkCachedFiles(for: model, plan: plan, downloading: filesToDownload)
        let files = filesToDownload + unlinked
        // An update whose changed files are all in the cache already (another
        // quant's update brought in the mmproj they share) has nothing to fetch.
        guard !files.isEmpty else {
          self.completeDownload(model: model, plan: plan)
          return
        }
        self.startDownloadTasks(model: model, files: files)
      }
    }
  }

  /// Writes the model's placeholder JSON into its partial dir so the paused row
  /// can be rebuilt at launch. Best-effort: a failure only means the download
  /// won't reappear after a restart (re-clicking still resumes), so it's logged,
  /// not surfaced. The placeholder dies with the partial dir on completion/cancel.
  private func persistPlaceholder(for model: Model) {
    let url = HFCache.placeholderURL(cacheDir: UserSettings.hfCacheDirectory, modelId: model.id)
    do {
      try FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      try JSONEncoder().encode(model).write(to: url, options: .atomic)
    } catch {
      logger.error(
        "Failed to write download placeholder for \(model.displayName): \(error.localizedDescription)"
      )
    }
  }

  /// Starts the downloads of the given files.
  /// Each file streams into a `.partial` file under `<hf-cache>/.llama-partial/<modelId>/`,
  /// split into segments fetched in parallel by range requests; segments with
  /// bytes on disk from an earlier attempt resume where they left off.
  private func startDownloadTasks(model: Model, files: [URL]) {
    let modelId = model.id
    // Reuse the placeholder entry `downloadModel` registered — it already carries
    // the plan and the resumed-bytes-seeded progress, so the row never flashes
    // back to 0% while the tasks spin up.
    guard let download = activeDownloads[modelId], let plan = download.plan else {
      logger.error("Missing HF download plan when starting tasks for \(model.displayName)")
      tearDownActiveDownload(modelId: modelId, outcome: .pause(resumeOnReconnect: false))
      return
    }
    let cacheDir = UserSettings.hfCacheDirectory

    // Open every `.partial` writer off the main actor (file I/O), then hop back
    // here to register them and start their segments. The `Task` inherits the
    // main actor, so the body resumes on it after each `await`.
    Task {
      var writers: [PartialWriter] = []
      do {
        for fileUrl in files {
          writers.append(
            try await openPartialWriter(model: model, cacheDir: cacheDir, url: fileUrl, plan: plan))
        }
      } catch {
        // Couldn't open one of the partials — abort the whole model
        // download and close any handles we did open so we don't leak them.
        for writer in writers { writer.closeHandle() }
        guard activeDownloads[modelId]?.progress === download.progress else { return }
        failDownload(
          model: model,
          reason: "Couldn't open staging file: \(error.localizedDescription)")
        return
      }

      // A restart of the same model has new writers and must not adopt these.
      guard activeDownloads[modelId]?.progress === download.progress else {
        for writer in writers { writer.closeHandle() }
        return
      }
      // Register every writer before starting any: a file that's already
      // complete goes straight to verification, and the download counts as
      // done when the last registered writer is promoted.
      for writer in writers { activeDownloads[modelId]?.writers[writer.url] = writer }
      for writer in writers { startSegments(of: writer) }
      refreshProgress(modelId: modelId)
      postDownloadsDidChange()
    }
  }

  /// Starts a request for each of the file's unfinished segments -- or, for a
  /// resumed file that has all its bytes already, goes straight to verification.
  private func startSegments(of writer: PartialWriter) {
    let pending = writerTable.sync { _ in
      writer.state.segments.indices.filter { !writer.state.segments[$0].isDone }
    }
    if pending.isEmpty {
      finalizeIfComplete(writer)
    } else {
      for index in pending { startSegment(index, of: writer) }
    }
  }

  /// Registers a range request for one segment with the transfer machinery and
  /// starts it. No-op if the download was cancelled or paused in the meantime
  /// (e.g. while a retry waited out its backoff). Main-actor only.
  func startSegment(_ index: Int, of writer: PartialWriter) {
    let modelId = writer.modelId
    guard activeDownloads[modelId]?.writers[writer.url] === writer else { return }

    let segment = writerTable.sync { _ in writer.state.segments[index] }
    // A retry of a segment whose bytes all arrived before its connection
    // dropped: nothing to fetch, but it may have been the file's last.
    guard !segment.isDone else {
      finalizeIfComplete(writer)
      return
    }

    // Sync, so it can't refresh: every path here first awaits `HFAuth.token()`
    // (the plan fetch, `restartSegment`), which leaves the stored token fresh.
    var request = HFRequest.make(writer.url, token: HFAuth.currentToken)
    request.setValue("bytes=\(segment.offset)-\(segment.end - 1)", forHTTPHeaderField: "Range")
    if segment.written > 0 {
      logger.info(
        "Resuming \(writer.filename) segment \(index) from byte \(segment.offset)")
    }
    let task = sessions[index % sessions.count].dataTask(with: request)
    task.taskDescription = modelId
    writerTable.sync {
      $0[ObjectIdentifier(task)] = SegmentTask(task: task, writer: writer, index: index)
    }
    activeDownloads[modelId]?.addTask(task)
    task.resume()
  }

  /// Opens (or creates) the `.partial` file for a remote URL along with its
  /// segment state. `nonisolated async` so the file I/O runs off the main actor.
  nonisolated func openPartialWriter(
    model: Model, cacheDir: URL, url: URL, plan: HFDownloadPlan
  ) async throws -> PartialWriter {
    let modelId = model.id
    // `filename` is repo-relative (e.g. `Q4_K_M/model.gguf`), not just a basename,
    // so `writeBlobAndLink` places the snapshot symlink at the correct nested
    // path. Entries whose download URL already points at a flat filename fall
    // through to `lastPathComponent`, same value as before — no behavior change.
    let filename = HFCache.repoRelativePath(from: url) ?? url.lastPathComponent
    let partialURL = HFCache.partialPath(cacheDir: cacheDir, modelId: modelId, filename: filename)
    let dir = partialURL.deletingLastPathComponent()
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

    // The plan fetch fails without every file's size, so this always passes.
    guard let size = plan.fileSizes[url] else { throw URLError(.cannotParseResponse) }

    let fm = FileManager.default
    let exists = fm.fileExists(atPath: partialURL.path)
    let saved = exists ? PartialState.load(for: partialURL) : nil
    let state: PartialState
    if let saved, saved.size == size {
      state = saved
    } else {
      // No state to resume from. A `.partial` without saved state was written
      // front to back by an earlier app version, so its bytes are the file's
      // first ones -- keep them. Anything else starts over: no `.partial`, one
      // larger than the file, or saved state for another size (the file
      // changed upstream since).
      let legacy = exists && saved == nil ? fm.fileSize(atPath: partialURL.path) : 0
      let prefix = legacy <= size ? legacy : 0
      if prefix == 0 {
        fm.createFile(atPath: partialURL.path, contents: nil)  // creates or truncates
      }
      state = PartialState(size: size, prefix: prefix)
    }
    // Saved before the first byte is written, so a `.partial` without saved
    // state can only be an earlier app version's -- the case above relies on it.
    try state.save(for: partialURL)

    let handle = try FileHandle(forWritingTo: partialURL)

    return PartialWriter(
      model: model, cacheDir: cacheDir, plan: plan,
      url: url, filename: filename, partialURL: partialURL,
      handle: handle, state: state,
      expectedBlobHash: plan.blobHashes[url]
    )
  }

  /// Fetches HF file metadata (commit hash, blob hashes, sizes) for a model via HEAD requests.
  /// Each HEAD request returns X-Repo-Commit, X-Linked-Etag and X-Linked-Size, so one request
  /// per file gives us everything we need. Returns nil on failure (caller aborts download),
  /// or throws `HFCache.GatedRepoError` when the repo is gated and we lack access.
  private nonisolated func fetchHFDownloadPlan(for model: Model) async throws -> HFDownloadPlan? {
    guard let repoDir = HFCache.repoDirName(from: model.downloadUrl) else { return nil }

    let token = await HFAuth.token()

    let allMetadata = try await HFCache.fetchFileMetadata(
      for: model.allDownloadUrls, token: token)
    guard !allMetadata.isEmpty else { return nil }

    // All files in a repo share the same commit hash — take the first one we get
    let commit = allMetadata.values.compactMap(\.commitHash).first
    guard let commit else { return nil }

    // Collect blob hashes (some may be nil if header was missing)
    let blobHashes = allMetadata.compactMapValues(\.blobHash)

    // Sizes, though, are required: a file is split into segments by its size.
    // A file missing one had its HEAD fail (HF sends X-Linked-Size for every
    // file), so the download fails as for any metadata the HEADs didn't get.
    let fileSizes = allMetadata.compactMapValues(\.size)
    guard model.allDownloadUrls.allSatisfy({ fileSizes[$0] != nil }) else { return nil }

    return HFDownloadPlan(
      repoDir: repoDir, commit: commit, blobHashes: blobHashes, fileSizes: fileSizes)
  }

  /// Gets the current status of a model.
  /// A download comes before installed: an installed model being updated
  /// shows the update's transfer, as any downloading row does.
  func status(for model: Model) -> ModelStatus {
    let isInstalled = hasInstalledFiles(model)
    if let download = activeDownloads[model.id] {
      return .downloading(download.progress)
    }
    if let paused = pausedDownloads[model.id] {
      // A paused update counts only the files it fetches: their sizes are
      // saved beside its partials, so this holds after a relaunch too, before
      // the update check has run. (Its estimate is the fallback for a pause
      // before the first file's state was written.)
      let total =
        isInstalled
        ? (paused.totalBytes > 0
          ? paused.totalBytes : (updates[model.id]?.downloadBytes ?? paused.model.fileSize))
        : model.fileSize
      return .paused(bytesOnDisk: paused.bytesOnDisk, totalBytes: total)
    }
    if isInstalled {
      return .installed
    }
    return .available
  }

  /// Whether the model is on disk and runnable -- true for an installed model
  /// in the middle of an update too, unlike `status(for:) == .installed`,
  /// which reports `.downloading` / `.paused` while an update is in flight.
  func hasInstalledFiles(_ model: Model) -> Bool {
    downloadedModels.contains(where: { $0.id == model.id })
  }

  /// Whether an installed model is downloading or has paused an update: its
  /// files are on disk and in use while new ones are fetched (see
  /// `ModelManager+Updates`).
  func isUpdating(_ model: Model) -> Bool {
    hasInstalledFiles(model)
      && (activeDownloads[model.id] != nil || pausedDownloads[model.id] != nil)
  }

  /// Whether an in-flight download has all its bytes and is verifying them
  /// (see `ActiveDownload.isVerifying`).
  func isVerifying(_ model: Model) -> Bool {
    activeDownloads[model.id]?.isVerifying ?? false
  }

  /// Current transfer rate for an in-flight download, in bytes/sec.
  /// Nil when the model isn't actively downloading or the rate window hasn't
  /// filled yet (see `ActiveDownload.bytesPerSecond`).
  func downloadRate(for model: Model) -> Int64? {
    activeDownloads[model.id]?.bytesPerSecond
  }

  /// Safely deletes a downloaded model and its associated files.
  func deleteDownloadedModel(_ model: Model) {
    cancelModelDownload(model)

    // If the model being deleted is the active one, the server restart triggered
    // below (via reload() once models.ini changes) drops it; status polling then
    // reconciles modelStatuses, dropping it from the derived activeModelIds.

    let paths = resolvedPaths[model.id]

    // Optimistically update state immediately for responsive UI
    downloadedModels.removeAll { $0.id == model.id }
    resolvedPaths.removeValue(forKey: model.id)
    // The deleted model's manual draft/LoRA picks go with it -- they key on
    // the id, and a reinstall would otherwise silently revive them (the
    // files may still be there, which makes the revival live). Silent: the
    // `syncServer()` below already regenerates and syncs.
    UserSettings.prunePicks(forDeletedModel: model.id)
    // Files the other installed models use, which deletion has to leave alone
    // (see `deleteModelFiles`). Read here, while `resolvedPaths` is on hand.
    let inUse = resolvedPaths.values.flatMap(\.allPaths)
    syncServer()
    NotificationCenter.default.post(name: .LBModelDownloadedListDidChange, object: self)

    // Move file deletion to background queue to avoid blocking main thread
    let modelId = model.id
    let cacheDir = UserSettings.hfCacheDirectory
    Task.detached { [weak self] in
      do {
        // Clean up any lingering partial files for this model.
        HFCache.removePartials(cacheDir: cacheDir, modelId: modelId)

        if let paths {
          try HFCache.deleteModelFiles(
            cacheDir: cacheDir,
            repoDir: paths.hfRepoDirName,
            paths: paths.allPaths,
            keeping: inUse
          )
        }
      } catch {
        // If deletion failed, restore the model in the list
        guard let self else { return }
        await MainActor.run {
          self.restoreDeletedModel(model, error: error)
        }
      }
    }
  }

  private func restoreDeletedModel(_ model: Model, error: Error) {
    downloadedModels.append(model)
    downloadedModels.sort(by: Model.displayOrder(_:_:))
    // Re-scan to rebuild resolvedPaths
    refreshDownloadedModels()
    logger.error("Failed to delete model: \(error.localizedDescription)")
  }

  /// Regenerates `models.ini` and restarts the server only when the content
  /// actually changed — the single "model list changed, tell the server" path.
  func syncServer() {
    if updateModelsFile() {
      LlamaServer.shared.syncModelList()
    }
  }

  /// Updates the `models.ini` file required for using llama-server in Router Mode.
  /// Returns true if the file was changed, false if content was identical.
  @discardableResult
  func updateModelsFile() -> Bool {
    let content = generateModelsFileContent()
    let destinationURL = UserSettings.appSupportDir.appendingPathComponent("models.ini")

    // Skip write if content is identical
    if let existingData = try? Data(contentsOf: destinationURL),
      let existingContent = String(data: existingData, encoding: .utf8),
      existingContent == content
    {
      return false
    }

    do {
      try content.write(to: destinationURL, atomically: true, encoding: .utf8)
      logger.info("Updated models.ini at \(destinationURL.path)")
      return true
    } catch {
      logger.error("Failed to write models.ini: \(error)")
      return false
    }
  }

  private func generateModelsFileContent() -> String {
    // User overrides are layered on top of everything the scan produces, so the
    // generated values below are only ever defaults. See `UserModelOverrides`.
    UserModelOverrides.reload()
    let merged = ModelAliases.removeConflicts(
      from: UserModelOverrides.apply(
        to: generatedModelSections(), overrides: UserModelOverrides.current))
    return UserModelOverrides.generatedFileHeader + merged.map { $0.serialized() }.joined()
  }

  /// The app's own view of `models.ini`, derived purely from the cache scan and
  /// memory profiling -- before any user overrides are applied.
  private func generatedModelSections() -> [UserModelOverrides.Section] {
    var sections: [UserModelOverrides.Section] = []

    // Enable larger batch size for better performance on high-memory devices (>=32 GB RAM)
    let useLargeBatch = Double(SystemMemory.memoryMb) / 1024.0 >= 32.0

    for model in downloadedModels {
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
      // draft head (Qwen3.6/3.8 etc.) or carry one the user picked on the
      // model page. The manual pick wins over auto-detection (the same
      // precedence the row's chip reads, `Model.effectiveDraftHead`);
      // `models.user.ini` still overrides both, merged downstream in
      // `generateModelsFileContent`.
      //
      // A manual draft whose file has since disappeared writes no draft keys
      // at all rather than silently drafting with the detected head: the
      // model page flags the pick as missing, and a substitution the user
      // can't see is worse than none.
      //
      // The manual keys are chat-only, and yield to the user file wholesale:
      // the page's Draft row -- the only UI that shows or clears a pick --
      // renders for chat models the app can serve, and a companion key
      // merged beside a pinned one can mismatch (a dflash `spec-type` over
      // a pinned eagle3 head) with the pick hidden behind the row's
      // read-only state.
      let manualDraft = UserSettings.manualDraftPath(for: model.id)
      if let manualDraft, model.kind == .chat,
        !UserModelOverrides.draftSpecPinned(for: model.id)
      {
        if FileManager.default.fileExists(atPath: manualDraft) {
          // Sidecar-style heads (dflash-/mtp-/dspark-/eagle3- prefixes) keep
          // their kind's spec-type; MTP and DFlash also keep the draft depth
          // the app recommends (`ManualDraft`). Anything else is a plain
          // draft model at the engine's default depth.
          section.set("spec-type", ManualDraft.specType(forPath: manualDraft))
          section.set("spec-draft-model", manualDraft)
          if let nMax = ManualDraft.draftNMax(forPath: manualDraft) {
            section.set("spec-draft-n-max", "\(nMax)")
          }
        }
      } else if manualDraft == nil, let draftKind = model.draftHead {
        // Auto-detected: two shapes -- a separate sidecar (`dflash-….gguf`
        // or `mtp-….gguf`, passed as the draft model), or an MTP head
        // embedded in the main weights (reused via its own MTP context, no
        // draft file). Sidecar wins when both look present. Each kind gets
        // its own draft depth (`DraftHead.draftNMax`).
        section.set("spec-type", draftKind.specType)
        if let sidecar = paths.draftSidecarFile {
          section.set("spec-draft-model", sidecar)
        }
        section.set("spec-draft-n-max", "\(draftKind.draftNMax)")
      }

      // A LoRA adapter attached on the model page. The engine loads several
      // per model as one comma-separated `--lora`, so this key can grow to a
      // list without changing its name; one adapter at a time for now. Like
      // the draft above, a missing file writes nothing -- the page flags it
      // -- and it's chat-only, matching the row that shows it: a pick made
      // while a placeholder still reads as chat must not outlive the scan
      // that resolves it to embedding/decision, when no row is left to see
      // or clear it.
      if model.kind == .chat, let lora = UserSettings.loraPath(for: model.id),
        FileManager.default.fileExists(atPath: lora)
      {
        section.set("lora", lora)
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

  /// Active mem-profile enrichment task. Cancelled on refresh to avoid stale updates.
  private var memProfileTask: Task<Void, Never>?

  // A slower scan must not overwrite the results of a newer refresh.
  private var scanGeneration = 0

  /// Everything one cache scan produces, ready to be applied to state.
  private struct ScanResult {
    var models: [Model]
    var resolvedPaths: [String: ResolvedPaths]
    var needsProfile: [(id: String, path: String)]
    var paused: [(model: Model, bytesOnDisk: Int64, totalBytes: Int64)]
  }

  /// The scan itself: pure disk work, no state touched, so it can run on the
  /// main actor at launch or off it for every later refresh.
  nonisolated private static func scan(cacheDir hfCacheDir: URL) -> ScanResult {
    let discovered = HFCache.scanForSideloaded(cacheDir: hfCacheDir)

    // Apply cached mem-profile when available; queue the rest for async probing.
    var resolvedPaths: [String: ResolvedPaths] = [:]
    var models: [Model] = []
    var needsProfile: [(id: String, path: String)] = []
    for (entry, paths) in discovered {
      var entry = entry
      if let cached = MemProfileCache.get(modelId: entry.id) {
        entry.ctxBytesPer1kTokens = cached.ctxBytesPer1kTokens
        entry.residentBytes = cached.residentBytes
      } else {
        needsProfile.append((id: entry.id, path: paths.modelFile))
      }
      resolvedPaths[entry.id] = paths
      models.append(entry)
    }

    // Rehydrate paused rows for downloads interrupted in a previous session:
    // decode each on-disk placeholder back into a `Model` and pair it with its
    // current bytes-on-disk. No network resolve needed — the placeholder
    // carries the full `Model`.
    let pausedEntries = HFCache.scanPlaceholders(cacheDir: hfCacheDir).compactMap {
      url -> (model: Model, bytesOnDisk: Int64, totalBytes: Int64)? in
      guard let data = try? Data(contentsOf: url),
        let model = try? JSONDecoder().decode(Model.self, from: data)
      else { return nil }
      let progress = HFCache.partialProgress(cacheDir: hfCacheDir, modelId: model.id)
      return (model, progress.done, progress.total)
    }

    return ScanResult(
      models: models, resolvedPaths: resolvedPaths, needsProfile: needsProfile,
      paused: pausedEntries)
  }

  /// Scans the HF cache for installed models. Every model is treated as a
  /// sideloaded discovery — metadata comes from the repo dir + filename.
  func refreshDownloadedModels() {
    scanGeneration += 1
    if applySimulatedModelsIfEnabled() { return }

    let generation = scanGeneration
    let hfCacheDir = UserSettings.hfCacheDirectory

    // Move directory reading to background queue to avoid blocking main thread
    Task.detached { [weak self] in
      let result = Self.scan(cacheDir: hfCacheDir)
      guard let self else { return }
      await MainActor.run {
        guard generation == self.scanGeneration else { return }
        self.apply(result)
      }
    }
  }

  /// Scans on the calling (main) thread and applies the result before
  /// returning, so `models.ini` is on disk by the time this call ends.
  ///
  /// Launch uses this rather than the async refresh above. `llama serve` reads
  /// `models.ini` exactly once, at start, so it has to be current *before* the
  /// server is spawned -- otherwise the session runs on the previous launch's
  /// config, which is how an edit to `models.user.ini` used to need two
  /// restarts to take effect. Sequencing that with an async scan means the
  /// launch has to wait on it, and a menu-bar app with nothing on screen gets
  /// suspended mid-launch: measured, the server sat unstarted for 24s after the
  /// scan had already landed. Blocking is what keeps the process running, and
  /// the ordering falls out of plain statement order.
  ///
  /// Costs roughly a second of launch on a large cache -- the menu bar icon
  /// appears that much later. Worth it for a server that starts on the config
  /// the user actually has.
  ///
  /// Sentry's app-hang tracking is paused meanwhile: a slow disk or a Mac short
  /// on memory can take the scan past the 2s hang threshold, and since the
  /// block is intentional, those reports would only use up the error quota.
  func scanNow() {
    SentrySDK.pauseAppHangTracking()
    defer { SentrySDK.resumeAppHangTracking() }

    scanGeneration += 1
    if applySimulatedModelsIfEnabled() { return }
    let cacheDir = UserSettings.hfCacheDirectory
    var result = Self.scan(cacheDir: cacheDir)

    // No download can start during this main-actor cleanup. Background scans
    // cannot safely delete partials using an earlier snapshot of active downloads.
    let finishedIds = Set(result.models.map(\.id)).subtracting(activeDownloads.keys).filter {
      HFCache.partialBytes(cacheDir: cacheDir, modelId: $0) == 0
    }
    HFCache.cleanInstalledPartials(cacheDir: cacheDir, installedIds: finishedIds)
    result.paused.removeAll { finishedIds.contains($0.model.id) }
    apply(result)
  }

  /// DEBUG fixture: replaces the real cache scan with a large, realistic list so
  /// the long-list UI can be worked on without downloading any weights. Skips
  /// mem-profiling, models.ini, and the server reload entirely. Returns true
  /// when it took over.
  private func applySimulatedModelsIfEnabled() -> Bool {
    #if DEBUG
      if SimulatedModels.isEnabled {
        downloadedModels = SimulatedModels.all.sorted(by: Model.displayOrder(_:_:))
        resolvedPaths = [:]
        NotificationCenter.default.post(name: .LBModelDownloadedListDidChange, object: self)
        return true
      }
    #endif
    return false
  }

  /// Folds a finished scan into state: model list, paused rows, `models.ini`,
  /// and the async mem-profile probes for anything without a cached profile.
  private func apply(_ result: ScanResult) {
    downloadedModels = result.models.sorted(by: Model.displayOrder(_:_:))
    resolvedPaths = result.resolvedPaths
    // Drop paused entries that are actively downloading, then fold in the
    // rehydrated on-disk placeholders. The merge is idempotent: a download
    // paused this session has both an in-memory entry and a placeholder
    // carrying the same `Model`, and an active download's id is excluded below.
    // Installed ids stay: those are paused updates. Completion removes its
    // partials; startup cleanup handles leftovers from an earlier session.
    let excluded = Set(activeDownloads.keys)
    pausedDownloads = pausedDownloads.filter { !excluded.contains($0.key) }
    for entry in result.paused where !excluded.contains(entry.model.id) {
      // Preserve an existing entry's resumeOnReconnect flag — placeholders know
      // nothing about connectivity, and clobbering the flag here would stop a
      // connectivity-parked download from auto-resuming when a refresh lands
      // mid-outage.
      pausedDownloads[entry.model.id] = PausedDownload(
        model: entry.model, bytesOnDisk: entry.bytesOnDisk, totalBytes: entry.totalBytes,
        resumeOnReconnect: pausedDownloads[entry.model.id]?.resumeOnReconnect ?? false)
    }

    // Only reload server if models.ini actually changed
    syncServer()

    // The installed files may have changed under the last check's results.
    recomputeUpdates()

    NotificationCenter.default.post(name: .LBModelDownloadedListDidChange, object: self)

    // Kick off async mem-profile probing for models without cached results
    if !result.needsProfile.isEmpty {
      enrichWithMemProfiles(result.needsProfile)
    }
  }

  /// Probes sideloaded models that don't have a cached MemProfile.
  /// Updates each model's ctxBytesPer1kTokens as results come in, refreshing the UI.
  /// Runs sequentially (one model at a time) to avoid GPU contention.
  private func enrichWithMemProfiles(_ models: [(id: String, path: String)]) {
    // Cancel any previous enrichment task (e.g. from a previous refresh).
    // The withTaskCancellationHandler in MemProfileRunner.run() ensures the
    // subprocess is terminated when the task is cancelled.
    memProfileTask?.cancel()

    let cachedLlamaPath = LlamaInstallManager.shared.currentPath
    memProfileTask = Task.detached { [weak self] in
      guard let llamaPath = cachedLlamaPath ?? LlamaBinaries.resolve()?.path else {
        return
      }
      for (modelId, modelPath) in models {
        guard !Task.isCancelled else { return }

        let profile = await MemProfileRunner.run(modelPath: modelPath, llamaPath: llamaPath)
        guard !Task.isCancelled else { return }

        // On failure, use a sentinel (-1) in memory so the UI drops out of
        // "estimating..." for this session — but don't persist it. A transient
        // failure (e.g. a broken-build window after a llama.cpp update where
        // llama fit-params can't dyld-link) would otherwise stick across
        // launches and never re-probe. Cost of not persisting: a few seconds
        // of "estimating..." next launch for genuinely unprobable models.
        let resolved = profile ?? MemProfile(ctxBytesPer1kTokens: -1)

        // Only cache successful probes to disk.
        if profile != nil {
          MemProfileCache.set(resolved, for: modelId)
        }

        // Update the in-memory model entry and refresh the UI
        guard let mgr = self else { return }
        await MainActor.run {
          if let idx = mgr.downloadedModels.firstIndex(where: { $0.id == modelId }) {
            mgr.downloadedModels[idx].ctxBytesPer1kTokens = resolved.ctxBytesPer1kTokens
            mgr.downloadedModels[idx].residentBytes = resolved.residentBytes
          }

          // Regenerate models.ini now that we have accurate memory info
          mgr.syncServer()

          NotificationCenter.default.post(name: .LBModelDownloadedListDidChange, object: mgr)
        }
      }
    }
  }

  /// Discards an ongoing or paused download — removes `.partial` files, clears
  /// bookkeeping. A subsequent start begins from byte zero.
  func cancelModelDownload(_ model: Model) {
    let wasUpdate =
      (activeDownloads[model.id] != nil || pausedDownloads[model.id] != nil)
      && resolvedPaths[model.id] != nil
    tearDownActiveDownload(modelId: model.id, outcome: .discard)
    // A cancelled update leaves the links it made in its new snapshot; the
    // model stays where the scan found it.
    if wasUpdate, let paths = resolvedPaths[model.id],
      let commit = HFCache.snapshotLocation(of: paths.modelFile)?.commit
    {
      removeOtherSnapshotCopies(
        of: model.id, repoDir: paths.hfRepoDirName, commit: commit,
        relativePaths: paths.allPaths.compactMap { HFCache.snapshotLocation(of: $0)?.relativePath })
    }
  }

  /// Stops an in-flight download but keeps the `.partial` bytes on disk so the user
  /// can resume it later. The model reappears in the Installed section as paused.
  func pauseModelDownload(_ model: Model) {
    guard activeDownloads[model.id] != nil else { return }
    tearDownActiveDownload(modelId: model.id, outcome: .pause(resumeOnReconnect: false))
  }

  // MARK: - Helpers

  /// Cancels every in-flight URLSession task for a model and closes its writers.
  /// Does NOT delete partial files — that's a separate decision (user cancel vs. failure).
  private func cancelTasks(for modelId: String) {
    guard let download = activeDownloads[modelId] else { return }
    for task in download.tasks.values {
      task.cancel()
    }
    let stopped = writerTable.sync { entries -> [PartialWriter] in
      for key in download.tasks.keys {
        entries.removeValue(forKey: key)
      }
      // Save each file's state as it stands, so a resume picks up from here
      // rather than from the last periodic save. A file being verified was
      // saved when verification began, and is closed there -- and when it
      // failed verification, its bytes and state are gone, and saving would
      // bring the state back.
      let writers = download.writers.values.filter { !$0.isFinalizing }
      for writer in writers { writer.saveState() }
      return writers
    }
    // Close the files off the main actor: closing can block for seconds, which
    // froze the UI on pause. Nothing writes through these handles any more
    // (their entries are gone), and a resume opens its own, so it doesn't
    // matter if one stays open a little longer.
    Task.detached(priority: .userInitiated) {
      for writer in stopped { writer.closeHandle() }
    }
  }

  /// What to do with the on-disk `.partial` bytes when tearing down an active download.
  enum TeardownOutcome {
    /// User asked to throw the download away — remove partials, drop any paused state.
    case discard
    /// Stop the transfer but keep partials so the model shows up as paused.
    /// Used by the user "pause" action and by internal failure paths — if the failure
    /// cleanup already deleted the file (401/403/404, hash mismatch, too-small), the
    /// paused entry is skipped and the row simply disappears.
    /// `resumeOnReconnect` marks a connectivity-forced pause: the paused row
    /// auto-resumes on the next offline→online path edge.
    case pause(resumeOnReconnect: Bool)
  }

  /// Stops every in-flight URLSession task for a model, clears in-memory bookkeeping,
  /// and either surfaces the leftover bytes as a paused row or discards them.
  /// The single teardown path means cancel, pause, and internal failure all behave
  /// identically except for what happens to the `.partial` files.
  func tearDownActiveDownload(modelId: String, outcome: TeardownOutcome) {
    let model = activeDownloads[modelId]?.model

    if activeDownloads[modelId] != nil {
      cancelTasks(for: modelId)
      // Removing the entry also drops its retry counters and notification
      // throttle state — they live on the ActiveDownload.
      activeDownloads.removeValue(forKey: modelId)
    }

    switch outcome {
    case .discard:
      pausedDownloads.removeValue(forKey: modelId)
      HFCache.removePartials(cacheDir: UserSettings.hfCacheDirectory, modelId: modelId)
    case .pause(let resumeOnReconnect):
      let progress = HFCache.partialProgress(
        cacheDir: UserSettings.hfCacheDirectory, modelId: modelId)
      if progress.done > 0, let model {
        pausedDownloads[modelId] = PausedDownload(
          model: model, bytesOnDisk: progress.done, totalBytes: progress.total,
          resumeOnReconnect: resumeOnReconnect)
      } else {
        // Failure path already wiped the partials (e.g. 404, hash mismatch) — nothing
        // to resume, so don't leave a ghost entry in pausedDownloads. Remove the
        // partial dir too: the hash-mismatch path deletes only the failed file, and
        // the placeholder left beside it would bring the row back, at 0 bytes, on
        // the next cache scan.
        pausedDownloads.removeValue(forKey: modelId)
        HFCache.removePartials(cacheDir: UserSettings.hfCacheDirectory, modelId: modelId)
      }
    }

    // Every teardown changes the Installed section shape AND progress state.
    // Posting here keeps the three callers (cancel / pause / internal failure)
    // from having to remember to fire the right notifications.
    NotificationCenter.default.post(name: .LBModelDownloadsDidChange, object: self)
    NotificationCenter.default.post(name: .LBModelDownloadedListDidChange, object: self)
  }

  /// Single failure-reporting path: tears down the download (keeping partials so
  /// the row resurfaces as paused where possible) and surfaces the failure alert.
  /// Used both by start-time failures here and by the transfer engine's
  /// delegate-queue failure handler (via a main-actor hop).
  func failDownload(model: Model, reason: String) {
    logger.error("Model download failed (\(reason)) for model: \(model.displayName)")
    tearDownActiveDownload(modelId: model.id, outcome: .pause(resumeOnReconnect: false))
    ModalPresentation.showAlert(
      style: .warning,
      title: "Download Failed",
      body: "Could not download \(model.displayName).\n\n\(reason)",
      activate: true)
  }

  /// Recomputes the aggregate progress for a model from its per-file writer state.
  /// Safe to call from the main actor at any time.
  func refreshProgress(modelId: String) {
    guard var download = activeDownloads[modelId] else { return }
    let writers = Array(download.writers.values)
    // Read without the table's lock: it's held through every disk write, and
    // this runs on the main actor at 10 Hz (see `PartialWriter.bytesDone`).
    let done = writers.reduce(0) { $0 + $1.bytesDone }
    let size = writers.reduce(0) { $0 + $1.size }
    download.isVerifying = !writers.isEmpty && done == size
    download.refreshProgress(activeBytes: done, expectedActiveBytes: size)
    activeDownloads[modelId] = download
  }

  private func prepareDownload(for model: Model) throws -> [URL] {
    let filesToDownload = filesRequired(for: model)
    guard !filesToDownload.isEmpty else { return [] }

    try validateCompatibility(for: model)

    let remainingBytes = remainingBytesRequired(for: model)
    try validateDiskSpace(for: model, remainingBytes: remainingBytes)

    return filesToDownload
  }

  /// Determines which files need downloading for the given model.
  private func filesRequired(for model: Model) -> [URL] {
    if resolvedPaths[model.id] != nil { return [] }

    var files: [URL] = []
    if !hfFileExists(model: model, url: model.downloadUrl) {
      files.append(model.downloadUrl)
    }
    if let additional = model.additionalParts {
      for url in additional where !hfFileExists(model: model, url: url) {
        files.append(url)
      }
    }
    if let mmprojUrl = model.mmprojUrl, !hfFileExists(model: model, url: mmprojUrl) {
      files.append(mmprojUrl)
    }
    if let draftUrl = model.draftUrl, !hfFileExists(model: model, url: draftUrl) {
      files.append(draftUrl)
    }

    return files
  }

  /// Links the files `filesRequired` skipped into this download's snapshot.
  ///
  /// `filesRequired` skips a file that any snapshot of the repo already has --
  /// typically the mmproj or draft head another quant brought in earlier. But
  /// this download lands in the snapshot of `plan.commit`, which is a different
  /// one once the repo has moved on since that earlier install, and the cache
  /// scan only pairs a model with sidecars from its own snapshot. Left at that,
  /// the new quant installs without its mmproj (text-only) or its draft head.
  /// So each skipped file is linked into this snapshot from its blob.
  ///
  /// Returns the skipped files that couldn't be linked -- their blob at
  /// `plan.commit` isn't on disk (the file changed upstream since, or HF didn't
  /// disclose its hash) -- so the caller downloads them after all.
  private func linkCachedFiles(for model: Model, plan: HFDownloadPlan, downloading: [URL])
    -> [URL]
  {
    var unlinked: [URL] = []
    for url in model.allDownloadUrls where !downloading.contains(url) {
      let filename = HFCache.repoRelativePath(from: url) ?? url.lastPathComponent
      if let blobHash = plan.blobHashes[url] {
        do {
          if try HFCache.linkCachedBlob(
            cacheDir: UserSettings.hfCacheDirectory, repoDir: plan.repoDir,
            commit: plan.commit, blobHash: blobHash, filename: filename)
          {
            continue
          }
        } catch {
          logger.error("Failed to link cached \(filename): \(error.localizedDescription)")
        }
      }
      unlinked.append(url)
    }
    return unlinked
  }

  /// Checks if a file exists in the HF cache for a given model and remote URL.
  private func hfFileExists(model: Model, url: URL) -> Bool {
    guard let repoDir = model.hfRepoDir else { return false }
    let filename = HFCache.repoRelativePath(from: url) ?? url.lastPathComponent
    return HFCache.snapshotFileExists(
      cacheDir: UserSettings.hfCacheDirectory, repoDir: repoDir, filename: filename)
  }

  private func validateCompatibility(for model: Model) throws {
    guard model.isCompatible() else {
      let reason =
        model.incompatibilitySummary()
        ?? "Not compatible with this Mac's memory"
      throw DownloadError.notCompatible(reason: reason)
    }
  }

  private func remainingBytesRequired(for model: Model) -> Int64 {
    let paths = resolvedPaths[model.id]?.allPaths ?? []
    let existingBytes: Int64 = paths.reduce(0) { sum, path in
      sum + FileManager.default.fileSize(atPath: path)
    }
    return max(model.fileSize - existingBytes, 0)
  }

  private func validateDiskSpace(for model: Model, remainingBytes: Int64) throws {
    guard remainingBytes > 0 else { return }

    // Check disk space at the HF cache directory (where new downloads go)
    let targetDir = UserSettings.hfCacheDirectory
    let available = DiskSpace.availableBytes(at: targetDir)

    if available > 0 && remainingBytes > available {
      let needStr = Format.gigabytes(remainingBytes)
      let haveStr = Format.gigabytes(available)
      throw DownloadError.notEnoughDiskSpace(required: needStr, available: haveStr)
    }
  }

  func postDownloadsDidChange() {
    NotificationCenter.default.post(name: .LBModelDownloadsDidChange, object: self)
  }
}
