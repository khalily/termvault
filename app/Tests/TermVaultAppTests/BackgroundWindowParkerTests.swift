import AppKit
import XCTest
@testable import TermVaultCore

@MainActor
private final class FakeWindow: WindowControllable {
    let id: String
    var isVisible: Bool
    var isMiniaturized: Bool
    var level: NSWindow.Level
    var events: [String] = []

    init(id: String, isVisible: Bool = true, isMiniaturized: Bool = false, level: NSWindow.Level = .normal) {
        self.id = id
        self.isVisible = isVisible
        self.isMiniaturized = isMiniaturized
        self.level = level
    }

    func parkOrderOut() {
        events.append("orderOut")
        isVisible = false
    }

    func restoreOrderBack() {
        events.append("orderBack")
        isVisible = true
    }

    func restoreMakeKeyAndOrderFront() {
        events.append("makeKeyAndOrderFront")
        isVisible = true
    }
}

@MainActor
final class BackgroundWindowParkerTests: XCTestCase {
    func testParksOnlyVisibleNormalNonPanelWindowsWhenAppIsInactive() {
        let hud = FakeWindow(id: "hud", isVisible: false, isMiniaturized: false, level: .floating)
        let main = FakeWindow(id: "main", isVisible: true, isMiniaturized: false, level: .normal)
        let hidden = FakeWindow(id: "hidden", isVisible: false, isMiniaturized: false, level: .normal)
        let minimized = FakeWindow(id: "min", isVisible: true, isMiniaturized: true, level: .normal)
        let statusBar = FakeWindow(id: "status", isVisible: true, isMiniaturized: false, level: .statusBar)

        let parker = BackgroundWindowParker()
        parker.parkIfNeeded(
            appIsActive: false,
            candidates: [hud, main, hidden, minimized, statusBar],
            excluding: hud
        )

        XCTAssertEqual(main.events, ["orderOut"])
        XCTAssertFalse(main.isVisible)
        XCTAssertEqual(hud.events, [])
        XCTAssertEqual(hidden.events, [])
        XCTAssertEqual(minimized.events, [])
        XCTAssertEqual(statusBar.events, [])
        XCTAssertTrue(parker.hasParkedWindows)
    }

    func testDoesNotParkWindowsWhenAppIsAlreadyActive() {
        let hud = FakeWindow(id: "hud", isVisible: false, level: .floating)
        let main = FakeWindow(id: "main", isVisible: true, level: .normal)

        let parker = BackgroundWindowParker()
        parker.parkIfNeeded(appIsActive: true, candidates: [hud, main], excluding: hud)

        XCTAssertEqual(main.events, [])
        XCTAssertTrue(main.isVisible)
        XCTAssertFalse(parker.hasParkedWindows)
    }

    func testSecondParkCallDuringBiometricPreservesExistingParkedWindows() {
        let hud = FakeWindow(id: "hud", isVisible: true, level: .floating)
        let main = FakeWindow(id: "main", isVisible: true, level: .normal)

        let parker = BackgroundWindowParker()
        parker.parkIfNeeded(appIsActive: false, candidates: [hud, main], excluding: hud)
        XCTAssertEqual(main.events, ["orderOut"])

        // Simulate re-showing HUD after Touch ID while app is now active and main is already parked.
        parker.parkIfNeeded(appIsActive: true, candidates: [hud, main], excluding: hud)
        XCTAssertTrue(parker.hasParkedWindows)
        XCTAssertEqual(main.events, ["orderOut"])
    }

    func testReleaseOrdersBackImmediatelyWhenInactiveOrDefersUntilResignActive() {
        let hud = FakeWindow(id: "hud", isVisible: true, level: .floating)
        let main1 = FakeWindow(id: "main1", isVisible: true, level: .normal)
        let parker1 = BackgroundWindowParker()
        parker1.parkIfNeeded(appIsActive: false, candidates: [hud, main1], excluding: hud)

        parker1.releaseAfterPanelHidden(appIsActive: false)
        XCTAssertEqual(main1.events, ["orderOut", "orderBack"])
        XCTAssertTrue(main1.isVisible)
        XCTAssertFalse(parker1.hasParkedWindows)

        let main2 = FakeWindow(id: "main2", isVisible: true, level: .normal)
        let parker2 = BackgroundWindowParker()
        parker2.parkIfNeeded(appIsActive: false, candidates: [hud, main2], excluding: hud)

        parker2.releaseAfterPanelHidden(appIsActive: true)
        XCTAssertEqual(main2.events, ["orderOut"])
        XCTAssertTrue(parker2.hasParkedWindows)

        parker2.handleAppDidResignActive()
        XCTAssertEqual(main2.events, ["orderOut", "orderBack"])
        XCTAssertTrue(main2.isVisible)
        XCTAssertFalse(parker2.hasParkedWindows)
    }

    func testRestoreFrontCancelsDeferredOrderBackAndFocusesWindow() {
        let hud = FakeWindow(id: "hud", isVisible: true, level: .floating)
        let main = FakeWindow(id: "main", isVisible: true, level: .normal)

        let parker = BackgroundWindowParker()
        parker.parkIfNeeded(appIsActive: false, candidates: [hud, main], excluding: hud)
        parker.releaseAfterPanelHidden(appIsActive: true)

        parker.restoreFront()
        XCTAssertEqual(main.events, ["orderOut", "makeKeyAndOrderFront"])
        XCTAssertFalse(parker.hasParkedWindows)

        parker.handleAppDidResignActive()
        XCTAssertEqual(main.events, ["orderOut", "makeKeyAndOrderFront"])
    }

    func testParksSubNormalBackgroundWindowLevelInNonActivatingE2EMode() {
        let bgLevel = E2ERuntimeConfig.backgroundWindowLevel
        let hud = FakeWindow(id: "hud", isVisible: false, level: bgLevel)
        let main = FakeWindow(id: "main", isVisible: true, level: bgLevel)
        let normal = FakeWindow(id: "normal", isVisible: true, level: .normal)

        let parker = BackgroundWindowParker(normalWindowLevel: bgLevel)
        parker.parkIfNeeded(appIsActive: false, candidates: [hud, main, normal], excluding: hud)

        XCTAssertEqual(main.events, ["orderOut"])
        XCTAssertEqual(hud.events, [])
        XCTAssertEqual(normal.events, [])
        XCTAssertTrue(parker.hasParkedWindows)
    }
}
