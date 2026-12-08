import Testing
@testable import StaveCore

struct SettingsOpenRequestTests {
    @Test func chosenAfterLaunchOpensAtOnce() {
        let step = SettingsOpenRequest().chosen(launchCompleted: true)
        #expect(step.action == .openNow)
        #expect(!step.request.isPending)
    }

    @Test func chosenDuringTheOpenWaits() {
        let step = SettingsOpenRequest().chosen(launchCompleted: false)
        #expect(step.action == .wait)
        #expect(step.request.isPending)
    }

    @Test func chosenManyTimesDuringTheOpenOpensOnce() {
        let twice = SettingsOpenRequest().chosen(launchCompleted: false).request.chosen(launchCompleted: false).request
        let done = twice.launchCompleted()
        #expect(done.action == .openNow)
        #expect(!done.request.isPending)
        #expect(done.request.launchCompleted().action == .none)
    }

    @Test func aFailedLaunchDropsTheRequest() {
        let waiting = SettingsOpenRequest().chosen(launchCompleted: false).request
        #expect(!waiting.launchFailed().isPending)
    }

    @Test func nothingWaitingMeansNothingHappensWhenLaunchCompletes() {
        #expect(SettingsOpenRequest().launchCompleted().action == .none)
    }
}
