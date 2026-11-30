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

    struct Key: Hashable {
        let sceneSessionID: String
        let popupStackID: PopupStackID
    }

    private var stacks: [Key: PopupStack] = [:]
    private var inlineOwners: [Key: UUID] = [:]
    private var activeSceneSessionID: String?
    private let dismissScheduler: any PopupDismissScheduling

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
        if activeSceneSessionID == sceneSessionID,
            !stacks.keys.contains(where: { $0.sceneSessionID == sceneSessionID }) {
            activeSceneSessionID = nil
        }
    }

    public func setActiveSceneSessionID(_ sceneSessionID: String?) {
        activeSceneSessionID = sceneSessionID
    }

    /// 某个窗口失活。只有活动标记正好是它时才清空：窗口交接时新窗口可能已经先设上标记，
    /// 无脑清 nil 会让中间那一瞬间变成「多份栈、无活动窗口」，命令被丢掉。
    public func clearActiveSceneSessionID(_ sceneSessionID: String) {
        guard activeSceneSessionID == sceneSessionID else { return }
        activeSceneSessionID = nil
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
        guard let stack = resolve(popupStackID)?.stack else { return .none }
        return applyRemoval(stack.removeLast())
    }

    @discardableResult
    func removePopupAndAbove(customID: String, popupStackID: PopupStackID) -> PopupMutation {
        guard let stack = resolve(popupStackID)?.stack else { return .none }
        return applyRemoval(stack.removePopupAndAbove(customID: customID))
    }

    @discardableResult
    func removePopupAndAbove(popupTypeName: String, popupStackID: PopupStackID) -> PopupMutation {
        guard let stack = resolve(popupStackID)?.stack else { return .none }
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

    func resolve(_ popupStackID: PopupStackID) -> Entry? {
        if let activeSceneSessionID {
            let key = Key(
                sceneSessionID: activeSceneSessionID,
                popupStackID: popupStackID
            )
            if let stack = stacks[key] {
                lastResolutionError = nil
                return Entry(key: key, stack: stack)
            }
            // 活动窗口里没有这个栈时不直接判 missing，落到下面按栈 ID 全局唯一匹配。
            // 每窗口独有的栈（UUID 命名）属于它自己的窗口；iPad 分屏/台前调度多窗口同时
            // foregroundActive，活动窗口记录未必是用户正在点的那个，只在活动窗口里找会漏。
            // 共享栈（多窗口同名）仍由下面的唯一/歧义判定处理。
        }

        let matches = stacks.compactMap { key, stack -> Entry? in
            key.popupStackID == popupStackID ? Entry(key: key, stack: stack) : nil
        }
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
