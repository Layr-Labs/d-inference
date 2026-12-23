import Foundation
import ProviderCore

extension DesktopBackend {
  func state() async throws -> JSONValue {
    let loaded = try configuration()
    let now = Date()
    // The provider version is the runtime that serves: in attach-only mode the installed CLI,
    // which can differ from this API's own build (a local preview's bundled API).
    let runtimeVersion = await runtimeProfile().version ?? ProviderCore.version
    refreshAccountIdentityIfNeeded(base: coordinatorHTTPBase(loaded.config.coordinator.url), now: now)
    if now.timeIntervalSince(localAt) > 30 {
      ModelScanner.configureCacheDirectory(
        try ConfigManager.modelCacheDirectory(in: loaded.config, relativeTo: loaded.configPath))
      localModels = loaded.hardware.map { ModelScanner.scanAllModels(hardwareInfo: $0) } ?? []
      localAt = now
    }
    refreshCatalogIfNeeded(coordinator: loaded.config.coordinator.url, now: now)
    if now.timeIntervalSince(pairAt) > 30 {
      pair = ClusterPairSummary.local()
      pairAt = now
    }
    let daemon = DaemonStateFile.read()
    let current = daemon?.processIdentity?.isCurrent() == true
    let fresh = current && daemon?.isStale(now: now.timeIntervalSince1970) == false
    let resident = fresh ? daemon?.warmModels ?? [] : []
    let localEndpoint = LocalEndpoint.readLiveInfo()
    let localOnly = localEndpoint != nil && (!current || daemon?.pid != localEndpoint?.pid)
    let selected =
      localOnly
      ? LaunchAgent.installedLocalModels() ?? []
      : (fresh ? daemon?.advertisedModels ?? [] : loaded.config.backend.enabledModels)
    let phase = Self.phase(fresh: fresh, current: current, localEndpointListening: localEndpoint != nil,
                           lifecycle: daemon?.lifecycle)
    // Unknown (nil) for a stale or Local-only daemon, as for an older one.
    let registered = fresh && !localOnly ? daemon?.registeredModels : nil
    let supported = Set(EngineV2SupportedModels.partition(localModels).supported.map(\.id))
    let liveCapabilities: Set<ProviderRuntimeCapability>? =
      fresh && daemon?.runtimeCapabilities != nil
      ? Set((daemon?.runtimeCapabilities ?? []).map { ProviderRuntimeCapability(rawValue: $0) })
      : nil
    let totalMemory = Double(loaded.hardware?.memoryGb ?? 0)
    let modelIDs = Set(catalog.map(\.id)).union(localModels.map(\.id)).sorted()
    let models = modelIDs.map { id -> JSONValue in
      let entry = catalog.first { $0.id == id }
      let local = localModels.first { $0.id == id }
      let isLocalOnlyModel = entry?.isLocalOnly == true || localOnly
      let runtimeOK: Bool
      if isLocalOnlyModel {
        runtimeOK = ModelRuntimeRequirements.isLocalEligible(
          modelID: id, modelType: local?.modelType,
          catalogRequirements: entry?.requiredProviderCapabilities,
          hardware: loaded.hardware,
          available: liveCapabilities)
      } else if let liveCapabilities {
        runtimeOK = ModelRuntimeRequirements.isEligible(
          modelID: id, modelType: local?.modelType, available: liveCapabilities)
      } else {
        runtimeOK = true
      }
      let catalogReason: String? = entry.flatMap { entry in
        if Double(entry.minRamGb ?? 0) > totalMemory { return "Needs \(entry.minRamGb ?? 0) GB of unified memory" }
        if !Start.modelFitsBudget(sizeGb: local?.estimatedMemoryGb ?? entry.sizeGb, memoryGb: totalMemory) { return "Does not fit this Mac’s model load allowance" }
        if entry.isLocalOnly {
          if let localRefusal = ModelRuntimeRequirements.localEligibilityRefusal(
            modelID: id, modelType: local?.modelType,
            catalogRequirements: entry.requiredProviderCapabilities,
            hardware: loaded.hardware,
            available: liveCapabilities)
          {
            return localRefusal
          }
          return nil
        }
        if let liveCapabilities, !ModelRuntimeRequirements.isEligible(modelID: id, catalogRequirements: entry.requiredProviderCapabilities, available: liveCapabilities) { return "Requires runtime capabilities this Mac does not report" }
        return nil
      }
      let reason: String? = catalogReason ?? (
        local == nil
        ? nil
        : (!supported.contains(id)
          ? "Unsupported by this runtime"
          : (local?.templateRenderOK == false
            ? "Chat template validation failed"
            : (!runtimeOK ? "Runtime capability check required before serving" : nil))))
      return .dict([
        "id": .string(id), "display_name": .string(entry?.displayName ?? id),
        "size_gb": .number(entry?.sizeGb ?? local.map { Double($0.sizeBytes) / 1_073_741_824 }),
        "memory_gb": .number(local?.estimatedMemoryGb), "downloaded": .bool(local != nil),
        "serving": .bool(selected.contains(id)), "loaded": .bool(resident.contains(id)),
        "registration": Self.modelRegistration(id, registered: registered),
        "eligible": .bool(reason == nil), "reason": reason.map(DV.string) ?? .null,
        // Only non-local-only catalog models can be advertised or enrolled in
        // Autopilot; a model found only on disk or marked `metadata.local_only`
        // runs in Local only.
        "network": .bool(Self.isNetworkCatalogModel(entry, id: id, modelType: local?.modelType)),
        "suggested": .bool(Self.isSuggested(entry, hardware: loaded.hardware)),
        "description": entry?.description.map(DV.string) ?? .null,
        "context_length": .number(entry?.maxContextLength.map(Double.init)),
        "family": entry?.family.map(DV.string) ?? .null,
        "quantization": entry?.quantization.map(DV.string) ?? .null,
      ])
    }
    if fresh, sampleSession != daemon?.startedAt {
      sampleSession = daemon?.startedAt
      samples = []
    }
    let requestCount = fresh ? daemon?.stats.requestsServed ?? 0 : 0
    let tokens = fresh ? daemon?.stats.tokensGenerated ?? 0 : 0
    if fresh, samples.last?.field("at").number.map({ now.timeIntervalSince1970 - $0 >= 60 }) ?? true
    {
      samples.append(
        .dict([
          "at": .number(now.timeIntervalSince1970), "requests": .number(Double(requestCount)),
          "tokens": .number(Double(tokens)),
        ]))
      samples = Array(samples.suffix(1440))
    }
    let promptTokens = fresh ? daemon?.stats.promptTokensProcessed : nil
    let promptCount: JSONValue = promptTokens.map { JSONValue.string(String($0)) } ?? .null
    var activity: [String: JSONValue] = [
      "models": Self.modelActivity(daemon?.capacity, fresh: fresh, now: now.timeIntervalSince1970),
      "sampled_at": .number(fresh ? daemon?.capacity?.activityObservedAt : nil),
      "requests": fresh ? .string(String(requestCount)) : .null,
      "tokens": fresh ? .string(String(tokens)) : .null,
      "prompt_tokens": promptCount,
      "usage_gaps": fresh ? .string(String(daemon?.stats.usageGaps ?? 0)) : .null,
      "started_at": .number(fresh ? daemon?.startedAt : nil), "samples": .array(samples),
    ]
    activity.merge(sessionUsage(daemon: daemon, fresh: fresh, now: now)) { _, usage in usage }
    let total = Double(loaded.hardware?.memoryGb ?? 0)
    let maxModelSlots = (fresh ? daemon?.autopilot.map { Double($0.maxModelSlots) } : nil)
      ?? Double(loaded.config.backend.maxModelSlots)
    let machine: JSONValue = .dict([
      "id": .string("this-mac"), "name": .string(loaded.config.provider.name),
      "chip": .string(loaded.hardware?.chipName ?? "Unknown hardware"), "memory_gb": .number(total),
      "status": .string(phase), "version": .string((fresh ? daemon?.version : nil) ?? runtimeVersion),
      "models": .array(selected.map(DV.string)),
      "observed_at": .number(fresh ? daemon?.writtenAt : nil),
    ])
    let providerLink = Self.providerLink(coordinatorURL: loaded.config.coordinator.url)
    let linked: JSONValue = .bool(providerLink == .linked)
    let linkedElsewhere: JSONValue = .bool(providerLink == .linkedElsewhere)
    let accountRevision: JSONValue = .string(
      accountSession.observe("\(loaded.config.coordinator.url)\n\(accountRead()?.token ?? "")"))
    let connectionStatus: String? = fresh && !localOnly ? daemon?.trust?.status : nil
    let providerStatus: JSONValue = connectionStatus.map(JSONValue.string) ?? .null
    return .dict([
      "protocol": .int(1), "version": .string(runtimeVersion),
      "installation_id": .string(instance),
      "observed_at": .number(now.timeIntervalSince1970),
      "resource_revision": .string(String(Int(now.timeIntervalSince1970 / 30))),
      "linked": linked,
      "linked_elsewhere": linkedElsewhere,
      "account_revision": accountRevision,
      "account": accountStatus(),
      "capabilities": .array(Self.snapshotCapabilities(paired: pair.paired).map(DV.string)),
      "pair": Self.pairSnapshot(pair),
      "autopilot": Self.autopilotSnapshot(loaded.config.backend.modelAutopilot, daemon: daemon, fresh: fresh),
      "state": .string(phase),
      "provider_status": providerStatus,
      "readiness": .string(
        fresh
          ? daemon?.trust?.reason ?? "Provider connected"
          : (current
            ? "Waiting for a fresh provider snapshot"
            : (localEndpoint == nil ? "Ready when you are" : "Local endpoint is listening"))),
      "machine": machine, "models": .array(models), "operations": try .encoded(operations),
      "memory": .dict([
        "total_gb": .number(total),
        "pin_budget_gb": .number(Start.pickerLoadBudgetGiB(memoryGb: total)),
        "max_model_slots": .number(maxModelSlots),
        "active_gb": .number(fresh ? daemon?.capacity?.gpuMemoryActiveGb : nil),
        "cache_gb": .number(fresh ? daemon?.capacity?.gpuMemoryCacheGb : nil),
        "free_for_load_gb": .number(fresh ? daemon?.capacity?.freeForLoadGb : nil),
      ]),
      "activity": .dict(activity),
      "settings": .dict([
        "revision": .string(DesktopStorage.revision(loaded.configPath)),
        "name": .string(loaded.config.provider.name),
        "auto_update": .bool(loaded.config.provider.autoUpdate),
        "idle_minutes": .number(Double(loaded.config.backend.idleTimeoutMins)),
        "cache_path": .string(ModelScanner.defaultCacheDirectory()?.path ?? ""),
        "schedule": (try? .encoded(loaded.config.schedule)) ?? .null,
        "startup_preload": .bool(loaded.config.backend.startupPreload),
      ]),
      "endpoint": localEndpoint.map {
        .dict([
          "base_url": .string($0.baseURL), "authenticated": .bool(!$0.apiKey.isEmpty),
          "models": .array(selected.map(DV.string)),
        ])
      } ?? .null,
      "link": link, "catalog_error": catalogError.map(DV.string) ?? .null,
      "local": localServingSnapshot(
        loaded.config.local, coordinatorURL: loaded.config.coordinator.url, daemon: daemon, fresh: fresh, now: now),
    ])
  }

