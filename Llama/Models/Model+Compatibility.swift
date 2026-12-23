import Foundation

extension Model {
  // MARK: - Memory Calculations

  /// We evaluate compatibility assuming a 4k-token context, the smallest tier:
  /// a model that fits there can run, even if it can't at the default tier
  /// (see `effectiveCtxTier`, which steps down to what fits).
  /// Models must also support at least this context length to launch.
  static let compatibilityCtxWindowTokens: Double = 4_096

  /// Slack (in MB) left inside the GPU working set for what the memory
  /// estimate can't see: allocation rounding, a model still resident while the
  /// next one loads. llama.cpp's own default for `--fit-target`, and their
  /// number for the error in the fit we rely on.
  static let fitSlackMb: Double = 1024

  /// Physical RAM (in MB) kept out of a model's reach for macOS and other
  /// apps. Absolute rather than proportional, because the desktop's needs
  /// don't shrink on a small Mac -- which is the whole reason this exists.
  /// On roomy machines the working set already leaves far more than this
  /// unused, so the term does nothing; on an 8 GB Mac the working set leaves
  /// only ~2 GB outside itself and this is what pulls the budget down.
  static let osFloorMb: Double = 4096

  /// Overhead multiplier applied to the model file size when estimating weight
  /// memory without a MemProfile measurement. 1.05 = 5% overhead.
  static let weightOverheadMultiplier = 1.05

  /// The memory a model may use on this device -- whichever of the two limits
  /// binds first:
  ///
  /// - `workingSet - fitSlack`: what the GPU will hold, less llama.cpp's
  ///   margin. We read Metal's working set rather than taking a fraction of
  ///   `hw.memsize` because Apple's ratio varies by machine (~75% on common
  ///   configurations, 84% measured on a 128 GB Mac) -- assuming 75%
  ///   understated large Macs and blocked sizes that run fine. llama.cpp
  ///   treats the same figure as the device's total and fits against it, so
  ///   this side matches `serve`'s own limit.
  /// - `physicalRam - osFloor`: leaves the desktop enough to work with. Only
  ///   binds on small Macs, where the memory outside the working set isn't
  ///   enough to host macOS on its own.
  ///
  /// With `useFullWorkingSet` set, the GPU limb is the working set itself --
  /// llama.cpp's fit slack is spent rather than held back. That's the whole
  /// override: it never exceeds what Metal recommends, so the machine is never
  /// pushed into swap by our arithmetic. Worth a gigabyte on every Mac, and a
  /// gigabyte is the difference for a model that lands just over the line.
  ///
  /// The floor stays at `osFloorMb` in both modes, which makes the flag inert
  /// on an 8 GB Mac (the floor is already what governs there). That's
  /// deliberate: taking a model past ~4 GB on an 8 GB machine doesn't just
  /// slow it down, it wedges it hard enough that the process can't be quit.
  static var deviceMemoryBudgetMb: Double {
    let workingSetMb = Double(SystemMemory.gpuWorkingSetMb)
    let physicalMb = Double(SystemMemory.memoryMb)
    let ramLimbMb = physicalMb - osFloorMb
    let gpuLimbMb =
      UserSettings.useFullWorkingSet ? workingSetMb : workingSetMb - fitSlackMb
    return max(min(gpuLimbMb, ramLimbMb), 0)
  }

  /// The margin to hand `serve` as `--fit-target`: everything between the
  /// working set and our budget, so its runtime fit lands on the same number
  /// our predictions do. Larger than `fitSlackMb` exactly when the OS floor is
  /// the binding limit.
  static var fitTargetMb: Double {
    max(Double(SystemMemory.gpuWorkingSetMb) - deviceMemoryBudgetMb, 0)
  }

  /// Rough pre-download fit check used by the deeplink resolver and the
  /// Discover picks: model weight memory ≈ fileSize × 1.05 must be within
  /// budget. Unknown sizes pass — don't filter out. The real compatibility
  /// check runs at launch once the MemProfile probe has measured resident bytes.
  static func estimatedWeightFits(bytes: Int64?, budgetMb: Double) -> Bool {
    guard let bytes, bytes > 0 else { return true }
    let weightMb = Double(bytes) / 1_048_576.0 * weightOverheadMultiplier
    return weightMb <= budgetMb
  }

  func isCompatible(
    ctxWindowTokens: Double = compatibilityCtxWindowTokens
  ) -> Bool {
    incompatibilitySummary(ctxWindowTokens: ctxWindowTokens) == nil
  }

