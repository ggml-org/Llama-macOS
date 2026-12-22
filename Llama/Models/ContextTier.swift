import Foundation

/// Represents a context length tier for running models.
/// Cases are ordered ascending (`allCases` is already sorted).
enum ContextTier: Int, CaseIterable {
  case k4 = 4096
  case k8 = 8192
  case k16 = 16384
  case k32 = 32768
  case k64 = 65536
  case k128 = 131072
  case k256 = 262144
  case k512 = 524288
  case m1 = 1_048_576

  /// Number-only label without the "ctx" suffix (e.g. "4k").
  /// Used for the context-size segments in the expanded model detail picker.
  var shortLabel: String {
    rawValue >= 1_048_576 ? "\(rawValue / 1_048_576)M" : "\(rawValue / 1024)k"
  }

  var label: String { "\(shortLabel) ctx" }
}
