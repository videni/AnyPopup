#if canImport(UIKit)
import Combine
import SwiftUI
import UIKit

public typealias PopupHostingController = UIHostingController<AnyView>

@MainActor
public final class PopupSceneController {
    public let sceneSessionID: String
    public let popupStackID: PopupStackID
    public let popupStack: PopupStack
    public let interactionMap: PopupInteractionMap
    public let environmentBridge: PopupEnvironmentBridge
    public let window: PopupWindow
    public let systemPresentationCoordinator: SystemPresentationCoordinator

    private weak var windowScene: UIWindowScene?
    private weak var previousKeyWindow: UIWindow?
    private let keyboardObserver: PopupKeyboardObserver
    private let systemPresentationHost: PopupUIKitSystemPresentationHost
    private var defaults: PopupDefaults
    private var cancellables: Set<AnyCancellable> = []
    private var hasStarted = false
    private var isSystemPresentationActive = false
    private var isWindowUpdateScheduled = false
    private var dismissingPopupIDs: Set<PopupID> = []
    private var sceneLifecycleObservers: [any NSObjectProtocol] = []

    public init(
        windowScene: UIWindowScene,
        popupStackID: PopupStackID = .shared,
        defaults: PopupDefaults = PopupDefaults(),
        environmentBridge: PopupEnvironmentBridge = PopupEnvironmentBridge()
    ) {
        sceneSessionID = windowScene.session.persistentIdentifier
        self.popupStackID = popupStackID
        self.defaults = defaults
        self.environmentBridge = environmentBridge
        self.windowScene = windowScene

        let interactionMap = PopupInteractionMap()
        self.interactionMap = interactionMap
        popupStack = PopupStack(id: popupStackID)
        window = PopupWindow(windowScene: windowScene, interactionMap: interactionMap)
        keyboardObserver = PopupKeyboardObserver()
        let presentationHost = PopupUIKitSystemPresentationHost(windowScene: windowScene)
        systemPresentationHost = presentationHost
        systemPresentationCoordinator = SystemPresentationCoordinator(host: presentationHost)
        environmentBridge.$colorScheme
            .sink { [weak presentationHost] colorScheme in
                presentationHost?.userInterfaceStyle = UIUserInterfaceStyle(colorScheme)
            }
            .store(in: &cancellables)
    }

    public func start() {
        guard !hasStarted else { return }
        hasStarted = true
        PopupStackRegistry.shared.register(popupStack, sceneSessionID: sceneSessionID)
        PopupSceneInteractionRecognizer.observe(window)
        observeSceneLifecycle()
        installRootView()
        keyboardObserver.window = window

        Publishers.CombineLatest(
            popupStack.$popups,
            popupStack.dismissalCoordinator.$snapshots
        )
        .sink { [weak self] popups, snapshots in
            self?.updateVisualContent(popups: popups, snapshots: snapshots)
        }
        .store(in: &cancellables)
    }

    public func update(defaults: PopupDefaults) {
        self.defaults = defaults
        guard hasStarted else { return }
        installRootView()
    }

    public func updateEnvironment(
        locale: Locale,
        layoutDirection: LayoutDirection,
        colorScheme: ColorScheme?,
        dynamicTypeSize: DynamicTypeSize,
        reduceMotion: Bool
    ) {
        environmentBridge.update(
            locale: locale,
            layoutDirection: layoutDirection,
            colorScheme: colorScheme,
            dynamicTypeSize: dynamicTypeSize,
            reduceMotion: reduceMotion
        )
    }

    public func anchorRegistrationContext(
        sourceWindow: UIWindow
    ) -> PopupAnchorRegistrationContext? {
        guard let windowScene,
            sourceWindow.windowScene === windowScene else { return nil }
        return PopupAnchorRegistrationContext(
            sceneSessionID: sceneSessionID,
            popupStackID: popupStackID,
            sourceCoordinateSpace: coordinateSpace(
                of: sourceWindow,
                in: windowScene
            ),
            popupCoordinateSpace: coordinateSpace(
                of: window,
                in: windowScene
            )
        )
    }

    public func performSystemPresentation(
        _ start: @escaping @MainActor (
            UIViewController,
            @escaping SystemPresentationCoordinator.Completion
        ) -> Void
    ) async -> PopupSystemPresentationOutcome {
        isSystemPresentationActive = true
        let outcome = await systemPresentationCoordinator.perform { [weak self] completion in
            guard let presenter = self?.systemPresentationHost.presenter else {
                completion()
                return
            }
            start(presenter, completion)
        }
        isSystemPresentationActive = false
        requestWindowUpdate()
        return outcome
    }

