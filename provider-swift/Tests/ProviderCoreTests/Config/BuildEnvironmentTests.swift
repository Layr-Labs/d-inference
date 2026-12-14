import DarkbloomClusterRemote
import Foundation
import Testing

@testable import ProviderCore

@Suite("Build environment defaults")
struct BuildEnvironmentTests {
    /// A plain build of master is a prod build (on the dev branch it is a dev build). DARKBLOOM_RELEASE_ENVIRONMENT,
    /// read by Package.swift when the tests are built, selects another: CI builds prod, the identity the provider
    /// suites pin.
    @Test func plainBuildsTakeTheBranchDefault() throws {
        let requested = ProcessInfo.processInfo.environment["DARKBLOOM_RELEASE_ENVIRONMENT"]
            .flatMap { $0.isEmpty ? nil : $0 } ?? "prod"
        let built = try #require(BuildEnvironment(rawValue: requested))
        let coordinator = built.coordinatorWebSocketURL
        let hardware = HardwareInfo(
            machineModel: "Mac16,5", chipName: "Apple M4 Max", chipFamily: .m4, chipTier: .max,
            memoryGb: 64, memoryAvailableGb: 64,
            cpuCores: CpuCores(total: 16, performance: 12, efficiency: 4),
            gpuCores: 40, memoryBandwidthGbs: 546)
        #expect(BuildEnvironment.current == built)
        #expect(CoordinatorSettings().url == coordinator)
        #expect(ConfigManager.parse("").coordinator.url == coordinator)
        #expect(ConfigManager.parse("[coordinator]\nheartbeat_interval_secs = 5\n").coordinator.url
            == coordinator)
        #expect(ProviderConfig.defaultForHardware(hardware).coordinator.url == coordinator)
        #expect(ModelDownloader.defaultR2CDNURL == "https://models.darkbloom.ai")
    }

    @Test func devValuesPointAtDevNet() {
        #expect(BuildEnvironment.dev.coordinatorWebSocketURL == "wss://api.dev.darkbloom.dev/ws/provider")
        #expect(BuildEnvironment.dev.coordinatorHTTPURL == "https://api.dev.darkbloom.dev")
        #expect(BuildEnvironment.dev.modelCDNURL == "https://models.darkbloom.ai")
    }

    @Test func productionIdentityIsUnchanged() {
        let prod = BuildEnvironment.prod
        #expect(prod.cliName == "darkbloom")
        #expect(prod.enclaveName == "darkbloom-enclave")
        #expect(prod.appBundleName == "Darkbloom.app")
        #expect(prod.appDisplayName == "Darkbloom")
        #expect(prod.installDirectoryName == ".darkbloom")
        #expect(prod.configDirectoryName == ".config/darkbloom")
        #expect(prod.legacyConfigDirectoryNames == [".config/eigeninference"])
        #expect(prod.launchAgentLabel == "io.darkbloom.provider")
        #expect(prod.watchdogAgentLabel == "io.darkbloom.watchdog")
        #expect(prod.clusterServiceLabelPrefix == "io.darkbloom.cluster-service.")
        #expect(prod.logSubsystem == "com.darkbloom.provider")
        #expect(prod.serviceLogSubsystem == "dev.darkbloom.provider")
        #expect(prod.defaultLocalPort == 8000)
        #expect(prod.clusterPortOffset == 0)
        #expect(prod.encryptedCacheNamespace == "darkbloom")
        #expect(prod.modelRevisionRef == "main")
        #expect(prod.keychainServicePrefix == "io.darkbloom")
        #expect(BackendSettings().port == 8100)
        #expect(ConfigManager.parse("").backend.port == 8100)
        #expect(prod.installDirectory(home: URL(fileURLWithPath: "/Users/op")).path == "/Users/op/.darkbloom")
    }

    /// Keys, agent labels and the config path follow the build's environment: production's on master, DevNet's on
    /// the dev branch, where a plain build is a dev build.
    @Test func installDefaultsFollowTheBuildEnvironment() {
        let current = BuildEnvironment.current
        // The SSD cache key's second generation, kept in the key epoch's
        // keychain group: no build opens or keeps a key stored in an earlier
        // epoch (`retiredEntries`).
        #expect(KeychainWrappedKEKStorage.defaultService == "\(current.keychainServicePrefix).kv.kek.v2")
        #expect(PersistentEnclaveKey.defaultLabel == "\(current.keychainServicePrefix).provider.attestation-signing.v2")
        #expect(LaunchAgent.label == current.launchAgentLabel)
        #expect(WatchdogAgent.label == current.watchdogAgentLabel)
        let home = URL(fileURLWithPath: "/Users/op")
        #expect(ConfigManager.defaultConfigPath(home: home).path == "/Users/op/\(current.configDirectoryName)/provider.toml")
    }

    @Test func devIdentityIsSuffixed() {
        let dev = BuildEnvironment.dev
        #expect(dev.cliName == "darkbloom-dev")
        #expect(dev.enclaveName == "darkbloom-enclave-dev")
        #expect(dev.appBundleName == "Darkbloom Dev.app")
        #expect(dev.appDisplayName == "Darkbloom Dev")
        #expect(dev.installDirectoryName == ".darkbloom-dev")
        #expect(dev.configDirectoryName == ".config/darkbloom-dev")
        #expect(dev.legacyConfigDirectoryNames == [])
        #expect(dev.launchAgentLabel == "io.darkbloom.provider.dev")
        #expect(dev.watchdogAgentLabel == "io.darkbloom.watchdog.dev")
        #expect(dev.clusterServiceLabelPrefix == "io.darkbloom.cluster-service.dev.")
        #expect(dev.logSubsystem == "com.darkbloom.provider.dev")
        #expect(dev.serviceLogSubsystem == "dev.darkbloom.provider.dev")
        #expect(dev.defaultLocalPort == 8001)
        #expect(dev.clusterPortOffset == 10)
        #expect(dev.encryptedCacheNamespace == "darkbloom-dev")
        #expect(dev.modelRevisionRef == "darkbloom-dev")
        #expect(dev.keychainServicePrefix == "io.darkbloom.dev")
        #expect(dev.installDirectory(home: URL(fileURLWithPath: "/Users/op")).path == "/Users/op/.darkbloom-dev")
    }

    @Test func stagingValuesPointAtStagingDevNet() {
        #expect(BuildEnvironment.staging.coordinatorWebSocketURL == "wss://api.staging.darkbloom.dev/ws/provider")
        #expect(BuildEnvironment.staging.coordinatorHTTPURL == "https://api.staging.darkbloom.dev")
        #expect(BuildEnvironment.staging.modelCDNURL == "https://models.darkbloom.ai")
    }

    @Test func stagingIdentityIsSuffixed() {
        let staging = BuildEnvironment.staging
        #expect(staging.cliName == "darkbloom-staging")
        #expect(staging.enclaveName == "darkbloom-enclave-staging")
        #expect(staging.appBundleName == "Darkbloom Staging.app")
        #expect(staging.appDisplayName == "Darkbloom Staging")
        #expect(staging.installDirectoryName == ".darkbloom-staging")
        #expect(staging.configDirectoryName == ".config/darkbloom-staging")
        #expect(staging.legacyConfigDirectoryNames == [])
        #expect(staging.launchAgentLabel == "io.darkbloom.provider.staging")
        #expect(staging.watchdogAgentLabel == "io.darkbloom.watchdog.staging")
        #expect(staging.clusterServiceLabelPrefix == "io.darkbloom.cluster-service.staging.")
        #expect(staging.logSubsystem == "com.darkbloom.provider.staging")
        #expect(staging.serviceLogSubsystem == "dev.darkbloom.provider.staging")
        #expect(staging.defaultLocalPort == 8002)
        #expect(staging.clusterPortOffset == 20)
        #expect(staging.encryptedCacheNamespace == "darkbloom-staging")
        #expect(staging.modelRevisionRef == "darkbloom-staging")
        #expect(staging.keychainServicePrefix == "io.darkbloom.staging")
        #expect(staging.installDirectory(home: URL(fileURLWithPath: "/Users/op")).path == "/Users/op/.darkbloom-staging")
    }

    /// The pen-test build reaches only the pen-test: its coordinator and its
    /// own CDN, never the production model CDN.
    @Test func pentestValuesPointAtThePentestOnly() {
        let pentest = BuildEnvironment.pentest
        #expect(pentest.coordinatorWebSocketURL == "wss://api.pentest.darkbloom.dev/ws/provider")
        #expect(pentest.coordinatorHTTPURL == "https://api.pentest.darkbloom.dev")
        #expect(pentest.modelCDNURL == "https://cdn.pentest.darkbloom.dev")
        for other in BuildEnvironment.allCases where other != .pentest {
            #expect(URL(string: other.coordinatorHTTPURL)?.host != URL(string: pentest.coordinatorHTTPURL)?.host)
        }
    }

    @Test func pentestIdentityIsSuffixed() {
        let pentest = BuildEnvironment.pentest
        #expect(pentest.cliName == "darkbloom-pentest")
        #expect(pentest.enclaveName == "darkbloom-enclave-pentest")
        #expect(pentest.appBundleName == "Darkbloom Pentest.app")
        #expect(pentest.appDisplayName == "Darkbloom Pentest")
        #expect(pentest.installDirectoryName == ".darkbloom-pentest")
        #expect(pentest.configDirectoryName == ".config/darkbloom-pentest")
        #expect(pentest.legacyConfigDirectoryNames == [])
        #expect(pentest.launchAgentLabel == "io.darkbloom.provider.pentest")
        #expect(pentest.watchdogAgentLabel == "io.darkbloom.watchdog.pentest")
        #expect(pentest.clusterServiceLabelPrefix == "io.darkbloom.cluster-service.pentest.")
        #expect(pentest.defaultLocalPort == 8003)
        #expect(pentest.clusterPortOffset == 30)
        #expect(pentest.keychainServicePrefix == "io.darkbloom.pentest")
        #expect(pentest.installDirectory(home: URL(fileURLWithPath: "/Users/op")).path == "/Users/op/.darkbloom-pentest")
    }

    /// Production and the pen-test keep production's serving rules; dev and
    /// staging keep their developer switches.
    @Test func onlyProductionAndThePentestKeepProductionServingRules() {
        #expect(BuildEnvironment.allCases.filter(\.keepsProductionServingRules) == [.prod, .pentest])
    }

    /// The orphan sweep knows an owner by the CLI of each build environment.
    /// darkbloom-cluster cannot import the build identity, so its list is a
    /// copy; it must name exactly the identity file's CLIs.
    @Test func theOrphanSweepKnowsTheCLIOfEveryEnvironment() {
        #expect(ClusterOrphanReaper.ownerExecutableNames == Set(BuildEnvironment.allCases.map(\.cliName)))
    }

    @Test func environmentsShareNoPathPortOrLabel() {
        func identity(_ environment: BuildEnvironment) -> [String] {
            [environment.cliName, environment.enclaveName, environment.appBundleName,
             environment.installDirectoryName, environment.configDirectoryName,
             environment.launchAgentLabel, environment.watchdogAgentLabel, environment.clusterServiceLabelPrefix,
             environment.logSubsystem, environment.serviceLogSubsystem,
             environment.keychainServicePrefix, environment.encryptedCacheNamespace,
             environment.modelRevisionRef,
             String(environment.defaultLocalPort), String(environment.clusterPortOffset)]
        }
        let allIdentities = BuildEnvironment.allCases.map(identity)
        for i in allIdentities.indices {
            for j in allIdentities.indices where j > i {
                for (left, right) in zip(allIdentities[i], allIdentities[j]) {
                    #expect(left != right)
                }
            }
        }
        let paths = BuildEnvironment.allCases.flatMap {
            [$0.installDirectoryName, $0.configDirectoryName] + $0.legacyConfigDirectoryNames
        }
        #expect(Set(paths).count == paths.count)
    }

    @Test func webSocketAndHTTPFormsAgree() {
        for environment in BuildEnvironment.allCases {
            #expect(coordinatorHTTPBase(environment.coordinatorWebSocketURL) == environment.coordinatorHTTPURL)
        }
    }

    @Test func cdnResolutionOrder() {
        #expect(ModelDownloader.resolveCDNURL(
            explicit: "https://a.test/", environment: ["DARKBLOOM_R2_CDN_URL": "https://b.test"]) == "https://a.test")
        #expect(ModelDownloader.resolveCDNURL(environment: ["DARKBLOOM_R2_CDN_URL": "https://b.test/"]) == "https://b.test")
        #expect(ModelDownloader.resolveCDNURL(environment: ["DARKBLOOM_R2_CDN_URL": ""]) == ModelDownloader.defaultR2CDNURL)
        #expect(ModelDownloader.resolveCDNURL(environment: [:]) == ModelDownloader.defaultR2CDNURL)
    }
}
