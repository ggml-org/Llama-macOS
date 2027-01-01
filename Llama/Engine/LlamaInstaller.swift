import Darwin
import Foundation
import os.log

/// Installs and updates the app-managed `llama` CLI by fetching prebuilt binaries
/// from the same Hugging Face bucket the official `install.sh` uses: the binary
/// at `~/.llama-app/llama` plus a `~/.local/bin/llama` symlink to it, so `llama`
/// works from a terminal too. (`install.sh` itself puts a real copy there
/// instead, which the app then uses -- see `LlamaBinaries`.)
///
/// macOS ships no zstd and the bucket serves the binary zstd-compressed, so we
/// fetch the bucket's small standalone `unzstd` helper (cached alongside the
/// binary) and pipe the download through it.
///
/// This only ever writes the managed path. A Homebrew (or other unmanaged)
/// install is never touched -- see `LlamaBinaries`.
enum LlamaInstaller {

  private static let logger = Logger(subsystem: Logging.subsystem, category: "LlamaInstaller")

  /// Root of the prebuilt-binary bucket. `…/resolve/latest` returns the current
  /// version tag (e.g. `b9553`); `…/resolve/<ver>/<arch>/<os>/…` are artifacts.
  private static let bucketBase =
    "https://huggingface.co/buckets/ggml-org/install.sh/resolve"

  /// We only ship prebuilt Apple Silicon (Metal) macOS binaries.
  private static let arch = "aarch64"
  private static let os = "macos"

  /// The real binary path (also what `LlamaBinaries` resolves as `.managed`).
  private static var llamaPath: String { LlamaBinaries.managedPath }

  /// Install dir the app manages. Holds the binary and the cached `unzstd` helper.
  private static var installDir: String {
    (LlamaBinaries.managedPath as NSString).deletingLastPathComponent
  }
  private static var unzstdPath: String { installDir + "/unzstd" }

  /// Where a background update is staged, until it's promoted (renamed over
  /// `llamaPath`): right away if no model is loaded, else at the next app
  /// launch, before the server starts (see
  /// `LlamaInstallManager.stageTargetVersion`).
  private static var stagedPath: String { LlamaBinaries.managedPath + ".staged" }

  /// The on-PATH symlink the app creates so `llama` works in a terminal.
  private static var symlinkPath: String { LlamaBinaries.pathEntry }
  private static var symlinkDir: String {
    (symlinkPath as NSString).deletingLastPathComponent
  }

  enum InstallError: Error, LocalizedError {
    case unsupportedHardware(String)
    case downloadFailed(String)
    case decompressFailed(String)
    case installFailed(String)

    var errorDescription: String? {
      switch self {
      case .unsupportedHardware(let detail):
        return "No prebuilt llama binary for this Mac (\(detail))."
      case .downloadFailed(let detail):
        return "Download failed: \(detail)"
      case .decompressFailed(let detail):
        return "Couldn't unpack the llama binary: \(detail)"
      case .installFailed(let detail):
        return "Couldn't install the llama binary: \(detail)"
      }
    }
  }

  // MARK: - Public API

  /// Installs (or replaces) the app-managed `llama` binary at `version`.
  /// With `staged: true` the binary lands at `stagedPath` instead of the live
  /// path, for `promoteStaged` to move there later -- used for background
  /// updates, so the binary a running server spawns model instances from
  /// doesn't change while a model is loaded.
  static func install(version: String, staged: Bool = false) async throws {
    logger.info("Installing llama \(version, privacy: .public)\(staged ? " (staged)" : "")")

    let config = try metalConfig()
    try await ensureUnzstd(version: version)

    let zstURL = try await download(
      "\(bucketBase)/\(version)/\(arch)/\(os)/metal/\(config)/llama-app.zst")
    defer { try? FileManager.default.removeItem(at: zstURL) }

    let dest = staged ? stagedPath : llamaPath
    try decompress(zst: zstURL, to: dest)
    if !staged { linkOnPath() }

    logger.info("Installed llama \(version, privacy: .public) at \(dest, privacy: .public)")
  }

  /// Promotes a staged binary into the live path if it matches `target`, else
  /// discards it (the pin moved on since it was staged). Call before the server
  /// starts, or restart the server afterwards. Runs a `version` subprocess, so call off the main
  /// thread. Returns true if the staged binary was promoted.
  @discardableResult
  static func promoteStaged(target: LlamaVersion) -> Bool {
    let fm = FileManager.default
    guard fm.isExecutableFile(atPath: stagedPath) else { return false }

    guard LlamaBinaries.readVersion(at: stagedPath) == target else {
      logger.info("Discarding stale staged llama binary")
      try? fm.removeItem(atPath: stagedPath)
      return false
    }

    guard rename(stagedPath, llamaPath) == 0 else {
      logger.error("Couldn't promote staged llama binary: \(String(cString: strerror(errno)))")
      try? fm.removeItem(atPath: stagedPath)
      return false
    }
    linkOnPath()
    logger.info("Promoted staged llama binary \(target.tag, privacy: .public)")
    return true
  }

  // MARK: - Steps