    public func disconnect() {
        guard hasStarted else { return }
        hasStarted = false
        removeSceneLifecycleObservers()
        systemPresentationCoordinator.disconnect()
        PopupStackRegistry.shared.unregister(
            sceneSessionID: sceneSessionID,
            popupStackID: popupStackID
        )
        AnchorRegistry.shared.removeAll(sceneSessionID: sceneSessionID)
        cancellables.removeAll()
        restorePreviousKeyWindow()
        window.isHidden = true
        window.rootViewController = nil
    }
}

public enum PopupSystemPresenter {
    public static func perform(
        popupStackID: PopupStackID = .shared,
        _ start: @escaping @MainActor (
            UIViewController,
            @escaping SystemPresentationCoordinator.Completion
        ) -> Void
    ) async -> PopupSystemPresentationOutcome {
        guard let controller = await PopupSceneControllerRegistry.shared.resolve(
            popupStackID: popupStackID
        ) else { return .unavailable }
        return await controller.performSystemPresentation(start)
    }

    public static func present(
        _ viewController: UIViewController,
        popupStackID: PopupStackID = .shared,
        animated: Bool = true
    ) async -> PopupSystemPresentationOutcome {
        await perform(popupStackID: popupStackID) { presenter, completion in
            guard presenter.presentedViewController == nil else {
                completion()
                return
            }

            let observer = PopupSystemPresentationObserverView(completion: completion)
            viewController.view.addSubview(observer)
            presenter.present(viewController, animated: animated)
        }
    }
}

open class AnyPopupSceneDelegate: NSObject, UIWindowSceneDelegate {
    open var window: UIWindow?
    open var configBuilder: (PopupDefaults) -> PopupDefaults = { $0 }
    open var popupStackID: PopupStackID = .shared
    open var keyboardManagerInstaller: (@MainActor (UIViewController.Type) -> Void)?
    public private(set) var popupSceneController: PopupSceneController?

    open func sceneStoppedBeingFirstResponder() {}

    open func makeSceneKey() {
        window?.makeKey()
    }

    open func scene(
        _ scene: UIScene,
        willConnectTo session: UISceneSession,
        options connectionOptions: UIScene.ConnectionOptions
    ) {
        guard let windowScene = scene as? UIWindowScene else { return }
        let defaults = configBuilder(PopupDefaults())
        let controller = PopupSceneControllerRegistry.shared.controller(
            windowScene: windowScene,
            popupStackID: popupStackID,
            defaults: defaults
        )
        controller.update(defaults: defaults)
        controller.start()
        if let keyboardManagerInstaller {
            KeyboardManagerIntegration.shared.installOnce(
                sceneSessionID: session.persistentIdentifier
            ) {
                keyboardManagerInstaller(PopupHostingController.self)
            }
        }
        popupSceneController = controller
        window = controller.window
    }

    open func sceneDidDisconnect(_ scene: UIScene) {
        popupSceneController?.disconnect()
        if let windowScene = scene as? UIWindowScene {
            PopupSceneControllerRegistry.shared.remove(
                sceneSessionID: windowScene.session.persistentIdentifier,
                popupStackID: popupStackID
            )
        }
        popupSceneController = nil
        window = nil
    }
}

@MainActor
final class PopupSceneControllerRegistry {
    static let shared = PopupSceneControllerRegistry()

    struct Key: Hashable {
        let sceneSessionID: String
        let popupStackID: PopupStackID
    }

    private var controllers: [Key: PopupSceneController] = [:]

    func controller(
        windowScene: UIWindowScene,
        popupStackID: PopupStackID,
        defaults: PopupDefaults
    ) -> PopupSceneController {
        let key = Key(
            sceneSessionID: windowScene.session.persistentIdentifier,
            popupStackID: popupStackID
        )
        if let existing = controllers[key] {
            return existing
        }
        let controller = PopupSceneController(
            windowScene: windowScene,
            popupStackID: popupStackID,
            defaults: defaults
        )
        controllers[key] = controller
        return controller
    }

    func resolve(popupStackID: PopupStackID) -> PopupSceneController? {
        if let activeSceneSessionID = PopupStackRegistry.shared.preferredSceneSessionID {
            return controllers[Key(
                sceneSessionID: activeSceneSessionID,
                popupStackID: popupStackID
            )]
        }
        let matches = controllers.compactMap { key, controller in
            key.popupStackID == popupStackID ? controller : nil
        }
        return matches.count == 1 ? matches[0] : nil
    }

    func remove(sceneSessionID: String, popupStackID: PopupStackID) {
        controllers.removeValue(forKey: Key(
            sceneSessionID: sceneSessionID,
            popupStackID: popupStackID
        ))
    }
}

