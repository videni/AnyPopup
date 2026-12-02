import Foundation

@MainActor
protocol PopupDismissScheduling: AnyObject {
    func schedule(
        popupID: PopupID,
        after seconds: TimeInterval,
        action: @escaping @MainActor () -> Void
    )
    func cancel(popupID: PopupID)
}

@MainActor
final class DefaultPopupDismissScheduler: PopupDismissScheduling {
    private var tasks: [PopupID: Task<Void, Never>] = [:]

    func schedule(
        popupID: PopupID,
        after seconds: TimeInterval,
        action: @escaping @MainActor () -> Void
    ) {
        cancel(popupID: popupID)
        guard seconds.isFinite, seconds >= 0 else { return }
        tasks[popupID] = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(seconds))
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            action()
            self?.tasks[popupID] = nil
        }
    }

    func cancel(popupID: PopupID) {
        tasks.removeValue(forKey: popupID)?.cancel()
    }
}

public enum PopupStackResolutionError: Sendable, Equatable {
    case missing(PopupStackID)
    case ambiguous(PopupStackID)
}

extension PopupStackResolutionError {
    /// 日志用的一句话说明，不把枚举结构暴露给读日志的人。
    var descriptionForLog: String {
        switch self {
        case .missing(let stackID):
            return "找不到弹窗栈 \(stackID.rawValue)"
        case .ambiguous(let stackID):
            return "弹窗栈 \(stackID.rawValue) 有多个窗口候选，且没有活动窗口"
        }
    }
}

@MainActor
public final class PopupStackRegistry {
    public static let shared = PopupStackRegistry()

    public private(set) var lastResolutionError: PopupStackResolutionError?

    /// 最后收到用户触摸的窗口。系统激活或挂起窗口时保留，窗口反注册时清除。
    public private(set) var lastInteractedSceneSessionID: String?

    struct Key: Hashable {
        let sceneSessionID: String
        let popupStackID: PopupStackID
    }

    private var stacks: [Key: PopupStack] = [:]
    private var stackWaiters: [Key: [UUID: CheckedContinuation<Bool, Never>]] = [:]
    private var inlineOwners: [Key: UUID] = [:]
    private var activeSceneSessionID: String?
    private var explicitSceneSessionID: String?
    private let dismissScheduler: any PopupDismissScheduling

    var preferredSceneSessionID: String? {
        explicitSceneSessionID ?? activeSceneSessionID
    }

    init(dismissScheduler: any PopupDismissScheduling = DefaultPopupDismissScheduler()) {
        self.dismissScheduler = dismissScheduler
    }

    func registerInline(_ stack: PopupStack, sceneSessionID: String, ownerID: UUID) {
        let key = Key(sceneSessionID: sceneSessionID, popupStackID: stack.id)
        if stacks[key] !== stack { register(stack, sceneSessionID: sceneSessionID) }
        inlineOwners[key] = ownerID
    }

    func unregisterInline(sceneSessionID: String, popupStackID: PopupStackID, ownerID: UUID) {
        let key = Key(sceneSessionID: sceneSessionID, popupStackID: popupStackID)
        guard inlineOwners[key] == ownerID else { return }
        unregister(sceneSessionID: sceneSessionID, popupStackID: popupStackID)
    }

    public func register(_ stack: PopupStack, sceneSessionID: String) {
        let key = Key(sceneSessionID: sceneSessionID, popupStackID: stack.id)
        inlineOwners.removeValue(forKey: key)
        if let replaced = stacks.updateValue(stack, forKey: key) {
            _ = applyRemoval(replaced.removeAll())
            replaced.dismissalCoordinator.cancelAll()
        }
        lastResolutionError = nil
        resumeStackWaiters(for: key, registered: true)
    }

    public func unregister(sceneSessionID: String, popupStackID: PopupStackID) {
        inlineOwners.removeValue(forKey: Key(sceneSessionID: sceneSessionID, popupStackID: popupStackID))
        let removed = stacks.removeValue(forKey: Key(
            sceneSessionID: sceneSessionID,
            popupStackID: popupStackID
        ))
        if let removed {
            _ = applyRemoval(removed.removeAll())
            removed.dismissalCoordinator.cancelAll()
        }
        resumeStackWaiters(for: Key(sceneSessionID: sceneSessionID, popupStackID: popupStackID), registered: false)
        if !stacks.keys.contains(where: { $0.sceneSessionID == sceneSessionID }) {
            clearActiveSceneSessionID(sceneSessionID)
            if lastInteractedSceneSessionID == sceneSessionID { lastInteractedSceneSessionID = nil }
        }
    }