  /// Maps this Mac's CPU to a Metal bucket config (`m1`…`m5`, `a18`), mirroring
  /// `install.sh`, which buckets every M-series variant (Pro/Max/Ultra) by
  /// generation number and also accepts the A18 (non-M MacBook).
  private static func metalConfig() throws -> String {
    var size = 0
    sysctlbyname("machdep.cpu.brand_string", nil, &size, nil, 0)
    guard size > 0 else { throw InstallError.unsupportedHardware("unknown CPU") }
    var buf = [CChar](repeating: 0, count: size)
    sysctlbyname("machdep.cpu.brand_string", &buf, &size, nil, 0)
    let brand = String(cString: buf)

    guard let range = brand.range(of: "Apple (M[1-5]|A18)", options: .regularExpression)
    else {
      throw InstallError.unsupportedHardware(brand)
    }
    return brand[range].dropFirst("Apple ".count).lowercased()
  }

  /// Ensures the `unzstd` helper is present, fetching it once and caching it
  /// next to the binary. Subsequent installs/updates reuse it.
  private static func ensureUnzstd(version: String) async throws {
    if FileManager.default.isExecutableFile(atPath: unzstdPath) { return }
    let tmp = try await download("\(bucketBase)/\(version)/\(arch)/\(os)/unzstd")
    defer { try? FileManager.default.removeItem(at: tmp) }
    try atomicInstallExecutable(to: unzstdPath) { dest in
      try FileManager.default.copyItem(at: tmp, to: URL(fileURLWithPath: dest))
    }
  }

  /// Decompresses `zst` through the `unzstd` helper and atomically swaps the
  /// result into `dest`. The temp output lives beside `dest` so the final
  /// `rename(2)` is a same-volume atomic replace -- a crash never leaves a
  /// half-written binary in place.
  private static func decompress(zst: URL, to dest: String) throws {
    try atomicInstallExecutable(to: dest) { tmpOut in
      guard FileManager.default.createFile(atPath: tmpOut, contents: nil),
        let outHandle = FileHandle(forWritingAtPath: tmpOut)
      else {
        throw InstallError.decompressFailed("couldn't create \(tmpOut)")
      }
      let inHandle = try FileHandle(forReadingFrom: zst)
      let errPipe = Pipe()

      // unzstd with no args decompresses stdin -> stdout.
      let proc = Process()
      proc.executableURL = URL(fileURLWithPath: unzstdPath)
      proc.standardInput = inHandle
      proc.standardOutput = outHandle
      proc.standardError = errPipe

      try proc.run()
      proc.waitUntilExit()
      try? inHandle.close()
      try? outHandle.close()

      guard proc.terminationStatus == 0 else {
        let err = String(
          decoding: errPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        throw InstallError.decompressFailed(
          "unzstd exited \(proc.terminationStatus): \(err.prefix(200))")
      }
    }
  }

  /// Points `~/.local/bin/llama` at our binary so it's available in a terminal.
  /// Best-effort -- the app resolves the real path directly, so a failure here
  /// doesn't break the app. We won't clobber a real file there (an `install.sh`
  /// copy, which `LlamaBinaries` would have resolved to anyway); only absent or
  /// symlink entries are (re)written.
  ///
  /// Skipped when the user has their own `llama` in a Homebrew bin dir: the app
  /// then runs its copy only because theirs is too old, and a link here could
  /// shadow theirs on PATH, switching what `llama` runs in their terminal.
  private static func linkOnPath() {
    guard !LlamaBinaries.hasUnmanagedInstall else {
      logger.info("Not linking \(symlinkPath, privacy: .public): the user has their own llama")
      return
    }
    let fm = FileManager.default
    do {
      try fm.createDirectory(atPath: symlinkDir, withIntermediateDirectories: true)

      if (try? fm.destinationOfSymbolicLink(atPath: symlinkPath)) != nil {
        try fm.removeItem(atPath: symlinkPath)  // replace our (or any) existing symlink
      } else if fm.fileExists(atPath: symlinkPath) {
        logger.info("Leaving existing non-symlink at \(symlinkPath, privacy: .public)")
        return
      }
      try fm.createSymbolicLink(atPath: symlinkPath, withDestinationPath: llamaPath)
    } catch {
      logger.error("Couldn't create PATH symlink: \(error.localizedDescription, privacy: .public)")
    }
  }

  // MARK: - Helpers

  /// Downloads a URL to a temp file, following HF's redirect to the CDN.
  private static func download(_ urlString: String) async throws -> URL {
    guard let url = URL(string: urlString) else {
      throw InstallError.downloadFailed("bad URL: \(urlString)")
    }
    let request = HFRequest.make(url, token: await HFAuth.token())
    let (tempURL, response) = try await URLSession.shared.download(for: request)
    guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
      let code = (response as? HTTPURLResponse)?.statusCode ?? -1
      throw InstallError.downloadFailed("\(urlString) (HTTP \(code))")
    }
    return tempURL
  }

  /// Writes an executable to a temp file beside `dest`, marks it 0755, and
  /// atomically renames it into place. Cleans up the temp file on failure.
  private static func atomicInstallExecutable(to dest: String, write: (String) throws -> Void)
    throws
  {
    let fm = FileManager.default
    try fm.createDirectory(
      atPath: (dest as NSString).deletingLastPathComponent, withIntermediateDirectories: true)

    let tmp = dest + ".tmp-\(UUID().uuidString)"
    do {
      try write(tmp)
      try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tmp)
      guard rename(tmp, dest) == 0 else {
        throw InstallError.installFailed("rename \(dest): \(String(cString: strerror(errno)))")
      }
    } catch {
      try? fm.removeItem(atPath: tmp)
      throw error
    }
  }
}