  /// Returns a human-readable incompatibility reason, or `nil` if the model fits.
  func incompatibilitySummary(
    ctxWindowTokens: Double = compatibilityCtxWindowTokens
  ) -> String? {
    if Double(ctxWindow) < Self.compatibilityCtxWindowTokens {
      return "requires models with ≥4k context"
    }

    if ctxWindowTokens > 0 && ctxWindowTokens > Double(ctxWindow) {
      // Model's native context window is smaller than requested
      let maxLabel = nativeMaxTier?.label ?? "\(ctxWindow / 1024)k"
      return "model max is \(maxLabel)"
    }

    let budgetMb = Self.deviceMemoryBudgetMb
    let estimatedMemoryUsageMb = runtimeMemoryUsageMb(
      ctxWindowTokens: ctxWindowTokens)

    // No budget means we couldn't read the device's memory at all; report the
    // requirement rather than guessing that it fits.
    guard budgetMb > 0, estimatedMemoryUsageMb <= UInt64(budgetMb) else {
      // Work back from the requirement to a Mac that could meet it, inverting
      // both limbs of the budget and taking whichever demands more RAM. The
      // working-set limb needs Apple's ratio, which we can only measure on
      // *this* machine, so sizing another one assumes the usual ~75% -- fine
      // for naming a memory tier, too rough to gate anything on.
      let neededMb = Double(estimatedMemoryUsageMb)
      let fromWorkingSet = (neededMb + Self.fitSlackMb) / 0.75
      let fromOsFloor = neededMb + Self.osFloorMb
      let requiredTotalMb = max(fromWorkingSet, fromOsFloor)
      let gb = ceil(requiredTotalMb / 1024.0)

      let commonSizes: [Double] = [8, 16, 18, 24, 32, 36, 48, 64, 96, 128, 192]
      let displayGb = commonSizes.first(where: { $0 >= gb }) ?? gb

      return String(format: "Requires a Mac with %.0f GB+ of memory", displayGb)
    }

    return nil
  }

  func runtimeMemoryUsageMb(
    ctxWindowTokens: Double = compatibilityCtxWindowTokens
  ) -> UInt64 {
    // Memory calculations use binary units so they line up with Activity Monitor.
    let weightMb = weightMemoryMb
    let ctxMultiplier = ctxWindowTokens / 1_000.0
    let ctxBytes = Double(ctxBytesPer1kTokens) * ctxMultiplier
    let ctxMb = ctxBytes / 1_048_576.0
    let totalMb = weightMb + ctxMb
    return UInt64(ceil(totalMb))
  }

  // MARK: - Private Helpers

  /// Weight memory (MB) used by compatibility math.
  /// Prefers the measured `residentBytes` (correct for MoE models). Falls
  /// back to `fileSize * weightOverheadMultiplier` when the MemProfile probe
  /// hasn't landed yet (pre-download placeholders).
  private var weightMemoryMb: Double {
    if residentBytes > 0 {
      return Double(residentBytes) / 1_048_576.0
    }
    return Double(fileSize) / 1_048_576.0 * Self.weightOverheadMultiplier
  }

  /// Context tiers this device can actually run -- the ones the picker leaves
  /// selectable.
  /// When the MemProfile probe is still pending (or failed), returns only 4K as a safe
  /// default — without `ctxBytesPer1kTokens`, memory estimates are artificially low and
  /// all tiers would falsely appear compatible.
  var supportedContextTiers: [ContextTier] {
    if ctxBytesPer1kTokens <= 0 {
      return [.k4]
    }
    return ContextTier.allCases.filter { isCompatible(ctxWindowTokens: Double($0.rawValue)) }
  }

  /// All tiers the model itself supports (within its native context window),
  /// regardless of whether this device has the memory to run them. The picker
  /// shows these, disabling the ones not in `supportedContextTiers`, so the
  /// user can see the model's full range rather than a silently truncated one.
  ///
  /// Models that go past 256k leave out 8k and 16k: the picker row has room for
  /// about 7 sizes, and on these models the small sizes cost nearly the same
  /// memory as 4k and 32k (usually well under 1 GB apart), so little is lost. A size that's
  /// in use stays, so someone who picked 8k or 16k still sees their selection
  /// (until they pick another).
  var displayContextTiers: [ContextTier] {
    if ctxBytesPer1kTokens <= 0 {
      return [.k4]
    }
    let native = ContextTier.allCases.filter { $0.rawValue <= ctxWindow }
    guard native.contains(.k512) else { return native }
    let current = effectiveCtxTier
    return native.filter { ($0 != .k8 && $0 != .k16) || $0 == current }
  }

  /// The largest tier that fits within the model's native context window.
  /// Independent of device RAM -- this is the model's spec ceiling.
  private var nativeMaxTier: ContextTier? {
    ContextTier.allCases.last { $0.rawValue <= ctxWindow }
  }

  /// The tier chat models run at until the user picks one, memory permitting.
  static let defaultCtxTier: ContextTier = .k32

  /// The effective context tier for this model.
  /// Returns user's selection if set and still compatible, otherwise the
  /// default: 32K, or the largest smaller tier that fits.
  ///
  /// Why 32K: 4K is too little for agents and documents (an agent's first
  /// request alone can exceed it), while on most models 32K costs under 2 GB
  /// more. Capped there rather than at the largest tier that fits, which would
  /// let a model claim most of the Mac's memory without the user asking.
  ///
  /// Models that don't chat always get 4K. For them context is the longest
  /// input they accept, and their inputs -- a ticket, a message, a chunk of a
  /// document -- are short and self-contained, unlike a conversation that keeps
  /// growing; a larger context would mostly spend memory for nothing. So
  /// their page has no picker, and a selection saved before that (decision
  /// models had one in 0.44.0) is ignored rather than left invisibly in force.
  var effectiveCtxTier: ContextTier? {
    let supported = supportedContextTiers
    guard !supported.isEmpty else { return nil }

    if kind != .chat {
      return supported.contains(.k4) ? .k4 : supported.first
    }

    // Check if user has a saved preference that's still valid
    if let selected = UserSettings.selectedCtxTier(for: id),
      supported.contains(selected)
    {
      return selected
    }

    // Tiers are ascending, so the last one within the cap is the largest.
    // Only 4K is supported while the memory estimate is pending or failed, so
    // those models stay at 4K here.
    return supported.last { $0.rawValue <= Self.defaultCtxTier.rawValue }
  }
}