  /// The app's state from the live provider snapshot: every lifecycle drain outcome that still refuses new work,
  /// including a drain that timed out or completed without the provider being replaced, is draining rather than
  /// running. `.drained` with no request is the schedule window's idle state (`Start.waitOutsideSchedule`).
  static func phase(fresh: Bool, current: Bool, localEndpointListening: Bool,
                    lifecycle: ProviderDrainStatus?) -> String {
    guard fresh else { return current ? "stale" : (localEndpointListening ? "running" : "stopped") }
    guard let lifecycle else { return "running" }
    switch lifecycle.outcome {
    case .serving:
      return "running"
    case .draining, .busy, .timedOut:
      return "draining"
    case .drained, .forced:
      return lifecycle.requestID == nil ? "running" : "draining"
    }
  }

  /// What this runtime offers the app. Autopilot serves one Mac, so a paired Mac leaves it out: the app then offers its
  /// Start, which starts the pair (`Start.appStartOptions`), as it does for a runtime without Autopilot.
  static func snapshotCapabilities(paired: Bool) -> [String] {
    ["account-signin", "account-signout", "request-history"] + (paired ? [] : ["autopilot"])
      + ["cluster", "sandbox", "waitlists", "local_serving", "tool_setup", "update_rollback", "cluster_session"]
  }