    /// 等某个窗口的弹窗栈注册好。已注册立即返回 true；窗口把这个栈反注册或超时返回 false。
    /// 用于窗口刚连上、界面还没挂好时就要弹窗的场景。
    public func waitForStack(sceneSessionID: String, popupStackID: PopupStackID = .shared,
                             timeout: Duration = .seconds(5)) async -> Bool {
        let key = Key(sceneSessionID: sceneSessionID, popupStackID: popupStackID)
        if stacks[key] != nil { return true }
        let waiterID = UUID()
        return await withCheckedContinuation { continuation in
            stackWaiters[key, default: [:]][waiterID] = continuation
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: timeout)
                self?.stackWaiters[key]?.removeValue(forKey: waiterID)?.resume(returning: false)
            }
        }
    }

    private func resumeStackWaiters(for key: Key, registered: Bool) {
        guard let waiters = stackWaiters.removeValue(forKey: key) else { return }
        waiters.values.forEach { $0.resume(returning: registered) }
    }

    /// 指定系统投递等操作的目标窗口。下一次窗口内操作会接管；传 nil 清空当前目标。
    public func setActiveSceneSessionID(_ sceneSessionID: String?) {
        explicitSceneSessionID = sceneSessionID
        if sceneSessionID == nil { activeSceneSessionID = nil }
    }

    func sceneDidActivate(_ sceneSessionID: String) {
        activeSceneSessionID = sceneSessionID
    }

    func sceneDidReceiveInteraction(_ sceneSessionID: String) {
        guard stacks.keys.contains(where: { $0.sceneSessionID == sceneSessionID }) else { return }
        lastInteractedSceneSessionID = sceneSessionID
        explicitSceneSessionID = nil
        activeSceneSessionID = sceneSessionID
    }

    /// 某个窗口失活。只有活动标记正好是它时才清空：窗口交接时新窗口可能已经先设上标记，
    /// 无脑清 nil 会让中间那一瞬间变成「多份栈、无活动窗口」，命令被丢掉。
    public func clearActiveSceneSessionID(_ sceneSessionID: String) {
        if activeSceneSessionID == sceneSessionID { activeSceneSessionID = nil }
        if explicitSceneSessionID == sceneSessionID { explicitSceneSessionID = nil }
    }

    public func stack(
        sceneSessionID: String,
        popupStackID: PopupStackID = .shared
    ) -> PopupStack? {
        stacks[Key(sceneSessionID: sceneSessionID, popupStackID: popupStackID)]
    }

    func resolvedSceneSessionID(popupStackID: PopupStackID) -> String? {
        resolve(popupStackID)?.key.sceneSessionID
    }

    @discardableResult
    func insert(
        _ popup: AnyPopup,
        sceneSessionID: String,
        popupStackID: PopupStackID
    ) -> PopupMutation {
        guard let stack = stack(
            sceneSessionID: sceneSessionID,
            popupStackID: popupStackID
        ) else {
            lastResolutionError = .missing(popupStackID)
            return .none
        }
        lastResolutionError = nil
        return applyInsert(popup, to: stack, key: Key(
            sceneSessionID: sceneSessionID,
            popupStackID: popupStackID
        ))
    }

    @discardableResult
    func removePopupAndAbove(
        _ popupID: PopupID,
        sceneSessionID: String,
        popupStackID: PopupStackID
    ) -> PopupMutation {
        guard let stack = stack(
            sceneSessionID: sceneSessionID,
            popupStackID: popupStackID
        ) else { return .none }
        return applyRemoval(stack.removePopupAndAbove(popupID))
    }
}

extension PopupStackRegistry {
    @discardableResult
    func insert(_ popup: AnyPopup, popupStackID: PopupStackID) -> PopupMutation {
        guard let entry = resolve(popupStackID) else { return .none }
        return applyInsert(popup, to: entry.stack, key: entry.key)
    }

    @discardableResult
    func removeLast(popupStackID: PopupStackID) -> PopupMutation {
        guard let stack = resolve(popupStackID, containing: { _ in true })?.stack else { return .none }
        return applyRemoval(stack.removeLast())
    }

