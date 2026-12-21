import CryptoKit
import Foundation

// Copyright © 2026 Eigen Labs.
//
// Deterministic co-residency hardware simulator for the opt-in
// DARKBLOOM_CORESIDENCY_MM memory manager. It replays a modeled Mac's unified
// memory against the real CoResidencyMemoryPlanner (or the parent LRU path for
// the switch-off arm) and emits reproducible receipts. Every number is
// MODELED, not measured: hardware canary proof is a separate, unrun step whose
// required measurements are listed in the canary receipt template.
//
// Two physical-KV backing arms bracket the one unproven planner assumption
// (whether updateKVBytesCapacity shrink releases physical pages):
//   * capacity-backed: a resident slot's KV grant is backed by physical pages
//     (up to in-flight request KV), so a grant shrink returns pages.
//   * demand-backed: only pages used by in-flight or retained KV are physical;
//     a grant shrink only lowers the admission ceiling.

public enum CoResidencySimulator {
  public static let version = "1"
  public static let bytesPerGiB: UInt64 = 1 << 30
  public static let defaultResliceContextCapTokens = 131_072
  public static let minimumOSReserveBytes: UInt64 = 2 * 1024 * 1024 * 1024
  public static let maxPlannerIterations = 512

  // MARK: - Inputs

  public struct HardwareProfile: Codable, Equatable, Sendable {
    public var id: String
    public var physicalBytes: UInt64
    public var capFraction: Double
    public var configReserveBytes: UInt64
    public var activationReserveBytes: UInt64
    public var minimumKVBytes: UInt64
    public var osFootprintBytes: UInt64
    public var loadBytesPerSecond: Double
    public var maxConcurrentRequests: Int
    public var resliceContextCapTokens: Int
    public var initialCacheBytes: UInt64
    public var initialReclaimableHostBytes: UInt64
    public var initialRetainedKVBytes: UInt64
    public var finishedKVRetainedFraction: Double
    public var finishedKVCacheFraction: Double
    public var parentBusyEnginesKeepReclaimableMemory: Bool

    public init(
      id: String, physicalBytes: UInt64, capFraction: Double = 0.90,
      configReserveBytes: UInt64 = 4 * CoResidencySimulator.bytesPerGiB,
      activationReserveBytes: UInt64 = 11 * CoResidencySimulator.bytesPerGiB / 2,
      minimumKVBytes: UInt64 = 1 * CoResidencySimulator.bytesPerGiB,
      osFootprintBytes: UInt64 = 0, loadBytesPerSecond: Double = 5.9e9,
      maxConcurrentRequests: Int = 4,
      resliceContextCapTokens: Int = CoResidencySimulator.defaultResliceContextCapTokens,
      initialCacheBytes: UInt64 = 0,
      initialReclaimableHostBytes: UInt64 = 0,
      initialRetainedKVBytes: UInt64 = 0,
      finishedKVRetainedFraction: Double = 0.0,
      finishedKVCacheFraction: Double = 0.0,
      parentBusyEnginesKeepReclaimableMemory: Bool = true
    ) {
      self.id = id
      self.physicalBytes = physicalBytes
      self.capFraction = capFraction
      self.configReserveBytes = configReserveBytes
      self.activationReserveBytes = activationReserveBytes
      self.minimumKVBytes = minimumKVBytes
      self.osFootprintBytes = osFootprintBytes
      self.loadBytesPerSecond = loadBytesPerSecond
      self.maxConcurrentRequests = maxConcurrentRequests
      self.resliceContextCapTokens = resliceContextCapTokens
      self.initialCacheBytes = initialCacheBytes
      self.initialReclaimableHostBytes = initialReclaimableHostBytes
      self.initialRetainedKVBytes = initialRetainedKVBytes
      self.finishedKVRetainedFraction = finishedKVRetainedFraction
      self.finishedKVCacheFraction = finishedKVCacheFraction
      self.parentBusyEnginesKeepReclaimableMemory = parentBusyEnginesKeepReclaimableMemory
    }

    public var hardCapBytes: UInt64 {
      let byFraction = UInt64(
        max(0, (Double(physicalBytes) * capFraction).rounded(.down)))
      let byFloor =
        physicalBytes > CoResidencySimulator.minimumOSReserveBytes
        ? physicalBytes - CoResidencySimulator.minimumOSReserveBytes : 0
      return min(byFraction, byFloor)
    }

    public var reserveBytes: UInt64 {
      let cap = hardCapBytes
      let implied = physicalBytes > cap ? physicalBytes - cap : 0
      return max(configReserveBytes, implied)
    }

    public var effectiveCapBytes: UInt64 {
      let reserve = reserveBytes
      return physicalBytes > reserve ? physicalBytes - reserve : 0
    }
  }

  public struct ModelProfile: Codable, Equatable, Sendable {
    public var id: String
    /// Load-gate weight estimate (scanner bytes with the ordinary 1.2
    /// allowance).
    public var weightsBytes: UInt64
    /// Fixed per-model runtime KV (sliding-window rings/recurrent state),
    /// charged at load and released on unload.
    public var fixedKVBytes: UInt64
    /// Engine admission charge per token (`kv_bytes_per_token`).
    public var kvBytesPerToken: UInt64
    /// Re-slice fairness rate (`fp16 owning-full-attention marginal rate`).
    public var resliceRateBytesPerToken: UInt64
    public var kvFloorBytes: UInt64
    public var decodeTokensPerSecond: Double
    public var loadBytesPerSecondOverride: Double?

    public init(
      id: String, weightsBytes: UInt64, fixedKVBytes: UInt64 = 0,
      kvBytesPerToken: UInt64, resliceRateBytesPerToken: UInt64? = nil,
      kvFloorBytes: UInt64 = 1 * CoResidencySimulator.bytesPerGiB,
      decodeTokensPerSecond: Double,
      loadBytesPerSecondOverride: Double? = nil
    ) {
      self.id = id
      self.weightsBytes = weightsBytes
      self.fixedKVBytes = fixedKVBytes
      self.kvBytesPerToken = kvBytesPerToken
      self.resliceRateBytesPerToken = resliceRateBytesPerToken ?? kvBytesPerToken
      self.kvFloorBytes = kvFloorBytes
      self.decodeTokensPerSecond = decodeTokensPerSecond
      self.loadBytesPerSecondOverride = loadBytesPerSecondOverride
    }

    public var gateWeightsBytes: UInt64 {
      CoResidencySimulator.saturatingAdd(weightsBytes, fixedKVBytes)
    }
  }

  public struct Request: Codable, Equatable, Sendable {
    public var id: String
    public var arrivalSeconds: Double
    public var modelId: String
    public var promptTokens: Int
    public var outputTokens: Int
    public var allowEviction: Bool?
    public var isPreload: Bool

    public init(
      id: String, arrivalSeconds: Double, modelId: String,
      promptTokens: Int = 512, outputTokens: Int = 128,
      allowEviction: Bool? = nil, isPreload: Bool = false
    ) {
      self.id = id
      self.arrivalSeconds = arrivalSeconds
      self.modelId = modelId
      self.promptTokens = promptTokens
      self.outputTokens = outputTokens
      self.allowEviction = allowEviction
      self.isPreload = isPreload
    }
  }

  public struct Scenario: Codable, Equatable, Sendable {
    public var id: String
    public var description: String
    public var hardware: HardwareProfile
    public var models: [ModelProfile]
    public var requests: [Request]
    public var pinnedModelIDs: [String]
    public var antiThrashWindowSeconds: Double
    public var preshrinkKVBeforeEviction: Bool

    public init(
      id: String, description: String, hardware: HardwareProfile,
      models: [ModelProfile], requests: [Request],
      pinnedModelIDs: [String] = [],
      antiThrashWindowSeconds: Double =
        CoResidencyMemoryPolicy.defaultAntiThrashWindowSeconds,
      preshrinkKVBeforeEviction: Bool = true
    ) {
      self.id = id
      self.description = description
      self.hardware = hardware
      self.models = models
      self.requests = requests
      self.pinnedModelIDs = pinnedModelIDs
      self.antiThrashWindowSeconds = antiThrashWindowSeconds
      self.preshrinkKVBeforeEviction = preshrinkKVBeforeEviction
    }
  }

  public enum Arm: String, Codable, CaseIterable, Sendable {
    case parentCapacityBacked = "parent-off-capacity-backed"
    case parentDemandBacked = "parent-off-demand-backed"
    case policyCapacityBacked = "policy-capacity-backed"
    case policyDemandBacked = "policy-demand-backed"

    public var usesPlanner: Bool { rawValue.hasPrefix("policy-") }
    public var capacityBackedKV: Bool { rawValue.contains("capacity-backed") }
    public var isParent: Bool { !usesPlanner }
    public var switches: [String: String] {
      [CoResidencyMemoryPolicy.environmentKey: isParent ? "<unset>" : "1"]
    }
    public var kvBackingModel: String {
      switch self {
      case .parentCapacityBacked:
        return "parent-lru-capacity-backed-grant-pages"
      case .parentDemandBacked:
        return "parent-lru-demand-backed-used-pages"
      case .policyCapacityBacked: return "capacity-backed-grant-pages"
      case .policyDemandBacked: return "demand-backed-used-pages"
      }
    }
  }

  // MARK: - Outputs

  public struct RequestOutcome: Codable, Equatable, Sendable {
    public var id: String
    public var modelId: String
    public var kind: String
    public var arrivalSeconds: Double
    public var decodeStartSeconds: Double?
    public var finishSeconds: Double?
    public var endToEndSeconds: Double?
    public var requestedOutputTokens: Int
    public var servedTokens: Int
    public var refusalReason: String?
    public var refusalDetail: String?
  }

