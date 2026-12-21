import Foundation
import Testing

@testable import ProviderCore

@Suite("Co-residency hardware simulator (modeled)")
struct CoResidencySimulatorTests {
  private static let source = CoResidencySimulator.SourceIdentity(
    plannerSHA256: "test", simulatorSHA256: "test")

  @Test("all modeled scenario receipts pass their gates and replay deterministically")
  func receiptsPassAndDeterministic() {
    let bundle = CoResidencySimulator.bundle(
      scenarios: CoResidencySimulator.presets(), source: Self.source)
    #expect(bundle.evidenceKind == "modeled-trace-simulation-not-hardware")
    #expect(bundle.canary.status == "UNRUN")
    #expect(
      bundle.gatePassed,
      "failed: \(bundle.receipts.flatMap { $0.gate.filter { !$0.passed }.map { "\($0.name)=\($0.detail)" } }.joined(separator: "; "))"
    )
    for receipt in bundle.receipts {
      #expect(receipt.gatePassed)
      let replay = CoResidencySimulator.scenarioReceipt(
        scenario: receipt.scenario, source: Self.source)
      #expect(replay.digest == receipt.digest)
      let decoded = try? JSONDecoder().decode(
        CoResidencySimulator.ScenarioReceipt.self,
        from: CoResidencySimulator.encodeCanonical(receipt))
      #expect(decoded == receipt)
    }
  }

  @Test("parent arms never call the planner or shrink KV")
  func parentArmsKeepParentPath() {
    for scenario in CoResidencySimulator.presets() {
      for arm in [CoResidencySimulator.Arm.parentCapacityBacked, .parentDemandBacked] {
        let metrics = CoResidencySimulator.runArm(scenario: scenario, arm: arm)
        #expect(metrics.plannerCalls == 0)
        #expect(metrics.shrinkKVPlans == 0)
        #expect(metrics.shrinkKVApplied == 0)
        #expect(metrics.switches[CoResidencyMemoryPolicy.environmentKey] == "<unset>")
      }
    }
  }

  @Test("capacity-backed shrink is non-vacuous: disabling preshrink removes the eviction win")
  func preshrinkNonVacuous() throws {
    var scenario = try #require(
      CoResidencySimulator.presets().first {
        $0.id == "m5max-96gb-alternating-bursts"
      })
    let on = CoResidencySimulator.runArm(scenario: scenario, arm: .policyCapacityBacked)
    scenario.preshrinkKVBeforeEviction = false
    let off = CoResidencySimulator.runArm(scenario: scenario, arm: .policyCapacityBacked)
    #expect(on.shrinkKVApplied > 0)
    #expect(on.evictions < off.evictions)
    #expect(on.tokensServed >= off.tokensServed)
  }

  @Test("demand-backed shrink releases no physical pages")
  func demandBackedShrinkReleasesNothing() {
    let scenario = CoResidencySimulator.presets()[0]
    let demand = CoResidencySimulator.runArm(scenario: scenario, arm: .policyDemandBacked)
    #expect(demand.physicalBytesReleasedByShrink == 0)
  }

  @Test("every served outcome emits exactly its requested tokens; refusals serve zero")
  func tokenIntegrity() {
    for scenario in CoResidencySimulator.presets() {
      for arm in CoResidencySimulator.Arm.allCases {
        let metrics = CoResidencySimulator.runArm(scenario: scenario, arm: arm)
        #expect(metrics.memoryCapViolations.isEmpty)
        #expect(metrics.grantFloorViolations.isEmpty)
        #expect(metrics.peakActivePlusActivationBytes <= metrics.effectiveCapBytes)
        let served = metrics.outcomes.filter { $0.kind == "served" }
        #expect(served.allSatisfy { $0.servedTokens == $0.requestedOutputTokens })
        #expect(served.reduce(0) { $0 + $1.servedTokens } == metrics.tokensServed)
        #expect(metrics.outcomes.count == scenario.requests.count)
      }
    }
  }

  @Test("non-co-resident pair refuses ping-pong in both policy arms")
  func antiThrashRefusesPingPong() throws {
    let scenario = try #require(
      CoResidencySimulator.presets().first {
        $0.id == "m5max-96gb-thrash-preload"
      })
    let parentC = CoResidencySimulator.runArm(
      scenario: scenario, arm: .parentCapacityBacked)
    let parentD = CoResidencySimulator.runArm(
      scenario: scenario, arm: .parentDemandBacked)
    let policyC = CoResidencySimulator.runArm(
      scenario: scenario, arm: .policyCapacityBacked)
    let policyD = CoResidencySimulator.runArm(
      scenario: scenario, arm: .policyDemandBacked)
    #expect((policyC.refusalsByReason["wouldThrash"] ?? 0) > 0)
    #expect((policyD.refusalsByReason["wouldThrash"] ?? 0) > 0)
    #expect(policyC.evictions < parentC.evictions)
    #expect(policyD.evictions < parentD.evictions)
    #expect(policyC.preloadsAdmitted == 1)
  }

  @Test("modeled 256 GiB and 512 GiB receipts stay under the unified-memory cap")
  func largeBoxCaps() throws {
    for id in [
      "m5ultra-256gb-two-model-long-context",
      "m5ultra-512gb-four-slot-stress",
    ] {
      let scenario = try #require(
        CoResidencySimulator.presets().first { $0.id == id })
      for arm in CoResidencySimulator.Arm.allCases {
        let metrics = CoResidencySimulator.runArm(scenario: scenario, arm: arm)
        #expect(metrics.memoryCapViolations.isEmpty)
        #expect(metrics.peakActivePlusActivationBytes <= metrics.effectiveCapBytes)
        #expect(metrics.tokensServed == metrics.tokensRequested)
      }
    }
  }

  @Test("canary template lists every hardware measurement unfinished and rejects missing rows")
  func canaryTemplate() throws {
    let template = CoResidencySimulator.canaryTemplate()
    #expect(CoResidencySimulator.validateCanaryTemplate(template).isEmpty)
    #expect(template["status"] as? String == "UNRUN")
    var broken = template
    var rows = try #require(broken["measurements"] as? [[String: Any]])
    rows.removeFirst()
    broken["measurements"] = rows
    #expect(!CoResidencySimulator.validateCanaryTemplate(broken).isEmpty)
    var complete = template
    complete["status"] = "COMPLETE"
    #expect(!CoResidencySimulator.validateCanaryTemplate(complete).isEmpty)
    let data = try JSONSerialization.data(withJSONObject: template, options: [.sortedKeys])
    #expect(CoResidencySimulator.validateCanaryTemplate(data: data).isEmpty)
  }
}
