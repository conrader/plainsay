import AppKit
import CoreGraphics
import Foundation
import Observation
import PlainsayCore
import Testing
@testable import PlainsayApp

struct HUDControllerTests {
    @Test(.enabled(if: CGSessionCopyCurrentDictionary() != nil, "Panel construction requires a WindowServer session"))
    @MainActor
    func panelCanJoinOtherAppsWithoutActivating() {
        _ = NSApplication.shared
        let panel = HUDController.makePanel(contentView: NSView())

        #expect(panel.styleMask.contains(.nonactivatingPanel))
        #expect(panel.collectionBehavior.contains(
            [.canJoinAllSpaces, .canJoinAllApplications, .fullScreenAuxiliary]
        ))
        #expect(panel.level == .statusBar)
        #expect(!panel.hidesOnDeactivate)
        #expect(panel.ignoresMouseEvents)
        #expect(panel.becomesKeyOnlyIfNeeded)
        #expect(!panel.canBecomeMain)
    }

    @Test func focusedFullscreenWindowTakesPriorityOverMouseOnPrimaryDisplay() {
        let primary = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let upper = CGRect(x: 0, y: 900, width: 1920, height: 1080)
        let fullscreen = CGRect(x: 0, y: -1080, width: 1920, height: 1080)
        #expect(HUDController.screenIndex(
            screenFrames: [primary, upper], focusedFrame: fullscreen,
            mouseLocation: CGPoint(x: 100, y: 100)
        ) == 1)
    }

    @Test func spanningWindowUsesDisplayWithLargestOverlap() {
        let primary = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let left = CGRect(x: -1920, y: 0, width: 1920, height: 1080)
        let window = CGRect(x: -600, y: 100, width: 800, height: 600)
        #expect(HUDController.screenIndex(
            screenFrames: [primary, left], focusedFrame: window,
            mouseLocation: CGPoint(x: 100, y: 100)
        ) == 1)
    }

    @Test(arguments: [nil, CGRect(x: -2000, y: 0, width: 800, height: 600)] as [CGRect?])
    func fallsBackToMouseWithoutAnOnscreenFocusedWindow(focusedFrame: CGRect?) {
        let primary = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let right = CGRect(x: 1440, y: 0, width: 1920, height: 1080)
        #expect(HUDController.screenIndex(
            screenFrames: [primary, right], focusedFrame: focusedFrame,
            mouseLocation: CGPoint(x: 1500, y: 100)
        ) == 1)
    }

    @Test
    @MainActor
    func observeWakesOnPropertyChangeAndTerminatesPromptlyOnCancel() async {
        let box = ObservedBox()
        let recorder = ValueRecorder<Int>()
        let task = HUDController.observe({
            box.value
        }, onChange: { value in
            recorder.values.append(value)
        })

        #expect(await waitUntil { recorder.values == [0] })

        box.value = 1
        #expect(await waitUntil { recorder.values == [0, 1] })

        box.value = 2
        #expect(await waitUntil { recorder.values == [0, 1, 2] })

        // Exercise racing cancellation with a simultaneous property mutation to
        // verify one-shot resumption (no leak and no double-resume crash).
        task.cancel()
        box.value = 3
        await task.value

        let countAfterCancel = recorder.values.count
        box.value = 4
        await Task.yield()
        #expect(recorder.values.count == countAfterCancel)
    }

    @Test
    @MainActor
    func observeDoesNotMissTransitionDuringChangeHandler() async {
        let box = ObservedBox()
        let recorder = ValueRecorder<Int>()
        let task = HUDController.observe({
            box.value
        }, onChange: { value in
            recorder.values.append(value)
            if value == 0 {
                box.value = 1
            }
        })

        #expect(await waitUntil { recorder.values == [0, 1] })

        task.cancel()
        await task.value
        #expect(recorder.values == [0, 1])
    }

    @Test
    @MainActor
    func observeDoesNotRetainTargetStrongly() async {
        var box: ObservedBox? = ObservedBox()
        let isAlive = { [weak box] in box != nil }
        let recorder = ValueRecorder<Int>()
        let task = HUDController.observe({ [weak box] in
            box?.value
        }, onChange: { value in
            recorder.values.append(value)
        })

        #expect(await waitUntil { recorder.values == [0] })
        #expect(isAlive())

        box = nil
        #expect(!isAlive())

        task.cancel()
        await task.value
    }

    @Test
    @MainActor
    func repeatedStartStopLeavesNoDanglingObservationTasks() async throws {
        let coordinator = try makeCoordinator()
        let controller = HUDController(coordinator: coordinator)

        for _ in 0..<5 {
            controller.start()
            let task = try #require(controller.observationTask)
            await Task.yield()

            controller.stop()
            #expect(controller.observationTask == nil)
            #expect(controller.previewObservationTask == nil)
            await task.value
        }

        // Calling start() twice cancels and replaces the prior task cleanly.
        controller.start()
        let first = try #require(controller.observationTask)
        await Task.yield()

        controller.start()
        let second = try #require(controller.observationTask)
        await first.value

        controller.stop()
        #expect(controller.observationTask == nil)
        await second.value
    }

    @Test
    @MainActor
    func previewObservationStartsOnRecordingAndCleansUpOnPhaseExit() async throws {
        let coordinator = try makeCoordinator()
        let controller = HUDController(coordinator: coordinator)

        for exitPhase in [DictationCoordinator.Phase.transcribing, .idle, .cancelled] {
            controller.updatePreviewObservation(for: .recording)
            let previewTask = try #require(controller.previewObservationTask)
            await Task.yield()

            // Re-applying `.recording` reuses the existing observation task.
            controller.updatePreviewObservation(for: .recording)
            #expect(controller.previewObservationTask == previewTask)

            controller.updatePreviewObservation(for: exitPhase)
            #expect(controller.previewObservationTask == nil)
            await previewTask.value
        }

        controller.updatePreviewObservation(for: .recording)
        let finalPreviewTask = try #require(controller.previewObservationTask)
        await Task.yield()

        controller.stop()
        #expect(controller.previewObservationTask == nil)
        await finalPreviewTask.value
    }

    @Test func reusesPanelScreenOnlyWhenAlreadyShownOnActiveSpace() {
        #expect(HUDController.shouldReusePanelScreen(
            hasExistingPanel: true,
            isOnActiveSpace: true,
            hasPanelScreen: true,
            forceScreenRecheck: false
        ))
        #expect(!HUDController.shouldReusePanelScreen(
            hasExistingPanel: false,
            isOnActiveSpace: true,
            hasPanelScreen: true,
            forceScreenRecheck: false
        ))
        #expect(!HUDController.shouldReusePanelScreen(
            hasExistingPanel: true,
            isOnActiveSpace: false,
            hasPanelScreen: true,
            forceScreenRecheck: false
        ))
        #expect(!HUDController.shouldReusePanelScreen(
            hasExistingPanel: true,
            isOnActiveSpace: true,
            hasPanelScreen: false,
            forceScreenRecheck: false
        ))
        #expect(!HUDController.shouldReusePanelScreen(
            hasExistingPanel: true,
            isOnActiveSpace: true,
            hasPanelScreen: true,
            forceScreenRecheck: true
        ))
    }
}

@MainActor
@Observable
private final class ObservedBox {
    var value = 0
}

@MainActor
private final class ValueRecorder<Value> {
    var values: [Value] = []
}

private struct InMemoryTokenStore: CloudTokenStoring {
    var token: String? {
        get { nil }
        nonmutating set {}
    }
}

@MainActor
private func makeCoordinator() throws -> DictationCoordinator {
    let suite = "plainsay.hud-tests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defaults.removePersistentDomain(forName: suite)
    let tmp = FileManager.default.temporaryDirectory
        .appendingPathComponent("plainsay-hud-tests-\(UUID().uuidString)", isDirectory: true)
    return DictationCoordinator(
        settings: PlainsaySettings(defaults: defaults),
        history: TranscriptHistory(directory: tmp.appendingPathComponent("history", isDirectory: true)),
        pendingAudio: PendingAudioStore(directory: tmp.appendingPathComponent("pending", isDirectory: true)),
        cloud: PlainsayCloudClient(tokenStore: InMemoryTokenStore())
    )
}

@MainActor
private func waitUntil(
    timeout: Duration = .seconds(2),
    _ condition: () -> Bool
) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while !condition() && ContinuousClock.now < deadline {
        await Task.yield()
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return condition()
}