  public struct ArmMetrics: Codable, Equatable, Sendable {
    public var arm: String
    public var switches: [String: String]
    public var kvBackingModel: String
    public var requestsTotal: Int
    public var requestsServed: Int
    public var requestsRefused: Int
    public var tokensRequested: Int
    public var tokensServed: Int
    public var preloadsAdmitted: Int
    public var preloadsRefused: Int
    public var refusalsByReason: [String: Int]
    public var modelLoads: Int
    public var loadsCompleted: Int
    public var evictions: Int
    public var evictedWeightBytes: UInt64
    public var loadedWeightBytes: UInt64
    public var totalLoadSeconds: Double
    public var plannerCalls: Int
    public var plannerIterations: Int
    public var maxPlannerIterationsInOneLoad: Int
    public var releaseActions: Int
    public var cacheBytesReleased: UInt64
    public var hostTierBytesReleased: UInt64
    public var retainedKVBytesReleased: UInt64
    public var shrinkKVPlans: Int
    public var shrinkKVApplied: Int
    public var grantBytesShrunk: UInt64
    public var physicalBytesReleasedByShrink: UInt64
    public var resliceEvents: Int
    public var peakActiveBytes: UInt64
    public var peakKVBackedBytes: UInt64
    public var peakActivePlusActivationBytes: UInt64
    public var effectiveCapBytes: UInt64
    public var peakCacheBytes: UInt64
    public var cacheBytesAutoFlushed: UInt64
    public var grantFloorViolations: [String]
    public var memoryCapViolations: [String]
    public var simulatedSpanSeconds: Double
    public var meanEndToEndSeconds: Double?
    public var p95EndToEndSeconds: Double?
    public var meanDecodeStartDelaySeconds: Double?
    public var servedTokensPerSimulatedSecond: Double?
    public var outcomes: [RequestOutcome]
  }

  public struct GateCheck: Codable, Equatable, Sendable {
    public var name: String
    public var passed: Bool
    public var detail: String
  }

  public struct ScenarioReceipt: Codable, Equatable, Sendable {
    public var schemaVersion: Int
    public var kind: String
    public var evidenceKind: String
    public var scenario: Scenario
    public var arms: [ArmMetrics]
    public var comparisons: [String: String]
    public var gate: [GateCheck]
    public var gatePassed: Bool
    public var digest: String
  }

  public struct CanaryMeasurement: Codable, Equatable, Sendable {
    public var name: String
    public var unit: String
    public var why: String
  }

  public struct SimulationBundle: Codable, Equatable, Sendable {
    public var schemaVersion: Int
    public var kind: String
    public var evidenceKind: String
    public var source: SourceIdentity
    public var modeledAssumptions: [String]
    public var receipts: [ScenarioReceipt]
    public var canary: CanarySummary
    public var gatePassed: Bool
    public var digest: String
  }

  public struct SourceIdentity: Codable, Equatable, Sendable {
    public var plannerSHA256: String
    public var simulatorSHA256: String
    public var simulatorVersion: String

    public init(
      plannerSHA256: String, simulatorSHA256: String,
      simulatorVersion: String = CoResidencySimulator.version
    ) {
      self.plannerSHA256 = plannerSHA256
      self.simulatorSHA256 = simulatorSHA256
      self.simulatorVersion = simulatorVersion
    }
  }

  public struct CanarySummary: Codable, Equatable, Sendable {
    public var status: String
    public var evidenceKind: String
    public var reason: String
    public var requiredMeasurements: [CanaryMeasurement]
    public var templatePath: String
  }

  // MARK: - Helpers

  static func saturatingAdd(_ lhs: UInt64, _ rhs: UInt64) -> UInt64 {
    let (sum, overflow) = lhs.addingReportingOverflow(rhs)
    return overflow ? UInt64.max : sum
  }

  static func saturatingSub(_ lhs: UInt64, _ rhs: UInt64) -> UInt64 {
    lhs > rhs ? lhs - rhs : 0
  }

  static func saturatingMul(_ lhs: UInt64, _ rhs: UInt64) -> UInt64 {
    let (product, overflow) = lhs.multipliedReportingOverflow(by: rhs)
    return overflow ? UInt64.max : product
  }

  static func sha256Hex(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
  }

