import SwiftUI
import XCTest
@testable import AnyPopup

/// 多个窗口（scene）同时注册同一个弹窗栈时，命令落到哪一份栈上。
@MainActor
final class PopupSceneResolutionTests: XCTestCase {
    /// 两个窗口都没有活动标记时，命令无处可去：既不能随便挑一个，也不能静默假装成功。
    func testPresentIsDroppedAndReportedWhenTwoScenesShareStackWithoutActiveScene() async {
        let stackID = PopupStackID("resolution-none-\(UUID().uuidString)")
        let sceneA = "scene-a-\(UUID().uuidString)"
        let sceneB = "scene-b-\(UUID().uuidString)"
        let stackA = PopupStack(id: stackID)
        let stackB = PopupStack(id: stackID)
        PopupStackRegistry.shared.register(stackA, sceneSessionID: sceneA)
        PopupStackRegistry.shared.register(stackB, sceneSessionID: sceneB)
        PopupStackRegistry.shared.setActiveSceneSessionID(nil)
        defer { cleanup(stackID: stackID, scenes: [sceneA, sceneB]) }

        await ResolutionPopup().setCustomID("dropped").present(popupStackID: stackID)

        XCTAssertTrue(stackA.popups.isEmpty)
        XCTAssertTrue(stackB.popups.isEmpty)
        XCTAssertEqual(PopupStackRegistry.shared.lastResolutionError, .ambiguous(stackID))
    }

    /// 有活动窗口时，命令落到活动窗口那一份栈，另一个窗口不受影响。
    func testPresentTargetsActiveSceneWhenTwoScenesShareStack() async {
        let stackID = PopupStackID("resolution-active-\(UUID().uuidString)")
        let sceneA = "scene-a-\(UUID().uuidString)"
        let sceneB = "scene-b-\(UUID().uuidString)"
        let stackA = PopupStack(id: stackID)
        let stackB = PopupStack(id: stackID)
        PopupStackRegistry.shared.register(stackA, sceneSessionID: sceneA)
        PopupStackRegistry.shared.register(stackB, sceneSessionID: sceneB)
        PopupStackRegistry.shared.setActiveSceneSessionID(sceneB)
        defer { cleanup(stackID: stackID, scenes: [sceneA, sceneB]) }

        await ResolutionPopup().setCustomID("in-b").present(popupStackID: stackID)

        XCTAssertEqual(stackB.popups.map(\.customID), ["in-b"])
        XCTAssertTrue(stackA.popups.isEmpty)
        XCTAssertNil(PopupStackRegistry.shared.lastResolutionError)
    }

    /// 窗口切换有先后：旧窗口失活不能把新窗口刚设上的活动标记清掉，否则中间一瞬间又变成无处可去。
    func testDeactivatingAnotherSceneKeepsActiveScene() async {
        let stackID = PopupStackID("resolution-handover-\(UUID().uuidString)")
        let sceneA = "scene-a-\(UUID().uuidString)"
        let sceneB = "scene-b-\(UUID().uuidString)"
        let stackA = PopupStack(id: stackID)
        let stackB = PopupStack(id: stackID)
        PopupStackRegistry.shared.register(stackA, sceneSessionID: sceneA)
        PopupStackRegistry.shared.register(stackB, sceneSessionID: sceneB)
        PopupStackRegistry.shared.setActiveSceneSessionID(sceneA)
        defer { cleanup(stackID: stackID, scenes: [sceneA, sceneB]) }

        PopupStackRegistry.shared.clearActiveSceneSessionID(sceneB)

        await ResolutionPopup().setCustomID("still-a").present(popupStackID: stackID)
        XCTAssertEqual(stackA.popups.map(\.customID), ["still-a"])
        XCTAssertTrue(stackB.popups.isEmpty)

        PopupStackRegistry.shared.clearActiveSceneSessionID(sceneA)
        await ResolutionPopup().setCustomID("nowhere").present(popupStackID: stackID)
        XCTAssertEqual(stackA.popups.map(\.customID), ["still-a"])
        XCTAssertEqual(PopupStackRegistry.shared.lastResolutionError, .ambiguous(stackID))
    }

    /// 窗口断开后反注册，剩下的唯一一份栈重新可解析，不需要重启进程。
    func testUnregisteringDisconnectedSceneRestoresResolution() async {
        let stackID = PopupStackID("resolution-disconnect-\(UUID().uuidString)")
        let sceneA = "scene-a-\(UUID().uuidString)"
        let sceneB = "scene-b-\(UUID().uuidString)"
        let stackA = PopupStack(id: stackID)
        let stackB = PopupStack(id: stackID)
        PopupStackRegistry.shared.register(stackA, sceneSessionID: sceneA)
        PopupStackRegistry.shared.register(stackB, sceneSessionID: sceneB)
        PopupStackRegistry.shared.setActiveSceneSessionID(nil)
        defer { cleanup(stackID: stackID, scenes: [sceneA]) }

        PopupStackRegistry.shared.unregister(sceneSessionID: sceneB, popupStackID: stackID)

        await ResolutionPopup().setCustomID("after-close").present(popupStackID: stackID)
        XCTAssertEqual(stackA.popups.map(\.customID), ["after-close"])
        XCTAssertNil(PopupStackRegistry.shared.lastResolutionError)
    }

    private func cleanup(stackID: PopupStackID, scenes: [String]) {
        PopupStackRegistry.shared.setActiveSceneSessionID(nil)
        for scene in scenes {
            PopupStackRegistry.shared.unregister(sceneSessionID: scene, popupStackID: stackID)
        }
    }
}

private struct ResolutionPopup: Popup {
    let popupConfig = ContainerPopupConfig.center()

    var body: some View {
        Text("Resolution")
    }
}

