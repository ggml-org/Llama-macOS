import Foundation

/// A path a model's Draft/LoRA row holds, turned into the filename worth
/// showing for it.
///
/// A pick normally names a real file -- a cache snapshot entry
/// (`models--org--repo/snapshots/<rev>/adapter.gguf`, which is what the
/// scanner offers) or a file chosen outside the cache -- and its last path
/// component is that filename.
///
/// A cache **blob** is the exception. Content-addressed storage names files by
/// digest (`hub/blobs/5b/5bd88a62…`, and the repo-local
/// `models--org--repo/blobs/…` that points at it), so the last component is a
/// 64-character hash that says nothing about the adapter, and the full path is
/// a wall of characters nobody reads. The filename still exists -- the snapshot
/// symlinks point back at the blob -- so it is recovered by finding the
/// snapshot entry that resolves to it.
///
/// The reverse lookup walks the cache's snapshots once and memoizes: a menu
/// rebuild recreates these rows, and re-walking per rebuild would cost the
/// menu its smoothness. Only bare-blob paths pay for the walk; every other
/// path is one `lastPathComponent` call. Fail-soft like the rest of the cache
/// code -- an unreadable directory means the hash, never a crash.
enum CachePath {
  /// The filename to show for `path`: the name of the snapshot entry that
  /// resolves to it when `path` is a cache blob, else its own last path
  /// component.
  static func displayName(for path: String) -> String {
    guard isBlob(path) else { return (path as NSString).lastPathComponent }
    if let memoized = blobNames[path] { return memoized }
    let name = snapshotName(forBlob: path) ?? (path as NSString).lastPathComponent
    blobNames[path] = name
    return name
  }

  /// Blob path -> filename, for the walks above. Never cleared: the set is
  /// bounded by the user's own picks, and a deleted model's entry goes with
  /// the row that showed it.
  private static var blobNames: [String: String] = [:]

  /// Whether `path` points into a cache's `blobs` tree -- the hub-wide
  /// `hub/blobs/…` or a repo-local `models--org--repo/blobs/…`. Both name
  /// files by digest rather than by name, so neither has a filename to show.
  private static func isBlob(_ path: String) -> Bool {
    (path as NSString).pathComponents.contains("blobs")
  }

  /// The filename of the snapshot entry that resolves to `blob`, or nil when
  /// no snapshot points at it -- an orphaned blob (a deleted or half-finished
  /// download) has no name to recover, and the hash is the honest answer.
  ///
  /// Scanned under the configured cache directory, so a pick left over from a
  /// since-changed cache directory falls back to the hash rather than walking
  /// a tree that no longer holds it.
  private static func snapshotName(forBlob blob: String) -> String? {
    let fm = FileManager.default
    let resolvedBlob = (blob as NSString).resolvingSymlinksInPath
    guard let repos = try? fm.contentsOfDirectory(
      at: UserSettings.hfCacheDirectory, includingPropertiesForKeys: nil)
    else { return nil }

    for repo in repos where repo.lastPathComponent.hasPrefix("models--") {
      // Recursive, like `DraftLoraScanner.validatedFiles`: a repo can nest its
      // files in subdirectories, and the snapshot entry is whatever the
      // enumerator reaches.
      guard let enumerator = fm.enumerator(
        at: repo.appendingPathComponent("snapshots"),
        includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
      ) else { continue }
      for case let entry as URL in enumerator
      where entry.resolvingSymlinksInPath().path == resolvedBlob {
        return entry.lastPathComponent
      }
    }
    return nil
  }
}