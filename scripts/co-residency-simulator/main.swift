import Foundation

func argumentValue(_ flag: String, in args: [String]) -> String? {
  guard let index = args.firstIndex(of: flag), index + 1 < args.count else { return nil }
  return args[index + 1]
}

let args = Array(CommandLine.arguments.dropFirst())
let command = args.first ?? "selftest"

switch command {
case "selftest":
  let result = CoResidencySimulator.selfTest()
  for failure in result.failures {
    print("FAIL \(failure)")
  }
  print("coresidency-simulator selftest passes=\(result.passed) failures=\(result.failed)")
  exit(result.failed == 0 ? 0 : 1)

case "receipts":
  guard let outDir = argumentValue("--out", in: args) else {
    fputs("usage: receipts --out <dir> --planner-sha256 <hex> --simulator-sha256 <hex>\n", stderr)
    exit(2)
  }
  let plannerSHA = argumentValue("--planner-sha256", in: args) ?? "unknown"
  let simulatorSHA = argumentValue("--simulator-sha256", in: args) ?? "unknown"
  let source = CoResidencySimulator.SourceIdentity(
    plannerSHA256: plannerSHA, simulatorSHA256: simulatorSHA)
  let bundle = CoResidencySimulator.bundle(source: source)
  let dirURL = URL(fileURLWithPath: outDir, isDirectory: true)
  try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
  let receiptURL = dirURL.appendingPathComponent("receipts.json")
  try CoResidencySimulator.encodeCanonical(bundle).write(to: receiptURL, options: .atomic)
  let template = CoResidencySimulator.canaryTemplate()
  let templateData = try JSONSerialization.data(
    withJSONObject: template, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
  var templateWithNewline = templateData
  templateWithNewline.append(0x0A)
  let templateURL = dirURL.appendingPathComponent("canary-receipt.template.json")
  try templateWithNewline.write(to: templateURL, options: .atomic)
  let issues = CoResidencySimulator.validateCanaryTemplate(template)
  print("wrote \(receiptURL.path)")
  print("wrote \(templateURL.path)")
  print(
    "scenarios=\(bundle.receipts.count) gatePassed=\(bundle.gatePassed) canary=\(bundle.canary.status) templateIssues=\(issues.count)"
  )
  exit(bundle.gatePassed && issues.isEmpty ? 0 : 1)

case "summary":
  let scenarios = CoResidencySimulator.presets()
  for scenario in scenarios {
    let receipt = CoResidencySimulator.scenarioReceipt(
      scenario: scenario,
      source: .init(plannerSHA256: "summary", simulatorSHA256: "summary"))
    print("SCENARIO \(scenario.id) gate=\(receipt.gatePassed ? "PASS" : "FAIL")")
    for arm in receipt.arms {
      let e2e = arm.meanEndToEndSeconds.map { String(format: "%.2f", $0) } ?? "n/a"
      let delay = arm.meanDecodeStartDelaySeconds.map { String(format: "%.2f", $0) } ?? "n/a"
      print(
        "  \(arm.arm): served=\(arm.requestsServed)/\(arm.requestsTotal) refused=\(arm.requestsRefused) tokens=\(arm.tokensServed)/\(arm.tokensRequested) loads=\(arm.modelLoads) evictions=\(arm.evictions) releaseActions=\(arm.releaseActions) shrinkApplied=\(arm.shrinkKVApplied) shrinkReleasedBytes=\(arm.physicalBytesReleasedByShrink) preloads=\(arm.preloadsAdmitted)/\(arm.preloadsRefused) loadSeconds=\(String(format: "%.2f", arm.totalLoadSeconds)) meanE2E=\(e2e) meanStartDelay=\(delay) refusals=\(arm.refusalsByReason)"
      )
    }
    for failedCheck in receipt.gate where !failedCheck.passed {
      print("  FAILED_CHECK \(failedCheck.name): \(failedCheck.detail)")
    }
  }
  exit(0)

case "template":
  let template = CoResidencySimulator.canaryTemplate()
  let data = try JSONSerialization.data(
    withJSONObject: template, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
  FileHandle.standardOutput.write(data)
  FileHandle.standardOutput.write(Data([0x0A]))
  exit(0)

default:
  fputs("usage: coresidency-simulator [selftest|receipts|summary|template] ...\n", stderr)
  exit(2)
}