    @discardableResult
    func removePopupAndAbove(customID: String, popupStackID: PopupStackID) -> PopupMutation {
        guard let stack = resolve(popupStackID, containing: { $0.customID == customID })?.stack else { return .none }
        return applyRemoval(stack.removePopupAndAbove(customID: customID))
    }

    @discardableResult
    func removePopupAndAbove(popupTypeName: String, popupStackID: PopupStackID) -> PopupMutation {
        guard let stack = resolve(popupStackID, containing: { $0.popupTypeName == popupTypeName })?.stack else {
            return .none
        }
        return applyRemoval(stack.removePopupAndAbove(popupTypeName: popupTypeName))
    }

    @discardableResult
    func removeAll(
        excluding customIDs: Set<String> = [],
        popupStackID: PopupStackID
    ) -> PopupMutation {
        guard let stack = resolve(popupStackID)?.stack else { return .none }
        return applyRemoval(stack.removeAll(excluding: customIDs))
    }
}

private extension PopupStackRegistry {
    struct Entry {
        let key: Key
        let stack: PopupStack
    }

    func resolve(_ popupStackID: PopupStackID, containing popup: ((AnyPopup) -> Bool)? = nil) -> Entry? {
        let preferred = preferredSceneSessionID.flatMap { sceneSessionID -> Entry? in
            let key = Key(
                sceneSessionID: sceneSessionID,
                popupStackID: popupStackID
            )
            return stacks[key].map { Entry(key: key, stack: $0) }
        }
        if let preferred, popup.map({ preferred.stack.popups.contains(where: $0) }) ?? true {
            lastResolutionError = nil
            return preferred
        }

        // 当前窗口没有该栈时，仍可按栈 ID 找到每窗口独有的栈。
        let matches = stacks.compactMap { key, stack -> Entry? in
            key.popupStackID == popupStackID ? Entry(key: key, stack: stack) : nil
        }
        if let popup {
            let owners = matches.filter { $0.stack.popups.contains(where: popup) }
            // 换窗后仍可关掉原窗口里的弹窗。多个窗口都匹配时不能随便挑。
            if !owners.isEmpty { return resolveUnique(owners, popupStackID: popupStackID) }
        }
        if let preferred {
            lastResolutionError = nil
            return preferred
        }
        return resolveUnique(matches, popupStackID: popupStackID)
    }

    func resolveUnique(_ matches: [Entry], popupStackID: PopupStackID) -> Entry? {
        guard matches.count == 1 else {
            return failedResolution(
                matches.isEmpty ? .missing(popupStackID) : .ambiguous(popupStackID),
                candidates: matches.map(\.key.sceneSessionID)
            )
        }
        lastResolutionError = nil
        return matches[0]
    }

    /// 解析不到栈时命令会被丢掉，宿主界面看不到任何迹象，所以留下一条能被日志过滤抓到的行，
    /// 并把原因记在 lastResolutionError 上供宿主和测试断言。这里不做 fatalError 级断言：
    /// 窗口交接和 App 退到后台都会短暂出现「多份栈、无活动窗口」，那是合法状态。
    private func failedResolution(
        _ error: PopupStackResolutionError,
        candidates: [String]
    ) -> Entry? {
        lastResolutionError = error
        let candidateText = candidates.isEmpty ? "无" : candidates.joined(separator: ", ")
        print("⚠️ AnyPopup 弹窗栈解析失败：\(error.descriptionForLog)，候选 scene：\(candidateText)")
        return nil
    }

    func applyInsert(_ popup: AnyPopup, to stack: PopupStack, key: Key) -> PopupMutation {
        let mutation = stack.insert(popup)
        guard mutation.inserted != nil, let seconds = popup.dismissAfter else { return mutation }
        dismissScheduler.schedule(popupID: popup.id, after: seconds) { [weak self] in
            _ = self?.removePopupAndAbove(
                popup.id,
                sceneSessionID: key.sceneSessionID,
                popupStackID: key.popupStackID
            )
        }
        return mutation
    }

    func applyRemoval(_ mutation: PopupMutation) -> PopupMutation {
        for popup in mutation.removed {
            dismissScheduler.cancel(popupID: popup.id)
        }
        return mutation
    }
}