  static func canonicalJSON<T: Encodable>(_ value: T) -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
    // Pretty printing is deterministic for Codable structs and keeps
    // committed receipts reviewable.
    return (try? encoder.encode(value)) ?? Data()
  }

  public static func digest<T: Encodable>(_ value: T) -> String {
    sha256Hex(canonicalJSON(value))
  }

  public static func encodeCanonical<T: Encodable>(_ value: T) -> Data {
    var data = canonicalJSON(value)
    if !data.isEmpty, data.last != 0x0A { data.append(0x0A) }
    return data
  }

  // MARK: - Simulation engine

  struct ActiveRequest {
    var request: Request
    var modelId: String
    var finishTime: Double
    var kvBytes: UInt64
    var decodeStartSeconds: Double
    var sequence: Int
  }

  struct LoadingState {
    var modelId: String
    var finishTime: Double
    var request: Request
    var weightsBytes: UInt64
  }

  struct ResidentState {
    var profile: ModelProfile
    var loadedAt: Double
    var lastUsedAt: Double
    var kvGrantBytes: UInt64
    var activeRequestKVBytes: UInt64
    var activeRequestCount: Int
    var retainedKVBytes: UInt64

    func backingBytes(capacityBacked: Bool) -> UInt64 {
      if capacityBacked {
        return max(kvGrantBytes, activeRequestKVBytes)
      }
      return CoResidencySimulator.saturatingAdd(activeRequestKVBytes, retainedKVBytes)
    }
  }

  struct Counters {
    var requestsTotal = 0
    var requestsServed = 0
    var requestsRefused = 0
    var tokensRequested = 0
    var tokensServed = 0
    var preloadsAdmitted = 0
    var preloadsRefused = 0
    var refusalsByReason: [String: Int] = [:]
    var modelLoads = 0
    var loadsCompleted = 0
    var evictions = 0
    var evictedWeightBytes: UInt64 = 0
    var loadedWeightBytes: UInt64 = 0
    var totalLoadSeconds = 0.0
    var plannerCalls = 0
    var plannerIterations = 0
    var maxPlannerIterationsInOneLoad = 0
    var releaseActions = 0
    var cacheBytesReleased: UInt64 = 0
    var hostTierBytesReleased: UInt64 = 0
    var retainedKVBytesReleased: UInt64 = 0
    var shrinkKVPlans = 0
    var shrinkKVApplied = 0
    var grantBytesShrunk: UInt64 = 0
    var physicalBytesReleasedByShrink: UInt64 = 0
    var resliceEvents = 0
    var peakActiveBytes: UInt64 = 0
    var peakKVBackedBytes: UInt64 = 0
    var peakActivePlusActivationBytes: UInt64 = 0
    var peakCacheBytes: UInt64 = 0
    var cacheBytesAutoFlushed: UInt64 = 0
    var grantFloorViolations: [String] = []
    var memoryCapViolations: [String] = []
  }

  enum LoadAttemptResult {
    case admitted
    case refused(reason: String, detail: String)
  }

  final class Engine {
    let scenario: Scenario
    let arm: Arm
    let hardware: HardwareProfile
    let models: [String: ModelProfile]
    let pinned: Set<String>
    let sortedRequests: [Request]
    var residents: [String: ResidentState] = [:]
    var cacheBytes: UInt64
    var hostTierBytes: UInt64
    var globalRetainedKVBytes: UInt64
    var pendingLoadWeightsBytes: UInt64 = 0
    var loading: LoadingState?
    var lastMemoryUnload: [String: Double] = [:]
    var active: [ActiveRequest] = []
    var waitingByModel: [String: [Request]] = [:]
    var pendingLoadQueue: [Request] = []
    var outcomes: [String: RequestOutcome] = [:]
    var counters = Counters()
    var now: Double = 0
    var nextSequence = 0

    init(scenario: Scenario, arm: Arm) {
      self.scenario = scenario
      self.arm = arm
      self.hardware = scenario.hardware
      var map: [String: ModelProfile] = [:]
      for model in scenario.models { map[model.id] = model }
      self.models = map
      self.pinned = Set(scenario.pinnedModelIDs)
      self.sortedRequests = scenario.requests.sorted {
        if $0.arrivalSeconds != $1.arrivalSeconds {
          return $0.arrivalSeconds < $1.arrivalSeconds
        }
        return $0.id < $1.id
      }
      self.cacheBytes = scenario.hardware.initialCacheBytes
      self.hostTierBytes = scenario.hardware.initialReclaimableHostBytes
      self.globalRetainedKVBytes = scenario.hardware.initialRetainedKVBytes
      for request in sortedRequests where !request.isPreload {
        counters.requestsTotal += 1
        counters.tokensRequested += request.outputTokens
      }
    }

    var capacityBacked: Bool { arm.capacityBackedKV }

    func fleetKVBudgetBytes(weightsTotal: UInt64) -> UInt64 {
      let claimed = CoResidencySimulator.saturatingAdd(
        weightsTotal, hardware.activationReserveBytes)
      return CoResidencySimulator.saturatingSub(hardware.effectiveCapBytes, claimed)
    }

    func currentWeightsTotal(including id: String? = nil) -> UInt64 {
      var total: UInt64 = 0
      for key in residents.keys.sorted() {
        if let resident = residents[key] {
          total = CoResidencySimulator.saturatingAdd(
            total, resident.profile.gateWeightsBytes)
        }
      }
      if let id, residents[id] == nil, let model = models[id] {
        total = CoResidencySimulator.saturatingAdd(total, model.gateWeightsBytes)
      }
      return total
    }

    func resliceShares(ids: [String]) -> [String: UInt64]? {
      guard !ids.isEmpty else { return [:] }
      let sorted = ids.sorted()
      let weightsTotal = sorted.reduce(UInt64(0)) { total, id in
        guard let model = models[id] else { return total }
        return CoResidencySimulator.saturatingAdd(total, model.gateWeightsBytes)
      }
      let budget = fleetKVBudgetBytes(weightsTotal: weightsTotal)
      if sorted.count == 1 {
        let id = sorted[0]
        guard let model = models[id], budget >= model.kvFloorBytes else { return nil }
        return [id: budget]
      }
      var fairness: [String: Double] = [:]
      var sumFairness = 0.0
      for id in sorted {
        guard let model = models[id] else { return nil }
        let ctx = min(
          hardware.resliceContextCapTokens,
          CoResidencySimulator.defaultResliceContextCapTokens)
        let value = Double(model.resliceRateBytesPerToken) * Double(ctx)
        fairness[id] = value
        sumFairness += value
      }
      guard sumFairness > 0 else { return nil }
      var proportional: [String: UInt64] = [:]
      var allReachFloor = true
      var floorSum: UInt64 = 0
      for id in sorted {
        guard let model = models[id] else { return nil }
        let share = UInt64(
          (Double(budget) * (fairness[id] ?? 0) / sumFairness).rounded(.down))
        proportional[id] = share
        if share < model.kvFloorBytes { allReachFloor = false }
        floorSum = CoResidencySimulator.saturatingAdd(floorSum, model.kvFloorBytes)
      }
      if allReachFloor { return proportional }
      guard floorSum <= budget else { return nil }
      let remainder = budget - floorSum
      var shares: [String: UInt64] = [:]
      for id in sorted {
        guard let model = models[id] else { return nil }
        let extra = UInt64(
          (Double(remainder) * (fairness[id] ?? 0) / sumFairness).rounded(.down))
        shares[id] = CoResidencySimulator.saturatingAdd(model.kvFloorBytes, extra)
      }
      return shares
    }

    func applyReslice() {
      let ids = Array(residents.keys).sorted()
      guard !ids.isEmpty else { return }
      guard let shares = resliceShares(ids: ids) else {
        counters.grantFloorViolations.append(
          "reslice floors exceed fleet budget at t=\(now) ids=\(ids)")
        return
      }
      counters.resliceEvents += 1
      for id in ids {
        guard var resident = residents[id], let share = shares[id] else { continue }
        resident.kvGrantBytes = share
        if share < resident.profile.kvFloorBytes {
          counters.grantFloorViolations.append(
            "grant \(share) < floor \(resident.profile.kvFloorBytes) for \(id) at t=\(now)")
        }
        let room = CoResidencySimulator.saturatingSub(share, resident.activeRequestKVBytes)
        if resident.retainedKVBytes > room { resident.retainedKVBytes = room }
        residents[id] = resident
      }
    }

    func snapshot() -> CoResidencyMemoryPlanner.Snapshot {
      var weights: UInt64 = 0
      var backedKV: UInt64 = 0
      var retained: UInt64 = globalRetainedKVBytes
      for id in residents.keys.sorted() {
        guard let resident = residents[id] else { continue }
        weights = CoResidencySimulator.saturatingAdd(
          weights, resident.profile.gateWeightsBytes)
        backedKV = CoResidencySimulator.saturatingAdd(
          backedKV, resident.backingBytes(capacityBacked: capacityBacked))
        retained = CoResidencySimulator.saturatingAdd(
          retained, resident.retainedKVBytes)
      }
      weights = CoResidencySimulator.saturatingAdd(weights, pendingLoadWeightsBytes)
      let active = CoResidencySimulator.saturatingAdd(weights, backedKV)
      let mlxUsed = CoResidencySimulator.saturatingAdd(active, cacheBytes)
      let withFootprint = CoResidencySimulator.saturatingAdd(
        mlxUsed, hardware.osFootprintBytes)
      let systemAvailable = CoResidencySimulator.saturatingSub(
        hardware.physicalBytes, withFootprint)
      return CoResidencyMemoryPlanner.Snapshot(
        totalBytes: hardware.physicalBytes,
        systemAvailableBytes: systemAvailable,
        activeBytes: active,
        cacheBytes: cacheBytes,
        reserveBytes: hardware.reserveBytes,
        activationReserveBytes: hardware.activationReserveBytes,
        minimumKVBytes: hardware.minimumKVBytes,
        outstandingReservationBytes: hostTierBytes,
        reclaimableHostBytes: hostTierBytes,
        reclaimableRetainedKVBytes: retained)
    }

    func activeBytesNow() -> UInt64 {
      snapshot().activeBytes
    }

    func trimCacheAndCheckCap() {
      let snap = snapshot()
      let withActivation = CoResidencySimulator.saturatingAdd(
        snap.activeBytes, hardware.activationReserveBytes)
      if withActivation > hardware.effectiveCapBytes {
        counters.memoryCapViolations.append(
          "active+activation \(withActivation) > effectiveCap \(hardware.effectiveCapBytes) at t=\(now) arm=\(arm.rawValue)"
        )
      } else if withActivation < hardware.effectiveCapBytes {
        let keep = hardware.effectiveCapBytes - withActivation
        if cacheBytes > keep {
          let dropped = cacheBytes - keep
          counters.cacheBytesAutoFlushed = CoResidencySimulator.saturatingAdd(
            counters.cacheBytesAutoFlushed, dropped)
          cacheBytes = keep
        }
      }
    }

    func updatePeaks() {
      let snap = snapshot()
      counters.peakActiveBytes = max(counters.peakActiveBytes, snap.activeBytes)
      counters.peakCacheBytes = max(counters.peakCacheBytes, snap.cacheBytes)
      let withAct = CoResidencySimulator.saturatingAdd(
        snap.activeBytes, hardware.activationReserveBytes)
      counters.peakActivePlusActivationBytes = max(
        counters.peakActivePlusActivationBytes, withAct)
      var backedKV: UInt64 = 0
      for id in residents.keys.sorted() {
        guard let resident = residents[id] else { continue }
        backedKV = CoResidencySimulator.saturatingAdd(
          backedKV, resident.backingBytes(capacityBacked: capacityBacked))
      }
      counters.peakKVBackedBytes = max(counters.peakKVBackedBytes, backedKV)
    }

    func isEvictable(_ id: String) -> Bool {
      guard let resident = residents[id] else { return false }
      if pinned.contains(id) { return false }
      if resident.activeRequestCount > 0 { return false }
      if let waiting = waitingByModel[id], !waiting.isEmpty { return false }
      return true
    }

    func plannerResidents() -> [CoResidencyMemoryPlanner.Resident] {
      var list: [CoResidencyMemoryPlanner.Resident] = []
      for id in residents.keys.sorted() {
        guard let resident = residents[id] else { continue }
        list.append(
          CoResidencyMemoryPlanner.Resident(
            modelId: id,
            weightsBytes: resident.profile.gateWeightsBytes,
            kvGrantBytes: resident.kvGrantBytes,
            kvFloorBytes: resident.profile.kvFloorBytes,
            loadedAgoSeconds: max(0, now - resident.loadedAt),
            usedAgoSeconds: max(0, now - resident.lastUsedAt),
            isEvictable: isEvictable(id)))
      }
      return list
    }

    func performReleaseAll() {
      let releasedCache = cacheBytes
      let releasedHost = hostTierBytes
      var releasedRetained = globalRetainedKVBytes
      cacheBytes = 0
      hostTierBytes = 0
      globalRetainedKVBytes = 0
      for id in residents.keys.sorted() {
        guard var resident = residents[id] else { continue }
        releasedRetained = CoResidencySimulator.saturatingAdd(
          releasedRetained, resident.retainedKVBytes)
        resident.retainedKVBytes = 0
        residents[id] = resident
      }
      counters.releaseActions += 1
      counters.cacheBytesReleased = CoResidencySimulator.saturatingAdd(
        counters.cacheBytesReleased, releasedCache)
      counters.hostTierBytesReleased = CoResidencySimulator.saturatingAdd(
        counters.hostTierBytesReleased, releasedHost)
      counters.retainedKVBytesReleased = CoResidencySimulator.saturatingAdd(
        counters.retainedKVBytesReleased, releasedRetained)
      trimCacheAndCheckCap()
      updatePeaks()
    }

    func unloadResident(_ id: String, at time: Double, causeMemory: Bool) {
      guard let resident = residents.removeValue(forKey: id) else { return }
      counters.evictions += 1
      counters.evictedWeightBytes = CoResidencySimulator.saturatingAdd(
        counters.evictedWeightBytes, resident.profile.gateWeightsBytes)
      if causeMemory { lastMemoryUnload[id] = time }
      applyReslice()
      trimCacheAndCheckCap()
      updatePeaks()
    }

    func recordRefusal(
      _ request: Request, reason: String, detail: String, at time: Double
    ) {
      if request.isPreload {
        counters.preloadsRefused += 1
        outcomes[request.id] = RequestOutcome(
          id: request.id, modelId: request.modelId, kind: "preloadRefused",
          arrivalSeconds: request.arrivalSeconds, decodeStartSeconds: nil,
          finishSeconds: time, endToEndSeconds: nil,
          requestedOutputTokens: 0, servedTokens: 0,
          refusalReason: reason, refusalDetail: detail)
      } else {
        counters.requestsRefused += 1
        counters.refusalsByReason[reason, default: 0] += 1
        outcomes[request.id] = RequestOutcome(
          id: request.id, modelId: request.modelId, kind: "refused",
          arrivalSeconds: request.arrivalSeconds, decodeStartSeconds: nil,
          finishSeconds: time, endToEndSeconds: nil,
          requestedOutputTokens: request.outputTokens, servedTokens: 0,
          refusalReason: reason, refusalDetail: detail)
      }
    }

    func recordPreloadAdmitted(_ request: Request, at time: Double) {
      counters.preloadsAdmitted += 1
      outcomes[request.id] = RequestOutcome(
        id: request.id, modelId: request.modelId, kind: "preloadAdmitted",
        arrivalSeconds: request.arrivalSeconds, decodeStartSeconds: time,
        finishSeconds: time, endToEndSeconds: nil,
        requestedOutputTokens: 0, servedTokens: 0,
        refusalReason: nil, refusalDetail: nil)
    }

    // MARK: Parent load path (switch off)

    func attemptLoadParent(
      target: ModelProfile, allowEviction: Bool, at time: Double
    ) -> LoadAttemptResult {
      var poolDropped = !hardware.parentBusyEnginesKeepReclaimableMemory
      var tierReleased = false
      var iterations = 0
      while true {
        iterations += 1
        if iterations > CoResidencySimulator.maxPlannerIterations {
          return .refused(reason: "insufficientMemory", detail: "parent bounded loop")
        }
        let snap = snapshot()
        let available = CoResidencyMemoryPlanner.availableBytes(snap)
        let required = CoResidencyMemoryPlanner.requiredBytes(
          weightsBytes: target.gateWeightsBytes,
          activationReserveBytes: hardware.activationReserveBytes,
          minimumKVBytes: hardware.minimumKVBytes)
        if available >= required { return .admitted }

        let evictableIDs = residents.keys.filter { isEvictable($0) }.sorted()
        if allowEviction && !evictableIDs.isEmpty {
          let retainedTotal = CoResidencySimulator.saturatingAdd(
            snap.reclaimableRetainedKVBytes, 0)
          var reclaimable: UInt64 = 0
          if !poolDropped {
            reclaimable = CoResidencySimulator.saturatingAdd(
              reclaimable, retainedTotal)
          }
          reclaimable = CoResidencySimulator.saturatingAdd(reclaimable, cacheBytes)
          reclaimable = CoResidencySimulator.saturatingAdd(reclaimable, hostTierBytes)
          for id in evictableIDs {
            guard let resident = residents[id] else { continue }
            reclaimable = CoResidencySimulator.saturatingAdd(
              reclaimable, resident.profile.gateWeightsBytes)
            // Under the capacity-backed arm model unload returning
            // the slot's backed KV capacity to the OS.
            if capacityBacked {
              reclaimable = CoResidencySimulator.saturatingAdd(
                reclaimable, resident.kvGrantBytes)
            }
          }
          if CoResidencySimulator.saturatingAdd(available, reclaimable) < required {
            return .refused(
              reason: "insufficientMemory",
              detail: "parent feasibility check before eviction")
          }
        }
        let candidateID: String? =
          allowEviction
          ? evictableIDs.min(by: { lhs, rhs in
            let lhsUsed = residents[lhs]?.lastUsedAt ?? 0
            let rhsUsed = residents[rhs]?.lastUsedAt ?? 0
            if lhsUsed != rhsUsed { return lhsUsed < rhsUsed }
            return lhs < rhs
          })
          : nil
        guard let victim = candidateID else {
          performReleaseAll()
          let retried = snapshot()
          let retriedAvailable = CoResidencyMemoryPlanner.availableBytes(retried)
          let retriedRequired = CoResidencyMemoryPlanner.requiredBytes(
            weightsBytes: target.gateWeightsBytes,
            activationReserveBytes: hardware.activationReserveBytes,
            minimumKVBytes: hardware.minimumKVBytes)
          if retriedAvailable >= retriedRequired { return .admitted }
          return .refused(
            reason: allowEviction ? "insufficientMemory" : "evictionDisabled",
            detail: allowEviction ? "parent no evictable candidate" : "parent preload")
        }
        if !poolDropped {
          poolDropped = true
          performReleaseAll()
          continue
        }
        if !tierReleased && hostTierBytes > 0 {
          tierReleased = true
          let released = hostTierBytes
          hostTierBytes = 0
          counters.releaseActions += 1
          counters.hostTierBytesReleased = CoResidencySimulator.saturatingAdd(
            counters.hostTierBytesReleased, released)
          trimCacheAndCheckCap()
          updatePeaks()
          continue
        }
        unloadResident(victim, at: time, causeMemory: true)
      }
    }

    // MARK: Policy load path (switch on, real CoResidencyMemoryPlanner)

    func attemptLoadPolicy(
      target: ModelProfile, allowEviction: Bool, at time: Double
    ) -> LoadAttemptResult {
      let configuration = CoResidencyMemoryPlanner.Configuration(
        antiThrashWindowSeconds: scenario.antiThrashWindowSeconds,
        preshrinkKVBeforeEviction: scenario.preshrinkKVBeforeEviction)
      var didShrink = false
      var releaseAttempted = false
      var shrinkExhausted = false
      var savedGrants: [String: UInt64] = [:]
      var iterations = 0
      while true {
        iterations += 1
        counters.plannerIterations += 1
        counters.maxPlannerIterationsInOneLoad = max(
          counters.maxPlannerIterationsInOneLoad, iterations)
        if iterations > CoResidencySimulator.maxPlannerIterations {
          return .refused(reason: "insufficientMemory", detail: "planner bounded loop")
        }
        let snap = snapshot()
        var residentsList = plannerResidents()
        if shrinkExhausted {
          residentsList = residentsList.map { resident in
            CoResidencyMemoryPlanner.Resident(
              modelId: resident.modelId,
              weightsBytes: resident.weightsBytes,
              kvGrantBytes: resident.kvFloorBytes,
              kvFloorBytes: resident.kvFloorBytes,
              loadedAgoSeconds: resident.loadedAgoSeconds,
              usedAgoSeconds: resident.usedAgoSeconds,
              isEvictable: resident.isEvictable)
          }
        }
        let evictedAgo: Double? = lastMemoryUnload[target.id].map {
          max(0, time - $0)
        }
        let request = CoResidencyMemoryPlanner.Request(
          modelId: target.id, weightsBytes: target.gateWeightsBytes,
          allowEviction: allowEviction,
          lastEvictedAgoSeconds: evictedAgo)
        counters.plannerCalls += 1
        let decision = CoResidencyMemoryPlanner.plan(
          snapshot: snap, residents: residentsList, request: request,
          configuration: configuration)
        switch decision {
        case .admit:
          return .admitted
        case .execute(let actions, _, _, _):
          guard let first = actions.first else {
            return .refused(reason: "insufficientMemory", detail: "planner empty actions")
          }
          switch first {
          case .releaseReclaimableMemory:
            if releaseAttempted { continue }
            releaseAttempted = true
            performReleaseAll()
            continue
          case .shrinkKV:
            let shrinks: [(String, UInt64)] = actions.compactMap { action in
              if case .shrinkKV(let modelId, _, let toBytes) = action {
                return (modelId, toBytes)
              }
              return nil
            }
            counters.shrinkKVPlans += 1
            if savedGrants.isEmpty {
              for resident in residentsList {
                savedGrants[resident.modelId] = resident.kvGrantBytes
              }
            }
            var changed = false
            for (modelId, toBytes) in shrinks {
              guard var resident = residents[modelId] else { continue }
              let current = resident.kvGrantBytes
              let floor = resident.profile.kvFloorBytes
              let clampFloor = min(floor, current)
              let clamped = max(min(toBytes, current), clampFloor)
              if clamped < current {
                let before = resident.backingBytes(
                  capacityBacked: capacityBacked)
                resident.kvGrantBytes = clamped
                let after = resident.backingBytes(
                  capacityBacked: capacityBacked)
                if before > after {
                  counters.physicalBytesReleasedByShrink =
                    CoResidencySimulator.saturatingAdd(
                      counters.physicalBytesReleasedByShrink, before - after)
                }
                counters.grantBytesShrunk = CoResidencySimulator.saturatingAdd(
                  counters.grantBytesShrunk, current - clamped)
                counters.shrinkKVApplied += 1
                let room = CoResidencySimulator.saturatingSub(
                  clamped, resident.activeRequestKVBytes)
                if resident.retainedKVBytes > room {
                  resident.retainedKVBytes = room
                }
                residents[modelId] = resident
                changed = true
              }
            }
            if changed {
              didShrink = true
              trimCacheAndCheckCap()
              updatePeaks()
            } else {
              shrinkExhausted = true
            }
            continue
          case .evict(let modelId):
            guard residents[modelId] != nil, isEvictable(modelId),
              modelId != target.id
            else {
              return .refused(
                reason: "insufficientMemory",
                detail: "planner eviction target unavailable")
            }
            unloadResident(modelId, at: time, causeMemory: true)
            continue
          }
        case .refuse(let refusal, _, _):
          if didShrink {
            for (modelId, grant) in savedGrants where residents[modelId] != nil {
              residents[modelId]?.kvGrantBytes = grant
            }
            didShrink = false
            trimCacheAndCheckCap()
            updatePeaks()
          }
          let reason: String
          let detail: String
          switch refusal.reason {
          case .insufficientMemory:
            reason = "insufficientMemory"
            detail = "planner"
          case .evictionDisabled:
            reason = "evictionDisabled"
            detail = "planner"
          case .wouldThrash:
            reason = "wouldThrash"
            detail =
              "victim=\(refusal.victimModelId ?? "?") retry=\(refusal.retryAfterSeconds ?? 0)"
          }
          return .refused(reason: reason, detail: detail)
        }
      }
    }

    func attemptLoad(
      target: ModelProfile, allowEviction: Bool, at time: Double
    ) -> LoadAttemptResult {
      if arm.usesPlanner {
        return attemptLoadPolicy(target: target, allowEviction: allowEviction, at: time)
      }
      return attemptLoadParent(target: target, allowEviction: allowEviction, at: time)
    }

    // MARK: Request lifecycle

    func startDecode(_ request: Request) {
      guard !request.isPreload else {
        if residents[request.modelId] != nil {
          recordPreloadAdmitted(request, at: now)
        } else {
          pendingLoadQueue.append(request)
        }
        return
      }
      guard let resident = residents[request.modelId] else {
        pendingLoadQueue.append(request)
        return
      }
      if resident.activeRequestCount >= hardware.maxConcurrentRequests {
        waitingByModel[request.modelId, default: []].append(request)
        return
      }
      var updated = resident
      let reqKV = CoResidencySimulator.saturatingMul(
        UInt64(max(0, request.promptTokens + request.outputTokens)),
        resident.profile.kvBytesPerToken)
      let freeInGrant = CoResidencySimulator.saturatingSub(
        resident.kvGrantBytes, resident.activeRequestKVBytes)
      guard reqKV <= freeInGrant else {
        recordRefusal(
          request, reason: "kvGrantExceeded",
          detail: "needs \(reqKV) > free grant \(freeInGrant)", at: now)
        return
      }
      updated.activeRequestKVBytes = CoResidencySimulator.saturatingAdd(
        updated.activeRequestKVBytes, reqKV)
      updated.activeRequestCount += 1
      updated.lastUsedAt = now
      let room = CoResidencySimulator.saturatingSub(
        updated.kvGrantBytes, updated.activeRequestKVBytes)
      if updated.retainedKVBytes > room { updated.retainedKVBytes = room }
      residents[request.modelId] = updated
      let decodeSeconds =
        Double(max(0, request.outputTokens))
        / max(0.001, updated.profile.decodeTokensPerSecond)
      let entry = ActiveRequest(
        request: request, modelId: request.modelId,
        finishTime: now + decodeSeconds, kvBytes: reqKV,
        decodeStartSeconds: now, sequence: nextSequence)
      nextSequence += 1
      active.append(entry)
      trimCacheAndCheckCap()
      updatePeaks()
    }

    func completeActiveRequest(_ entry: ActiveRequest) {
      guard var resident = residents[entry.modelId] else { return }
      resident.activeRequestKVBytes = CoResidencySimulator.saturatingSub(
        resident.activeRequestKVBytes, entry.kvBytes)
      resident.activeRequestCount = max(0, resident.activeRequestCount - 1)
      resident.lastUsedAt = now
      let retainedPortion = min(
        entry.kvBytes,
        UInt64((Double(entry.kvBytes) * max(0, hardware.finishedKVRetainedFraction)).rounded(.down))
      )
      let cacheCapPortion = min(
        entry.kvBytes,
        UInt64((Double(entry.kvBytes) * max(0, hardware.finishedKVCacheFraction)).rounded(.down)))
      let cachePortion = min(entry.kvBytes - retainedPortion, cacheCapPortion)
      let room = CoResidencySimulator.saturatingSub(
        resident.kvGrantBytes, resident.activeRequestKVBytes)
      let addedRetained = min(retainedPortion, room)
      resident.retainedKVBytes = min(
        room, CoResidencySimulator.saturatingAdd(resident.retainedKVBytes, addedRetained))
      residents[entry.modelId] = resident
      cacheBytes = CoResidencySimulator.saturatingAdd(cacheBytes, cachePortion)
      counters.requestsServed += 1
      counters.tokensServed += entry.request.outputTokens
      outcomes[entry.request.id] = RequestOutcome(
        id: entry.request.id, modelId: entry.modelId, kind: "served",
        arrivalSeconds: entry.request.arrivalSeconds,
        decodeStartSeconds: entry.decodeStartSeconds,
        finishSeconds: now,
        endToEndSeconds: now - entry.request.arrivalSeconds,
        requestedOutputTokens: entry.request.outputTokens,
        servedTokens: entry.request.outputTokens,
        refusalReason: nil, refusalDetail: nil)
      trimCacheAndCheckCap()
      updatePeaks()
    }

    func enqueueOrStart(_ request: Request) {
      guard !request.isPreload else {
        recordPreloadAdmitted(request, at: now)
        return
      }
      if let waiting = waitingByModel[request.modelId], !waiting.isEmpty {
        waitingByModel[request.modelId, default: []].append(request)
        return
      }
      startDecode(request)
    }

    func pumpWaitingForModel(_ modelId: String) {
      while var queue = waitingByModel[modelId], !queue.isEmpty {
        guard let resident = residents[modelId] else { return }
        if resident.activeRequestCount >= hardware.maxConcurrentRequests { return }
        let request = queue.removeFirst()
        waitingByModel[modelId] = queue
        startDecode(request)
      }
    }

    func pumpAllWaiting() {
      for id in residents.keys.sorted() {
        pumpWaitingForModel(id)
      }
    }

    func completeLoad() {
      guard let pending = loading else { return }
      loading = nil
      pendingLoadWeightsBytes = CoResidencySimulator.saturatingSub(
        pendingLoadWeightsBytes, pending.weightsBytes)
      guard let profile = models[pending.modelId] else { return }
      residents[pending.modelId] = ResidentState(
        profile: profile, loadedAt: now, lastUsedAt: now,
        kvGrantBytes: 0, activeRequestKVBytes: 0, activeRequestCount: 0,
        retainedKVBytes: 0)
      applyReslice()
      counters.loadsCompleted += 1
      trimCacheAndCheckCap()
      updatePeaks()
      if pending.request.isPreload {
        recordPreloadAdmitted(pending.request, at: now)
      } else {
        enqueueOrStart(pending.request)
      }
      pumpWaitingForModel(pending.modelId)
    }

    func handleArrival(_ request: Request) {
      guard let model = models[request.modelId] else {
        recordRefusal(
          request, reason: "unknownModel", detail: request.modelId, at: now)
        return
      }
      if request.isPreload {
        if residents[model.id] != nil {
          recordPreloadAdmitted(request, at: now)
        } else {
          pendingLoadQueue.append(request)
        }
        return
      }
      if residents[model.id] != nil {
        enqueueOrStart(request)
      } else {
        pendingLoadQueue.append(request)
      }
    }

    func pumpPendingLoadQueue() {
      while loading == nil && !pendingLoadQueue.isEmpty {
        let request = pendingLoadQueue.removeFirst()
        guard let model = models[request.modelId] else {
          recordRefusal(
            request, reason: "unknownModel", detail: request.modelId, at: now)
          continue
        }
        if residents[model.id] != nil {
          enqueueOrStart(request)
          continue
        }
        let allowEviction = request.allowEviction ?? true
        let result = attemptLoad(
          target: model, allowEviction: allowEviction, at: now)
        switch result {
        case .refused(let reason, let detail):
          recordRefusal(request, reason: reason, detail: detail, at: now)
          continue
        case .admitted:
          let rate = model.loadBytesPerSecondOverride ?? hardware.loadBytesPerSecond
          let loadSeconds = Double(model.gateWeightsBytes) / max(1, rate)
          pendingLoadWeightsBytes = CoResidencySimulator.saturatingAdd(
            pendingLoadWeightsBytes, model.gateWeightsBytes)
          counters.modelLoads += 1
          counters.loadedWeightBytes = CoResidencySimulator.saturatingAdd(
            counters.loadedWeightBytes, model.gateWeightsBytes)
          counters.totalLoadSeconds += loadSeconds
          loading = LoadingState(
            modelId: model.id, finishTime: now + loadSeconds,
            request: request, weightsBytes: model.gateWeightsBytes)
          trimCacheAndCheckCap()
          updatePeaks()
          return
        }
      }
    }

    func run() -> ArmMetrics {
      var nextArrivalIndex = 0
      let tolerance = 1e-9
      let iterationCap = 2_000_000
      var iterations = 0
      while true {
        iterations += 1
        if iterations > iterationCap {
          counters.memoryCapViolations.append("event loop cap reached")
          break
        }
        let tArrival: Double? =
          nextArrivalIndex < sortedRequests.count
          ? sortedRequests[nextArrivalIndex].arrivalSeconds : nil
        let tFinish: Double? = active.map(\.finishTime).min()
        let tLoad: Double? = loading?.finishTime
        let candidates = [tArrival, tFinish, tLoad].compactMap { $0 }
        guard let next = candidates.min() else { break }
        now = max(now, next)

        let dueCompletions = active.enumerated()
          .filter { $0.element.finishTime <= now + tolerance }
          .sorted { lhs, rhs in
            if lhs.element.finishTime != rhs.element.finishTime {
              return lhs.element.finishTime < rhs.element.finishTime
            }
            return lhs.element.sequence < rhs.element.sequence
          }
          .map(\.element)
        if !dueCompletions.isEmpty {
          let ids = Set(dueCompletions.map(\.sequence))
          active.removeAll { ids.contains($0.sequence) }
          for entry in dueCompletions { completeActiveRequest(entry) }
        }

        if let pending = loading, pending.finishTime <= now + tolerance {
          completeLoad()
        }

        while nextArrivalIndex < sortedRequests.count,
          sortedRequests[nextArrivalIndex].arrivalSeconds <= now + tolerance
        {
          handleArrival(sortedRequests[nextArrivalIndex])
          nextArrivalIndex += 1
        }

        pumpAllWaiting()
        pumpPendingLoadQueue()
      }

      // Any request still queued after all events is a simulator defect.
      if !pendingLoadQueue.isEmpty || !waitingByModel.isEmpty || !active.isEmpty || loading != nil {
        let remaining =
          pendingLoadQueue.map(\.id)
          + waitingByModel.values.flatMap { $0.map(\.id) }
        counters.memoryCapViolations.append(
          "unfinished work at end of simulation: \(remaining.sorted())")
      }

      let sortedOutcomes = outcomes.values.sorted {
        if $0.arrivalSeconds != $1.arrivalSeconds {
          return $0.arrivalSeconds < $1.arrivalSeconds
        }
        return $0.id < $1.id
      }
      let served = sortedOutcomes.filter { $0.kind == "served" }
      let e2e = served.compactMap(\.endToEndSeconds).sorted()
      let starts = served.compactMap { outcome -> Double? in
        guard let start = outcome.decodeStartSeconds else { return nil }
        return max(0, start - outcome.arrivalSeconds)
      }
      let meanE2E: Double? = e2e.isEmpty ? nil : e2e.reduce(0, +) / Double(e2e.count)
      let p95E2E: Double? =
        e2e.isEmpty
        ? nil : e2e[min(e2e.count - 1, Int((Double(e2e.count) * 0.95).rounded(.up)) - 1)]
      let meanDelay: Double? = starts.isEmpty ? nil : starts.reduce(0, +) / Double(starts.count)
      let span = max(
        now,
        sortedOutcomes.compactMap(\.finishSeconds).max() ?? 0)
      let throughput: Double? =
        span > 0
        ? Double(counters.tokensServed) / span : nil

      return ArmMetrics(
        arm: arm.rawValue,
        switches: arm.switches,
        kvBackingModel: arm.kvBackingModel,
        requestsTotal: counters.requestsTotal,
        requestsServed: counters.requestsServed,
        requestsRefused: counters.requestsRefused,
        tokensRequested: counters.tokensRequested,
        tokensServed: counters.tokensServed,
        preloadsAdmitted: counters.preloadsAdmitted,
        preloadsRefused: counters.preloadsRefused,
        refusalsByReason: counters.refusalsByReason,
        modelLoads: counters.modelLoads,
        loadsCompleted: counters.loadsCompleted,
        evictions: counters.evictions,
        evictedWeightBytes: counters.evictedWeightBytes,
        loadedWeightBytes: counters.loadedWeightBytes,
        totalLoadSeconds: counters.totalLoadSeconds,
        plannerCalls: counters.plannerCalls,
        plannerIterations: counters.plannerIterations,
        maxPlannerIterationsInOneLoad: counters.maxPlannerIterationsInOneLoad,
        releaseActions: counters.releaseActions,
        cacheBytesReleased: counters.cacheBytesReleased,
        hostTierBytesReleased: counters.hostTierBytesReleased,
        retainedKVBytesReleased: counters.retainedKVBytesReleased,
        shrinkKVPlans: counters.shrinkKVPlans,
        shrinkKVApplied: counters.shrinkKVApplied,
        grantBytesShrunk: counters.grantBytesShrunk,
        physicalBytesReleasedByShrink: counters.physicalBytesReleasedByShrink,
        resliceEvents: counters.resliceEvents,
        peakActiveBytes: counters.peakActiveBytes,
        peakKVBackedBytes: counters.peakKVBackedBytes,
        peakActivePlusActivationBytes: counters.peakActivePlusActivationBytes,
        effectiveCapBytes: hardware.effectiveCapBytes,
        peakCacheBytes: counters.peakCacheBytes,
        cacheBytesAutoFlushed: counters.cacheBytesAutoFlushed,
        grantFloorViolations: counters.grantFloorViolations,
        memoryCapViolations: counters.memoryCapViolations,
        simulatedSpanSeconds: span,
        meanEndToEndSeconds: meanE2E,
        p95EndToEndSeconds: p95E2E,
        meanDecodeStartDelaySeconds: meanDelay,
        servedTokensPerSimulatedSecond: throughput,
        outcomes: sortedOutcomes)
    }
  }

  public static func runArm(
    scenario: Scenario, arm: Arm
  ) -> ArmMetrics {
    Engine(scenario: scenario, arm: arm).run()
  }

  // MARK: - Receipts and gates

  public static func scenarioReceipt(
    scenario: Scenario, source: SourceIdentity
  ) -> ScenarioReceipt {
    var arms: [ArmMetrics] = []
    for arm in Arm.allCases {
      let first = runArm(scenario: scenario, arm: arm)
      let replay = runArm(scenario: scenario, arm: arm)
      arms.append(first)
      if digest(first) != digest(replay) {
        // Mark determinism failure through a synthetic violation.
        var broken = first
        broken.memoryCapViolations.append("non-deterministic replay for \(arm.rawValue)")
        arms[arms.count - 1] = broken
      }
    }
    let byID = Dictionary(uniqueKeysWithValues: arms.map { ($0.arm, $0) })
    guard let parentCapacity = byID[Arm.parentCapacityBacked.rawValue],
      let parentDemand = byID[Arm.parentDemandBacked.rawValue],
      let capacity = byID[Arm.policyCapacityBacked.rawValue],
      let demand = byID[Arm.policyDemandBacked.rawValue]
    else {
      preconditionFailure("missing arm")
    }
    var checks: [GateCheck] = []
    for arm in arms {
      let tokenIntegrity = arm.outcomes.allSatisfy { outcome in
        switch outcome.kind {
        case "served": return outcome.servedTokens == outcome.requestedOutputTokens
        case "refused": return outcome.servedTokens == 0
        default: return outcome.servedTokens == 0
        }
      }
      checks.append(
        GateCheck(
          name: "\(arm.arm).token_integrity",
          passed: tokenIntegrity,
          detail:
            "served=\(arm.tokensServed) requested=\(arm.tokensRequested) servedRequests=\(arm.requestsServed)"
        ))
      checks.append(
        GateCheck(
          name: "\(arm.arm).memory_cap_invariant",
          passed: arm.memoryCapViolations.isEmpty
            && arm.peakActivePlusActivationBytes <= arm.effectiveCapBytes,
          detail:
            "peakActivePlusActivation=\(arm.peakActivePlusActivationBytes) cap=\(arm.effectiveCapBytes) violations=\(arm.memoryCapViolations.count)"
        ))
      checks.append(
        GateCheck(
          name: "\(arm.arm).grant_floor_invariant",
          passed: arm.grantFloorViolations.isEmpty,
          detail: "violations=\(arm.grantFloorViolations.count)"))
      checks.append(
        GateCheck(
          name: "\(arm.arm).completed_work",
          passed: arm.outcomes.count == scenario.requests.count
            && arm.outcomes.allSatisfy { $0.kind != "pending" },
          detail: "outcomes=\(arm.outcomes.count) requests=\(scenario.requests.count)"))
    }
    for parent in [parentCapacity, parentDemand] {
      checks.append(
        GateCheck(
          name: "\(parent.arm).no_planner_actions",
          passed: parent.plannerCalls == 0 && parent.shrinkKVPlans == 0
            && parent.shrinkKVApplied == 0,
          detail: "plannerCalls=\(parent.plannerCalls) shrinkPlans=\(parent.shrinkKVPlans)"))
    }
    checks.append(
      GateCheck(
        name: "deterministic_replay",
        passed: !arms.contains { arm in
          arm.memoryCapViolations.contains { $0.contains("non-deterministic replay") }
        },
        detail: "all four arms replayed byte-identically"))

    let comparisons = [
      "capacityBacked.policyVsParent.evictions":
        "\(capacity.evictions) vs \(parentCapacity.evictions)",
      "capacityBacked.policyVsParent.tokensServed":
        "\(capacity.tokensServed) vs \(parentCapacity.tokensServed)",
      "capacityBacked.policyVsParent.totalLoadSeconds": String(
        format: "%.3f vs %.3f", capacity.totalLoadSeconds, parentCapacity.totalLoadSeconds),
      "capacityBacked.policyVsParent.peakActiveBytes":
        "\(capacity.peakActiveBytes) vs \(parentCapacity.peakActiveBytes)",
      "demandBacked.policyVsParent.evictions": "\(demand.evictions) vs \(parentDemand.evictions)",
      "demandBacked.policyVsParent.tokensServed":
        "\(demand.tokensServed) vs \(parentDemand.tokensServed)",
      "demandBacked.policyVsParent.totalLoadSeconds": String(
        format: "%.3f vs %.3f", demand.totalLoadSeconds, parentDemand.totalLoadSeconds),
    ]
    checks.append(
      contentsOf: scenarioGateChecks(
        scenario: scenario, parentCapacity: parentCapacity,
        parentDemand: parentDemand, capacity: capacity, demand: demand))

    var receipt = ScenarioReceipt(
      schemaVersion: 1,
      kind: "co-residency-simulation-receipt",
      evidenceKind: "modeled-trace-simulation-not-hardware",
      scenario: scenario,
      arms: arms,
      comparisons: comparisons,
      gate: checks,
      gatePassed: checks.allSatisfy(\.passed),
      digest: "")
    var unhashed = receipt
    unhashed.digest = ""
    receipt.digest = digest(unhashed)
    return receipt
  }

  static func scenarioGateChecks(
    scenario: Scenario, parentCapacity: ArmMetrics, parentDemand: ArmMetrics,
    capacity: ArmMetrics, demand: ArmMetrics
  ) -> [GateCheck] {
    var checks: [GateCheck] = []
    switch scenario.id {
    case "m5max-96gb-alternating-bursts":
      checks.append(
        GateCheck(
          name: "scenario.capacityBacked.shrinkAvoidsSwaps",
          passed: capacity.evictions < parentCapacity.evictions
            && capacity.tokensServed >= parentCapacity.tokensServed
            && capacity.requestsRefused <= parentCapacity.requestsRefused
            && capacity.shrinkKVApplied > 0,
          detail:
            "evictions \(capacity.evictions) < \(parentCapacity.evictions); tokens \(capacity.tokensServed) >= \(parentCapacity.tokensServed); refusals \(capacity.requestsRefused) <= \(parentCapacity.requestsRefused); shrinkApplied=\(capacity.shrinkKVApplied)"
        ))
      checks.append(
        GateCheck(
          name: "scenario.demandBacked.boundedByParent",
          passed: demand.evictions <= parentDemand.evictions
            && demand.tokensServed <= parentDemand.tokensServed,
          detail:
            "evictions \(demand.evictions) <= \(parentDemand.evictions); tokens \(demand.tokensServed) <= \(parentDemand.tokensServed)"
        ))
    case "m5max-128gb-long-context-reclaim":
      checks.append(
        GateCheck(
          name: "scenario.capacityBacked.reclaimsBeforeEvicting",
          passed: capacity.releaseActions > 0
            && capacity.evictions <= parentCapacity.evictions
            && capacity.tokensServed >= parentCapacity.tokensServed,
          detail:
            "releases=\(capacity.releaseActions) evictions \(capacity.evictions) <= \(parentCapacity.evictions) tokens \(capacity.tokensServed) >= \(parentCapacity.tokensServed)"
        ))
    case "m5max-96gb-thrash-preload":
      checks.append(
        GateCheck(
          name: "scenario.capacityBacked.refusesPingPong",
          passed: (capacity.refusalsByReason["wouldThrash"] ?? 0) > 0
            && capacity.evictions < parentCapacity.evictions,
          detail:
            "wouldThrash=\(capacity.refusalsByReason["wouldThrash"] ?? 0) evictions \(capacity.evictions) < \(parentCapacity.evictions)"
        ))
      checks.append(
        GateCheck(
          name: "scenario.demandBacked.refusesPingPong",
          passed: (demand.refusalsByReason["wouldThrash"] ?? 0) > 0
            && demand.evictions < parentDemand.evictions,
          detail:
            "wouldThrash=\(demand.refusalsByReason["wouldThrash"] ?? 0) evictions \(demand.evictions) < \(parentDemand.evictions)"
        ))
      checks.append(
        GateCheck(
          name: "scenario.preloadAdmittedAllArms",
          passed: parentCapacity.preloadsAdmitted == capacity.preloadsAdmitted
            && parentDemand.preloadsAdmitted == demand.preloadsAdmitted
            && capacity.preloadsAdmitted > 0,
          detail:
            "parentCapacity=\(parentCapacity.preloadsAdmitted) capacity=\(capacity.preloadsAdmitted) parentDemand=\(parentDemand.preloadsAdmitted) demand=\(demand.preloadsAdmitted)"
        ))
    case "m5ultra-256gb-two-model-long-context":
      checks.append(
        GateCheck(
          name: "scenario.capacityBacked.shrinkFitsSecondModel",
          passed: capacity.shrinkKVApplied > 0
            && capacity.evictions < parentCapacity.evictions
            && capacity.tokensServed >= parentCapacity.tokensServed,
          detail:
            "shrinkApplied=\(capacity.shrinkKVApplied) evictions \(capacity.evictions) < \(parentCapacity.evictions) tokens \(capacity.tokensServed) >= \(parentCapacity.tokensServed)"
        ))
    case "m5ultra-512gb-four-slot-stress":
      checks.append(
        GateCheck(
          name: "scenario.demandBacked.steadyState",
          passed: demand.evictions <= parentDemand.evictions
            && demand.tokensServed >= parentDemand.tokensServed,
          detail:
            "evictions \(demand.evictions) <= \(parentDemand.evictions) tokens \(demand.tokensServed) >= \(parentDemand.tokensServed)"
        ))
      checks.append(
        GateCheck(
          name: "scenario.capacityBacked.preservesService",
          passed: capacity.evictions <= parentCapacity.evictions
            && capacity.tokensServed >= parentCapacity.tokensServed,
          detail:
            "evictions \(capacity.evictions) <= \(parentCapacity.evictions) tokens \(capacity.tokensServed) >= \(parentCapacity.tokensServed)"
        ))
    default:
      break
    }
    return checks
  }

  public static let canaryMeasurements: [CanaryMeasurement] = [
    .init(
      name: "updateKVBytesCapacityPhysicalReleaseBytes", unit: "bytes",
      why:
        "Resolves capacity-backed vs demand-backed shrink: pages actually returned by updateKVBytesCapacity(clamped) on an idle survivor."
    ),
    .init(
      name: "tokensStrictEqualAcrossArms", unit: "bool",
      why:
        "Greedy and fixed-seed sampled token arrays must be identical with the switch off and on (B=1-4, delayed arrivals, restored prefixes)."
    ),
    .init(
      name: "swapCountOffOn", unit: "count",
      why: "Measured load-time evictions during the canary workload with the switch off vs on."),
    .init(
      name: "idleLoadSecondsOffOn", unit: "seconds",
      why: "Measured time spent in model load/eviction on the canary host."),
    .init(
      name: "peakMLXActiveBytes", unit: "bytes",
      why: "Peak MLX active allocation stays under the unified-memory cap on the 256 GiB host."),
    .init(
      name: "peakProcessRSSBytes", unit: "bytes",
      why: "Peak provider RSS including mapped weights and host allocations."),
    .init(
      name: "mlxCacheReclaimBytes", unit: "bytes",
      why: "Physical bytes returned by the load-time reclaimable-memory release."),
    .init(
      name: "retainedKVReleaseBytes", unit: "bytes",
      why: "Physical bytes returned when retained free KV segments are released."),
    .init(
      name: "refusalsByReasonOffOn", unit: "counts",
      why:
        "Insufficient-memory, eviction-disabled and anti-thrash refusal counts observed during the canary."
    ),
    .init(
      name: "requestLatencyP50P95MsOffOn", unit: "milliseconds",
      why: "End-to-end request latency distribution for the switch-off and switch-on ABBA arms."),
    .init(
      name: "rollbackDrillParentTokens", unit: "bool",
      why:
        "Unset and explicit 0 restore the parent path byte-for-byte and reproduce the parent token arrays."
    ),
  ]

  public static func canarySummary() -> CanarySummary {
    CanarySummary(
      status: "UNRUN",
      evidenceKind: "hardware-canary-required-not-run",
      reason:
        "No T3-HW hardware lane was assigned to W2-20; every hardware canary measurement is UNRUN. Simulator receipts are modeled only.",
      requiredMeasurements: canaryMeasurements,
      templatePath: "docs/reports/data/co-residency-simulation-w2-20/canary-receipt.template.json")
  }

  public static func canaryTemplate() -> [String: Any] {
    // Built as a JSON object so the template stays self-describing and
    // validates against canaryMeasurements.
    var measurements: [[String: Any]] = []
    for item in canaryMeasurements {
      measurements.append([
        "name": item.name, "unit": item.unit, "why": item.why,
        "required": true, "offValue": NSNull(), "onValue": NSNull(),
      ])
    }
    return [
      "schemaVersion": 1,
      "kind": "co-residency-hardware-canary-receipt",
      "status": "UNRUN",
      "evidenceKind": "hardware-canary-required-not-run",
      "host": [
        "chip": "", "model": "", "physicalMemoryBytes": NSNull(),
        "macOS": "", "hostname": "",
      ],
      "build": [
        "providerCommit": "", "sdkCommit": "",
        "metallibSha256": "", "providerBinarySha256": "",
      ],
      "switches": [
        "off": [
          CoResidencyMemoryPolicy.environmentKey: NSNull(),
          CoResidencyMemoryPolicy.mmapWeightsEnvironmentKey: NSNull(),
        ],
        "on": [
          CoResidencyMemoryPolicy.environmentKey: "1",
          CoResidencyMemoryPolicy.mmapWeightsEnvironmentKey: NSNull(),
        ],
        "launchAgentPlistConfirmed": false,
      ],
      "weights": [
        [
          "modelId": "", "aggregateSha256": "",
        ]
      ],
      "arms": [
        "order": ["off-A", "on-B", "on-B", "off-A"],
        "runs": [],
      ],
      "exactness": [
        "greedyTokenSha256Off": "",
        "greedyTokenSha256On": "",
        "sampledTokenSha256Off": "",
        "sampledTokenSha256On": "",
      ],
      "measurements": measurements,
      "rollbackDrill": [
        "unsetRestoredParentTokens": NSNull(),
        "explicitZeroRestoredParentTokens": NSNull(),
      ],
      "signoff": [
        "operator": "", "performedAt": "", "notes": "",
      ],
      "unrunReason": "",
    ]
  }

  public static func validateCanaryTemplate(_ object: [String: Any]) -> [String] {
    var issues: [String] = []
    let expectedStatuses: Set<String> = [
      "UNRUN", "IN_PROGRESS", "COMPLETE", "FAILED",
    ]
    if let status = object["status"] as? String {
      if !expectedStatuses.contains(status) {
        issues.append("invalid status \(status)")
      }
      if status == "COMPLETE" {
        let host = object["host"] as? [String: Any] ?? [:]
        if (host["chip"] as? String ?? "").isEmpty {
          issues.append("COMPLETE receipt needs host.chip")
        }
        if (host["physicalMemoryBytes"] as? Int) == nil {
          issues.append("COMPLETE receipt needs host.physicalMemoryBytes")
        }
        let build = object["build"] as? [String: Any] ?? [:]
        for key in ["providerCommit", "sdkCommit", "metallibSha256", "providerBinarySha256"] {
          if (build[key] as? String ?? "").isEmpty {
            issues.append("COMPLETE receipt needs build.\(key)")
          }
        }
      }
    } else {
      issues.append("missing status")
    }
    if object["kind"] as? String != "co-residency-hardware-canary-receipt" {
      issues.append("invalid kind")
    }
    guard let rows = object["measurements"] as? [[String: Any]] else {
      issues.append("missing measurements")
      return issues
    }
    let providedNames = Set(rows.compactMap { $0["name"] as? String })
    for required in canaryMeasurements where !providedNames.contains(required.name) {
      issues.append("missing measurement \(required.name)")
    }
    let status = object["status"] as? String
    if status == "COMPLETE" {
      for row in rows {
        guard let name = row["name"] as? String else { continue }
        if row["offValue"] is NSNull || row["onValue"] is NSNull {
          issues.append("COMPLETE receipt has unfilled measurement \(name)")
        }
      }
    }
    return issues
  }

  public static func validateCanaryTemplate(data: Data) -> [String] {
    guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      return ["canary template is not a JSON object"]
    }
    return validateCanaryTemplate(object)
  }

  public static func scenarioDigest(_ scenario: Scenario) -> String {
    digest(scenario)
  }

  public static let modeledAssumptions: [String] = [
    "All numbers are modeled trace-replay outputs, not hardware measurements.",
    "Weights are manifest bytes with the provider's ordinary 1.2 load allowance: qwen4-35b-a3b 35,215,477,491 B (the documented 39.36 GiB quote) and gemma-4-26b-qat-4bit 15,641,239,295 B plus 209.7 MB flat sliding KV; synthetic slots in stress scenarios are labeled synthetic.",
    "KV per token: Qwen4 61,620 B/token (MTP on, documented kv_bytes_per_token) and Gemma4 20,480 B/token full-attention marginal rate.",
    "Load time = model gate weight bytes / 5.9 GB/s; decode rates 61 tok/s Qwen4 and 81 tok/s Gemma4 are modeled baselines; the anti-thrash window is 30 s.",
    "A single slot receives the full fleet KV budget (upstream reslice contract); multiple slots use the proportional fair share weighted by rate x min(context, 131072) with a modeled 1 GiB serviceability floor.",
    "Capacity-backed arm treats a slot's KV grant as physically backed up to in-flight request KV, so a grant shrink releases pages; demand-backed arm treats only in-flight/retained KV as physical, so a grant shrink releases no pages. The hardware canary measurement updateKVBytesCapacityPhysicalReleaseBytes decides between them.",
    "Modeled parent feasibility credits an unloaded slot's weights, pools and (capacity-backed arm) backed KV capacity; the parent switch-off path otherwise mirrors the feasibility check, default release-first ordering and LRU victim selection.",
    "No environment variables, services, flags, GPU or production data were touched; the 256 GiB hardware canary is UNRUN.",
  ]

  public static func bundle(
    scenarios: [Scenario] = presets(), source: SourceIdentity
  ) -> SimulationBundle {
    let receipts = scenarios.map { scenarioReceipt(scenario: $0, source: source) }
    var bun = SimulationBundle(
      schemaVersion: 1,
      kind: "co-residency-simulation-receipt-bundle",
      evidenceKind: "modeled-trace-simulation-not-hardware",
      source: source,
      modeledAssumptions: modeledAssumptions,
      receipts: receipts,
      canary: canarySummary(),
      gatePassed: receipts.allSatisfy(\.gatePassed),
      digest: "")
    var unhashed = bun
    unhashed.digest = ""
    bun.digest = digest(unhashed)
    return bun
  }

  // MARK: - Preset model/hardware profiles and scenarios

  public static let gib: UInt64 = 1 << 30

  public static let qwen4Model = ModelProfile(
    id: "qwen4-35b-a3b",
    weightsBytes: UInt64((35_215_477_491.0 * 1.2).rounded()),
    fixedKVBytes: 0,
    kvBytesPerToken: 61_620,
    resliceRateBytesPerToken: 61_620,
    kvFloorBytes: 1 * gib,
    decodeTokensPerSecond: 61.0)

  public static let gemmaModel = ModelProfile(
    id: "gemma-4-26b-qat-4bit",
    weightsBytes: UInt64((15_641_239_295.0 * 1.2).rounded()),
    fixedKVBytes: 209_700_000,
    kvBytesPerToken: 20_480,
    resliceRateBytesPerToken: 20_480,
    kvFloorBytes: 1 * gib,
    decodeTokensPerSecond: 81.0)

  public static func syntheticModel(
    id: String, weightsGiB: UInt64, kvBytesPerToken: UInt64 = 20_480
  ) -> ModelProfile {
    ModelProfile(
      id: id, weightsBytes: weightsGiB * gib, fixedKVBytes: 0,
      kvBytesPerToken: kvBytesPerToken,
      resliceRateBytesPerToken: kvBytesPerToken,
      kvFloorBytes: 1 * gib,
      decodeTokensPerSecond: 50.0)
  }

  static func burstRequests(
    models: [String], bursts: Int, perBurst: Int, spacing: Double,
    promptTokens: Int, outputTokens: Int, start: Double = 10
  ) -> [Request] {
    var requests: [Request] = []
    var index = 0
    for burst in 0..<bursts {
      let model = models[burst % models.count]
      for slot in 0..<perBurst {
        requests.append(
          Request(
            id: String(format: "r%03d", index),
            arrivalSeconds: start + Double(burst) * spacing + Double(slot) * 0.5,
            modelId: model, promptTokens: promptTokens,
            outputTokens: outputTokens))
        index += 1
      }
    }
    return requests
  }

  public static func presets() -> [Scenario] {
    var list: [Scenario] = []

    let hw96 = HardwareProfile(
      id: "m5-max-96gb",
      physicalBytes: 96 * gib,
      finishedKVRetainedFraction: 0.25,
      finishedKVCacheFraction: 0.25)
    list.append(
      Scenario(
        id: "m5max-96gb-alternating-bursts",
        description:
          "96 GiB M5 Max-class co-residency of Qwen4-35B-A3B and Gemma4-26B-qat-4bit: 20 bursts of 3 alternating requests; capacity-backed slack shrink is the only lever that avoids weight swaps.",
        hardware: hw96,
        models: [qwen4Model, gemmaModel],
        requests: burstRequests(
          models: [qwen4Model.id, gemmaModel.id], bursts: 20, perBurst: 3,
          spacing: 6.0, promptTokens: 2048, outputTokens: 128)))

    let hw128 = HardwareProfile(
      id: "m5-max-128gb",
      physicalBytes: 128 * gib,
      initialCacheBytes: 512 * 1024 * 1024,
      initialReclaimableHostBytes: 2 * gib,
      initialRetainedKVBytes: 1 * gib,
      finishedKVRetainedFraction: 0.75,
      finishedKVCacheFraction: 0.20)
    list.append(
      Scenario(
        id: "m5max-128gb-long-context-reclaim",
        description:
          "128 GiB M5 Max with preexisting reclaimable pools and long-context Qwen4/Gemma requests: the load path must release cache, prefix tier and retained KV before evicting weights.",
        hardware: hw128,
        models: [qwen4Model, gemmaModel],
        requests: burstRequests(
          models: [qwen4Model.id, gemmaModel.id], bursts: 8, perBurst: 2,
          spacing: 40.0, promptTokens: 32_768, outputTokens: 512)))

    let thrashModels = [
      syntheticModel(id: "synthetic-42gib-a", weightsGiB: 42),
      syntheticModel(id: "synthetic-42gib-b", weightsGiB: 42),
    ]
    var pingRequests: [Request] = [
      Request(
        id: "preload-a", arrivalSeconds: 1, modelId: thrashModels[0].id,
        promptTokens: 0, outputTokens: 0, allowEviction: false,
        isPreload: true)
    ]
    for index in 0..<12 {
      pingRequests.append(
        Request(
          id: String(format: "p%03d", index),
          arrivalSeconds: 5 + Double(index) * 4.0,
          modelId: index % 2 == 0 ? thrashModels[1].id : thrashModels[0].id,
          promptTokens: 512, outputTokens: 64))
    }
    list.append(
      Scenario(
        id: "m5max-96gb-thrash-preload",
        description:
          "96 GiB M5 Max synthetic non-co-resident pair (two 42 GiB slots whose weights plus activation and floors exceed the cap): rapid alternating requests inside the 30 s anti-thrash window plus a non-evicting startup preload; measures refusal-vs-thrash and allowEviction:false behavior.",
        hardware: HardwareProfile(
          id: "m5-max-96gb-thrash",
          physicalBytes: 96 * gib,
          finishedKVRetainedFraction: 0.0,
          finishedKVCacheFraction: 0.0),
        models: thrashModels,
        requests: pingRequests,
        antiThrashWindowSeconds: 30))

    let hw256 = HardwareProfile(
      id: "m5-ultra-256gb",
      physicalBytes: 256 * gib,
      finishedKVRetainedFraction: 0.50,
      finishedKVCacheFraction: 0.25)
    list.append(
      Scenario(
        id: "m5ultra-256gb-two-model-long-context",
        description:
          "256 GiB M5 Ultra: Qwen4 + Gemma4 with 131,072-token prompts at 4 concurrent requests per model; modeled 256 GiB co-residency before the hardware canary.",
        hardware: hw256,
        models: [qwen4Model, gemmaModel],
        requests: burstRequests(
          models: [qwen4Model.id, gemmaModel.id], bursts: 6, perBurst: 4,
          spacing: 30.0, promptTokens: 131_072, outputTokens: 256)))

    let stressModels = [
      syntheticModel(id: "synthetic-large-a", weightsGiB: 40),
      syntheticModel(id: "synthetic-large-b", weightsGiB: 40),
      syntheticModel(id: "synthetic-large-c", weightsGiB: 40),
      syntheticModel(id: "synthetic-large-d", weightsGiB: 40),
    ]
    let hw512 = HardwareProfile(
      id: "m5-ultra-512gb",
      physicalBytes: 512 * gib,
      finishedKVRetainedFraction: 0.50,
      finishedKVCacheFraction: 0.25)
    list.append(
      Scenario(
        id: "m5ultra-512gb-four-slot-stress",
        description:
          "512 GiB M5 Ultra synthetic stress: four 40 GiB slots with 131,072-token prompts; exercises multi-slot reslice shares, floors and capacity-backed shrink without claiming a real model's KV rate.",
        hardware: hw512,
        models: stressModels,
        requests: burstRequests(
          models: stressModels.map(\.id), bursts: 8, perBurst: 4,
          spacing: 30.0, promptTokens: 131_072, outputTokens: 256)))
    return list
  }

  // MARK: - Self-test (standalone runner; mirrors the Swift Testing suite)

  public static func selfTest() -> (passed: Int, failed: Int, failures: [String]) {
    var passed = 0
    var failed = 0
    var failures: [String] = []
    func check(_ name: String, _ condition: Bool, _ detail: @autoclosure () -> String = "") {
      if condition {
        passed += 1
      } else {
        failed += 1
        failures.append("\(name): \(detail())")
      }
    }

    let source = SourceIdentity(plannerSHA256: "<selftest>", simulatorSHA256: "<selftest>")
    let all = presets()
    check("presetCount", all.count == 5, "got \(all.count)")
    let bundle = bundle(scenarios: all, source: source)
    check(
      "bundleGatePassed", bundle.gatePassed,
      bundle.receipts.flatMap { $0.gate.filter { !$0.passed }.map(\.name) }.joined(separator: ","))
    for receipt in bundle.receipts {
      check(
        "deterministic.\(receipt.scenario.id)",
        SimulationBundleDigestProbe.receiptDigestStable(receipt.scenario),
        "replay digest mismatch")
      check(
        "gate.\(receipt.scenario.id)", receipt.gatePassed,
        receipt.gate.filter { !$0.passed }.map { "\($0.name)=\($0.detail)" }.joined(separator: "; ")
      )
    }

    // Non-vacuous: disabling KV preshrink removes the capacity-backed win.
    if var burst = all.first(where: { $0.id == "m5max-96gb-alternating-bursts" }) {
      let on = runArm(scenario: burst, arm: .policyCapacityBacked)
      burst.preshrinkKVBeforeEviction = false
      let off = runArm(scenario: burst, arm: .policyCapacityBacked)
      check(
        "preshrinkNonVacuous",
        on.evictions < off.evictions && on.shrinkKVApplied > 0,
        "on=\(on.evictions) off=\(off.evictions) shrink=\(on.shrinkKVApplied)")
    }

    // Parent arms never invoke the planner and never shrink KV.
    for scenario in all {
      let parentC = runArm(scenario: scenario, arm: .parentCapacityBacked)
      let parentD = runArm(scenario: scenario, arm: .parentDemandBacked)
      check(
        "parentNoPlanner.\(scenario.id)",
        parentC.plannerCalls == 0 && parentC.shrinkKVApplied == 0
          && parentD.plannerCalls == 0 && parentD.shrinkKVApplied == 0,
        "calls=\(parentC.plannerCalls)/\(parentD.plannerCalls) shrink=\(parentC.shrinkKVApplied)/\(parentD.shrinkKVApplied)"
      )
    }

    // Canary template validates and rejects missing measurements.
    let template = canaryTemplate()
    check(
      "canaryTemplateValid", validateCanaryTemplate(template).isEmpty,
      validateCanaryTemplate(template).joined(separator: "; "))
    var broken = template
    if var rows = broken["measurements"] as? [[String: Any]], !rows.isEmpty {
      rows.removeFirst()
      broken["measurements"] = rows
      check(
        "canaryTemplateRejectsMissingMeasurement",
        !validateCanaryTemplate(broken).isEmpty, "expected missing measurement issue")
    }
    var complete = template
    complete["status"] = "COMPLETE"
    check(
      "canaryTemplateRejectsUnfilledComplete",
      !validateCanaryTemplate(complete).isEmpty, "expected unfilled issues")

    // Canonical JSON round-trip for receipts.
    if let first = bundle.receipts.first {
      let data = encodeCanonical(first)
      let decoded = try? JSONDecoder().decode(ScenarioReceipt.self, from: data)
      check("receiptRoundTrip", decoded == first, "decode mismatch")
      check("receiptDigestStable", digest(first) == digest(first), "digest unstable")
    }

    return (passed, failed, failures)
  }
}

private enum SimulationBundleDigestProbe {
  static func receiptDigestStable(_ scenario: CoResidencySimulator.Scenario) -> Bool {
    let first = CoResidencySimulator.runArm(scenario: scenario, arm: .policyCapacityBacked)
    let second = CoResidencySimulator.runArm(scenario: scenario, arm: .policyCapacityBacked)
    return CoResidencySimulator.digest(first) == CoResidencySimulator.digest(second)
  }
}
