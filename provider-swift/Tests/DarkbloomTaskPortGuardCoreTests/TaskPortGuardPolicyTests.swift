import DarkbloomTaskPortGuardCore
import Testing

@Suite("Task port guard policy")
struct TaskPortGuardPolicyTests {
    let policy = TaskPortGuardPolicy(teamID: "TEAM", protectedSigningIDs: ["io.darkbloom.provider",
                                                                         "io.darkbloom.darkbloom-cluster-worker"])

    func process(pid: Int32 = 100, version: Int32 = 1, team: String? = "TEAM", signing: String? = "io.darkbloom.provider",
                 platform: Bool = false) -> TaskPortProcess {
        TaskPortProcess(pid: pid, pidVersion: version, teamID: team, signingID: signing, isPlatformBinary: platform)
    }

    func request(_ kind: TaskPortKind = .control, _ acquisition: TaskPortAcquisition = .byPID,
                 source: TaskPortProcess, target: TaskPortProcess) -> TaskPortRequest {
        TaskPortRequest(kind: kind, acquisition: acquisition, source: source, target: target)
    }

    var requester: TaskPortProcess { process(pid: 200, team: nil, signing: "com.example.tool") }

    @Test(arguments: TaskPortKind.allCases)
    func anotherProcessAskingForTheProvidersPortIsDeniedAndNotCached(kind: TaskPortKind) {
        #expect(policy.decide(request(kind, source: requester, target: process())) == .deny)
        let worker = process(signing: "io.darkbloom.darkbloom-cluster-worker")
        #expect(policy.decide(request(kind, source: requester, target: worker)) == .deny)
    }

    @Test func anyOtherTargetIsAllowedAtOnceAndCached() {
        let others = [
            process(team: "OTHER"),
            process(team: nil),
            process(signing: "io.darkbloom.fan-helper"),
            process(signing: nil),
            // Apple's code is never ours, whatever identifier it carries.
            process(platform: true),
        ]
        for target in others {
            #expect(policy.decide(request(source: requester, target: target)) == .allowAndCache)
            #expect(policy.decide(request(.read, source: requester, target: target)) == .allowAndCache)
        }
    }

    @Test func theProviderAskingForItsOwnPortIsAllowedButNotCached() {
        let provider = process()
        #expect(policy.decide(request(source: provider, target: provider)) == .allowOnce)
        // Another instance of the same executable, or a reused pid, is another process.
        #expect(policy.decide(request(source: process(pid: 101), target: provider)) == .deny)
        #expect(policy.decide(request(source: process(version: 2), target: provider)) == .deny)
    }

    @Test func aPortReachedThroughTheTargetsOwnIdentityTokenIsAllowed() {
        #expect(policy.decide(request(.control, .identityToken, source: requester, target: process())) == .allowOnce)
        #expect(policy.decide(request(.read, .identityToken, source: requester, target: process())) == .allowOnce)
    }

    @Test func aPortReachedAsPartOfASetOrWithoutATypeIsDenied() {
        #expect(policy.decide(request(.control, .exposed, source: requester, target: process())) == .deny)
        #expect(policy.decide(request(.read, .unknown, source: requester, target: process())) == .deny)
    }

    @Test func theShippedPolicyProtectsTheProviderAndItsWorkerUnderDarkbloomsTeam() {
        let shipped = TaskPortGuardIdentity.policy
        let team = shipped.teamID
        #expect(shipped.protects(process(team: team)))
        #expect(shipped.protects(process(team: team, signing: "io.darkbloom.darkbloom-cluster-worker")))
        #expect(!shipped.protects(process(team: team, signing: TaskPortGuardIdentity.helperIdentifier)))
    }
}
