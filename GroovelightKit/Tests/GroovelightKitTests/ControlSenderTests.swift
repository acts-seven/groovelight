import Foundation
import Testing
@testable import ControlKit

struct ControlSenderTests {
    @Test func requirementNamesTheTeamAndTheGroovelightBinaries() throws {
        let requirement = try #require(ControlSenderPolicy.requirement(teamIdentifier: "MHW58UT524"))
        #expect(requirement.contains("certificate leaf[subject.OU] = \"MHW58UT524\""))
        #expect(requirement.contains("identifier \"dev.actsseven.numusic\""))
        #expect(requirement.contains("identifier \"dev.actsseven.numusic.cli\""))
    }

    @Test func adHocBuildsHaveNothingToCheck() {
        #expect(ControlSenderPolicy.requirement(teamIdentifier: nil) == nil)
        #expect(ControlSenderPolicy.requirement(teamIdentifier: "") == nil)
        // No team to compare: letting requests through keeps a debug build's own tool working.
        #expect(ControlSenderValidator(requirement: nil, check: { _, _ in false }).allows(pid: 42))
    }

    @Test func validatorChecksTheSenderAgainstItsRequirement() {
        let requirement = "identifier \"dev.actsseven.numusic.cli\""
        // The check gets the sender's pid and the requirement to test it against.
        let validator = ControlSenderValidator(requirement: requirement) { pid, sent in
            pid == 42 && sent == requirement
        }
        #expect(validator.allows(pid: 42))
        #expect(!validator.allows(pid: 7))
        #expect(!validator.allows(pid: nil))
    }

    @MainActor
    @Test func serverRefusesASenderTheValidatorRejects() throws {
        let name = "dev.actsseven.numusic.test-\(UUID().uuidString)"
        let rejecting = ControlServer(handler: { _ in ControlReply(summary: "ran") },
                                      senderValidator: ControlSenderValidator(requirement: "fake") { _, _ in false })
        #expect(rejecting.start(name: name))
        let refused = try ControlClient.send(.status, port: name)
        #expect(refused.error != nil)
        #expect(refused.summary == nil)
        rejecting.stop()

        let accepting = ControlServer(handler: { _ in ControlReply(summary: "ran") },
                                      senderValidator: ControlSenderValidator(requirement: "fake") { _, _ in true })
        #expect(accepting.start(name: name + ".2"))
        defer { accepting.stop() }
        #expect(try ControlClient.send(.status, port: name + ".2").summary == "ran")
    }
}