  /// The pair this Mac is in, for the app's words: its model (the name, else the ID; null before one was chosen), its
  /// state from this Mac's own view (`ClusterPairSummary.appState`), and whether this Mac leads it, so chooses its
  /// model (null when not known). Null when this Mac isn't paired.
  static func pairSnapshot(_ pair: ClusterPairSummary) -> JSONValue {
    guard pair.paired else { return .null }
    return .dict(["model": pair.model.map(DV.string) ?? .null, "state": .string(pair.appState.rawValue),
                  "leads": pair.role.map { .bool($0 == .leader) } ?? .null])
  }

  /// Whether a model may be advertised to the Darkbloom network or enrolled in
  /// Autopilot. Disk-only models and catalog entries marked `metadata.local_only`
  /// run in Local only.
  static func isNetworkCatalogModel(
    _ entry: CatalogModel?, id: String, modelType: String? = nil
  ) -> Bool {
    guard let entry else { return false }
    return !ModelRuntimeRequirements.isLocalOnly(
      modelID: id, modelType: modelType, catalogEntry: entry)
  }

  /// Whether the catalog asks for more Macs like this one to serve the model
  /// (`CatalogModel.isSuggested`): never for a model found only on disk or on
  /// unknown hardware.
  static func isSuggested(_ entry: CatalogModel?, hardware: HardwareInfo?) -> Bool {
    guard let entry, let hardware else { return false }
    return entry.isSuggested(chipName: hardware.chipName, memoryGb: hardware.memoryGb)
  }