private extension PopupSceneController {
    /// 用 registerPopups 接入的宿主不会转发 scene 生命周期，控制器自己听通知：
    /// 活动窗口决定弹窗命令落到哪一份栈上，窗口断开时必须反注册，否则关掉窗口也恢复不了。
    func observeSceneLifecycle() {
        guard let windowScene else { return }
        let center = NotificationCenter.default
        sceneLifecycleObservers = [
            center.addObserver(
                forName: UIScene.didActivateNotification, object: windowScene, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.markSceneActive() }
            },
            center.addObserver(
                forName: UIScene.willDeactivateNotification, object: windowScene, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.markSceneInactive() }
            },
            center.addObserver(
                forName: UIScene.didDisconnectNotification, object: windowScene, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.handleSceneDisconnect() }
            }
        ]
    }

    func removeSceneLifecycleObservers() {
        for observer in sceneLifecycleObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        sceneLifecycleObservers = []
    }

    func markSceneActive() {
        PopupStackRegistry.shared.sceneDidActivate(sceneSessionID)
    }

    func markSceneInactive() {
        PopupStackRegistry.shared.clearActiveSceneSessionID(sceneSessionID)
    }

    func handleSceneDisconnect() {
        disconnect()
        PopupSceneControllerRegistry.shared.remove(
            sceneSessionID: sceneSessionID,
            popupStackID: popupStackID
        )
    }

    func updateVisualContent(popups: [AnyPopup], snapshots: [PopupDismissalSnapshot]) {
        let shouldEndEditing = snapshots.contains {
            !dismissingPopupIDs.contains($0.id) && $0.popup.dismissKeyboardOnDismissal
        }
        dismissingPopupIDs = Set(snapshots.map(\.id))
        if shouldEndEditing {
            window.endEditing(true)
        }
        requestWindowUpdate()
    }

    func installRootView() {
        let root = PopupSceneRootView(
            popupStack: popupStack,
            sceneSessionID: sceneSessionID,
            defaults: defaults,
            interactionMap: interactionMap,
            environmentBridge: environmentBridge,
            keyboardObserver: keyboardObserver
        )
        let hostingController = PopupHostingController(rootView: AnyView(root))
        hostingController.view.backgroundColor = .clear
        window.rootViewController = hostingController
    }

    func requestWindowUpdate() {
        guard !isWindowUpdateScheduled else { return }
        isWindowUpdateScheduled = true
        // Published callbacks run before storage commits. Hiding a hosting window
        // there can reenter the same publication through onDisappear.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.isWindowUpdateScheduled = false
            self.applyWindowState()
        }
    }

    func applyWindowState() {
        guard hasStarted, let windowScene, !isSystemPresentationActive else { return }
        let hasVisualContent = !popupStack.popups.isEmpty
            || !popupStack.dismissalCoordinator.snapshots.isEmpty
        if hasVisualContent {
            window.isHidden = false
            if !window.isKeyWindow {
                previousKeyWindow = windowScene.windows.first(where: {
                    $0 !== window && $0.isKeyWindow
                })
                window.makeKey()
            }
        } else {
            restorePreviousKeyWindow()
            window.isHidden = true
        }
    }

    func restorePreviousKeyWindow() {
        guard window.isKeyWindow else {
            previousKeyWindow = nil
            return
        }
        previousKeyWindow?.makeKey()
        previousKeyWindow = nil
    }

    func coordinateSpace(
        of window: UIWindow,
        in windowScene: UIWindowScene
    ) -> PopupCoordinateSpace {
        let source = window.coordinateSpace
        let destination = windowScene.effectiveGeometry.coordinateSpace
        let origin = source.convert(CGPoint.zero, to: destination)
        let unitX = source.convert(CGPoint(x: 1, y: 0), to: destination)
        let unitY = source.convert(CGPoint(x: 0, y: 1), to: destination)
        return PopupCoordinateSpace(
            transformToScene: CGAffineTransform(
                a: unitX.x - origin.x,
                b: unitX.y - origin.y,
                c: unitY.x - origin.x,
                d: unitY.y - origin.y,
                tx: origin.x,
                ty: origin.y
            )
        )
    }
}

/// 并排时每个场景各有键窗口，外观焦点还可能晚于按钮动作。只在注册窗口记录触摸开始。
final class PopupSceneInteractionRecognizer: UIGestureRecognizer {
    static func observe(_ window: UIWindow) {
        guard window.gestureRecognizers?.contains(where: { $0 is PopupSceneInteractionRecognizer }) != true else {
            return
        }
        let observer = PopupSceneInteractionRecognizer(target: nil, action: nil)
        observer.cancelsTouchesInView = false
        observer.delaysTouchesBegan = false
        observer.delaysTouchesEnded = false
        window.addGestureRecognizer(observer)
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        if let scene = (view as? UIWindow)?.windowScene {
            PopupStackRegistry.shared.sceneDidReceiveInteraction(scene.session.persistentIdentifier)
        }
        // 从不识别手势，按钮、滚动和绘制继续收原触摸。
        state = .failed
    }
}
#endif
