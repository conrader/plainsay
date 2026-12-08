import Foundation
import Observation
import os
import Testing
@testable import PlainsayApp

@Suite("Update controller")
struct UpdateControllerTests {
    @Test("Toggling automatic update preferences notifies Observation observers")
    @MainActor
    func automaticPreferencesTriggerObservation() {
        let driver = FakeUpdateDriver()
        let controller = UpdateController(driver: driver)

        let checksChanged = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking {
            _ = controller.automaticallyChecks
        } onChange: {
            checksChanged.withLock { $0 += 1 }
        }
        controller.automaticallyChecks = false
        #expect(checksChanged.withLock { $0 } == 1)
        #expect(!driver.automaticallyChecksForUpdates)
        #expect(!controller.automaticallyChecks)

        let installsChanged = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking {
            _ = controller.automaticallyInstalls
        } onChange: {
            installsChanged.withLock { $0 += 1 }
        }
        controller.automaticallyInstalls = false
        #expect(installsChanged.withLock { $0 } == 1)
        #expect(!driver.automaticallyDownloadsUpdates)
        #expect(!controller.automaticallyInstalls)
    }

    @Test("Check completion updates canCheck and lastCheckDescription with Observation tracking")
    @MainActor
    func checkStateAndLastCheckDateTriggerObservation() {
        let driver = FakeUpdateDriver()
        let controller = UpdateController(driver: driver)

        #expect(controller.canCheck)
        #expect(controller.lastCheckDate == nil)
        #expect(controller.lastCheckDescription == "Never")

        let canCheckChanged = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking {
            _ = controller.canCheck
        } onChange: {
            canCheckChanged.withLock { $0 += 1 }
        }
        driver.emitCanCheck(false)
        #expect(canCheckChanged.withLock { $0 } == 1)
        #expect(!controller.canCheck)

        let checkedAt = Date(timeIntervalSince1970: 1_770_000_000)
        let lastCheckChanged = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking {
            _ = controller.lastCheckDescription
        } onChange: {
            lastCheckChanged.withLock { $0 += 1 }
        }
        driver.lastUpdateCheckDate = checkedAt
        driver.emitCanCheck(true)
        #expect(lastCheckChanged.withLock { $0 } == 1)
        #expect(controller.canCheck)
        #expect(controller.lastCheckDate == checkedAt)
        #expect(controller.lastCheckDescription == checkedAt.formatted(date: .abbreviated, time: .shortened))
    }

    @Test("checkForUpdates forwards to the underlying driver only when canCheck is true")
    @MainActor
    func checkForUpdatesForwardsToDriver() {
        let driver = FakeUpdateDriver()
        let controller = UpdateController(driver: driver)

        controller.checkForUpdates()
        #expect(driver.checkCalls == 1)

        driver.emitCanCheck(false)
        controller.checkForUpdates()
        #expect(driver.checkCalls == 1)

        driver.emitCanCheck(true)
        controller.checkForUpdates()
        #expect(driver.checkCalls == 2)
    }

    @Test("Independent lastUpdateCheckDate updates trigger Observation without a canCheck transition")
    @MainActor
    func independentLastCheckDateTriggersObservation() {
        let driver = FakeUpdateDriver()
        let controller = UpdateController(driver: driver)
        let checkedAt = Date(timeIntervalSince1970: 1_780_000_000)

        let lastCheckChanged = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking {
            _ = controller.lastCheckDescription
        } onChange: {
            lastCheckChanged.withLock { $0 += 1 }
        }

        driver.emitLastUpdateCheckDate(checkedAt)
        #expect(lastCheckChanged.withLock { $0 } == 1)
        #expect(controller.lastCheckDate == checkedAt)
        #expect(controller.lastCheckDescription == checkedAt.formatted(date: .abbreviated, time: .shortened))
    }
}

@MainActor
private final class FakeUpdateDriver: UpdateDriver {
    var canCheckForUpdates = true
    var automaticallyChecksForUpdates = true
    var automaticallyDownloadsUpdates = true
    var lastUpdateCheckDate: Date?
    var checkCalls = 0
    private var canCheckHandler: (@MainActor (Bool) -> Void)?
    private var lastCheckDateHandler: (@MainActor (Date?) -> Void)?

    func checkForUpdates() {
        checkCalls += 1
    }

    func observeCanCheckForUpdates(_ onChange: @escaping @MainActor (Bool) -> Void) -> AnyObject {
        canCheckHandler = onChange
        return NSObject()
    }

    func observeLastUpdateCheckDate(_ onChange: @escaping @MainActor (Date?) -> Void) -> AnyObject {
        lastCheckDateHandler = onChange
        return NSObject()
    }

    func emitCanCheck(_ value: Bool) {
        canCheckForUpdates = value
        canCheckHandler?(value)
    }

    func emitLastUpdateCheckDate(_ date: Date?) {
        lastUpdateCheckDate = date
        lastCheckDateHandler?(date)
    }
}
