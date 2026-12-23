import Foundation
import Testing
import ProviderCore
@testable import darkbloom

/// The Models page shows what the live registration carries, not only the selection.
@Test func modelRegistrationNamesWhatTheLiveRegistrationCarries() {
  let registered = DaemonState.RegisteredModels(models: ["served"], autopilotInventory: ["cached"])
  #expect(DesktopBackend.modelRegistration("served", registered: registered) == .string("routable"))
  #expect(DesktopBackend.modelRegistration("cached", registered: registered) == .string("autopilot"))
  #expect(DesktopBackend.modelRegistration("selected", registered: registered) == .string("none"))
  // No live registration, or an older daemon: unknown, never "none".
  #expect(DesktopBackend.modelRegistration("served", registered: nil) == .null)
}

@Test func desktopSnapshotMarksLocalOnlyCatalogEntriesNonNetwork() {
  let network = CatalogModel(id: "org/network", s3Name: "network", displayName: "Network", sizeGb: 8)
  let localOnly = CatalogModel(
    id: "org/local-only", s3Name: "local", displayName: "Local", sizeGb: 8,
    metadata: ["local_only": .bool(true)])
  let glimmerLocal = CatalogModel(
    id: MuseGlimmerModelPolicy.eigenLabsModelID, s3Name: "muse", displayName: "Muse Glimmer",
    sizeGb: 25, metadata: ["local_only": .bool(true)])
  let glimmerPromoted = CatalogModel(
    id: MuseGlimmerModelPolicy.catalogModelID, s3Name: "muse", displayName: "Muse Glimmer", sizeGb: 25)
  #expect(DesktopBackend.isNetworkCatalogModel(network, id: network.id))
  #expect(!DesktopBackend.isNetworkCatalogModel(nil, id: "org/disk-only"))
  #expect(!DesktopBackend.isNetworkCatalogModel(localOnly, id: localOnly.id))
  #expect(!DesktopBackend.isNetworkCatalogModel(glimmerLocal, id: glimmerLocal.id))
  // Local-only status comes strictly from catalog metadata.local_only, never a hard-coded model ID.
  #expect(DesktopBackend.isNetworkCatalogModel(glimmerPromoted, id: glimmerPromoted.id))
  #expect(DesktopBackend.isNetworkCatalogModel(
    network, id: network.id, modelType: MuseGlimmerModelPolicy.modelType))
}

/// The app gets one answer for this Mac, not the catalog's list.
@Test func desktopSnapshotSuggestsWhatTheCatalogAsksOfThisMac() {
  let mac = HardwareInfo(
    machineModel: "test", chipName: "Apple M4 Max", chipFamily: .m4, chipTier: .max, memoryGb: 128,
    memoryAvailableGb: 120, cpuCores: CpuCores(total: 16, performance: 12, efficiency: 4), gpuCores: 40,
    memoryBandwidthGbs: 546)
  let rule = JSONValue.object([
    ("chips", .array([.string("Apple M4 Max")])), ("min_memory_gb", .int(96)),
    ("until", .string(Date().addingTimeInterval(86_400).formatted(.iso8601))),
  ])
  let wanted = CatalogModel(
    id: "org/wanted", s3Name: "wanted", displayName: "Wanted", sizeGb: 20,
    metadata: ["suggested_for": .array([rule])])
  let plain = CatalogModel(id: "org/plain", s3Name: "plain", displayName: "Plain", sizeGb: 20)
  #expect(DesktopBackend.isSuggested(wanted, hardware: mac))
  #expect(!DesktopBackend.isSuggested(plain, hardware: mac))
  #expect(!DesktopBackend.isSuggested(nil, hardware: mac))
  #expect(!DesktopBackend.isSuggested(wanted, hardware: nil))
}

@Test func modelsCatalogLabelsLocalOnlyEntries() {
  let network = CatalogModel(id: "org/network", s3Name: "network", displayName: "Network", sizeGb: 8)
  let localOnly = CatalogModel(
    id: MuseGlimmerModelPolicy.eigenLabsModelID, s3Name: "muse", displayName: "Muse Glimmer 30B",
    sizeGb: 25, minRamGb: 48, metadata: ["local_only": .bool(true)])
  #expect(!Models.Catalog.catalogEntryLine(entry: network, downloaded: false).contains("(local only)"))
  let line = Models.Catalog.catalogEntryLine(entry: localOnly, downloaded: true)
  #expect(line.contains("✓"))
  #expect(line.contains("(≥ 48 GB RAM)"))
  #expect(line.contains("(local only)"))
}