  /// What the live coordinator registration carries for a model: `routable`
  /// in its models (the network sends it requests), `autopilot` in its
  /// Autopilot inventory only, `none` in neither. Null when not known.
  static func modelRegistration(_ id: String, registered: DaemonState.RegisteredModels?) -> JSONValue {
    guard let registered else { return .null }
    if registered.models.contains(id) { return .string("routable") }
    return .string(registered.autopilotInventory.contains(id) ? "autopilot" : "none")
  }
}

/// Whether this Mac's saved provider login links it to the configured coordinator: only a login that coordinator
/// issued counts (`AuthTokenStore.load(forOrigin:)`, the token's only destination). One issued by another coordinator
/// isn't sent here, so this Mac counts as unlinked here until it is unlinked and linked again.
enum DesktopProviderLink: Equatable {
  case unlinked, linked, linkedElsewhere
}

extension DesktopBackend {
  static func providerLink(coordinatorURL: String) -> DesktopProviderLink {
    guard AuthTokenStore.load() != nil else { return .unlinked }
    return AuthTokenStore.load(forOrigin: coordinatorHTTPBase(coordinatorURL)) != nil ? .linked : .linkedElsewhere
  }

  /// Why `link` refuses while a saved login is another coordinator's, and the step that links this Mac here.
  static let linkedElsewhereRefusal = "This Mac's saved login is for another coordinator, so it isn't sent to this "
    + "one. Unlink this Mac, then link it again."
}
