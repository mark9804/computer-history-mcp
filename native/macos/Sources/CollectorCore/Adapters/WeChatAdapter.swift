import Foundation

/// Custom application adapter for macOS WeChat (Qt 4.x AX hierarchy).
public struct WeChatAdapter: AppAdapter {
    public let spec = AppAdapterSpec(
        id: "wechat",
        displayName: GeneratedPolicyCatalog.displayName(forAdapter: "wechat", fallback: "WeChat"),
        matchBundleIds: GeneratedPolicyCatalog.bundleIds(forAdapter: "wechat"),
        activation: .none,
        windowAnchor: .allowUnfocusedWindow,
        staticTextProbe: .boundedRangeProbe(maxUnits: 256),
        preferredRoles: ["AXList", "AXTable", "AXRow", "AXScrollArea", "AXStaticText", "AXTextArea", "AXTextField"],
        ignoredRoles: ["AXMenuBar", "AXMenu", "AXScrollBar"],
        pageSize: 16,
        maxNodeTextUnits: 256
    )

    private static let tailMessageLimit = 32
    private static let maxLocatorDepth = 12
    private static let maxLocatorVisits = 80
    private static let skippedContainerRoles: Set<String> = [
        "AXButton", "AXToolbar", "AXMenuBar", "AXMenu", "AXMenuItem",
        "AXScrollBar", "AXImage", "AXTable", "AXOutline",
    ]
    private static let leafRoles: Set<String> = [
        "AXList", "AXStaticText", "AXTextArea", "AXTextField",
    ]

    public init() {}

    public func extractSurface(context: SafeAXContext) -> CustomSurfaceResult? {
        guard let rootInfo = context.inspect(context.root) else { return nil }

        var chatNameInfo: AXNodeInfo?
        var fallbackTitleInfo: AXNodeInfo?
        var messageListInfo: AXNodeInfo?
        var inputInfo: AXNodeInfo?

        // Check focused handle first when it directly identifies the chat input field.
        if let focus = context.focus, let focusInfo = context.inspect(focus),
           focusInfo.identifier == "chat_input_field" {
            inputInfo = focusInfo
        }
        if context.isAborted { return nil }

        // Shallow BFS locating right chat pane elements while skipping left nav and session_list.
        AXSubtreeHelper.boundedBFS(
            context: context,
            rootInfo: rootInfo,
            maxDepth: Self.maxLocatorDepth,
            maxVisits: Self.maxLocatorVisits
        ) { info, _, isRoot in
            if info.identifier == "session_list" || info.identifier == "virtual_cell" {
                return .skipChildren
            }
            if !isRoot, Self.skippedContainerRoles.contains(info.role) {
                return .skipChildren
            }
            switch info.identifier {
            case "current_chat_name_label":
                chatNameInfo = info
                return (messageListInfo != nil && inputInfo != nil) ? .stop : .skipChildren
            case "big_title_line_h_view":
                if info.role == "AXStaticText" {
                    fallbackTitleInfo = info
                    // Qt header views may expose current_chat_name_label as a child of AXStaticText.
                    if chatNameInfo == nil, let nested = context.children(of: info.handle, offset: 0, limit: 8) {
                        return .expandChildren(nested)
                    }
                    return .skipChildren
                }
            case "chat_message_list":
                messageListInfo = info
                return (chatNameInfo != nil && inputInfo != nil) ? .stop : .skipChildren
            case "chat_input_field":
                inputInfo = info
                return (chatNameInfo != nil && messageListInfo != nil) ? .stop : .skipChildren
            default:
                break
            }
            if chatNameInfo != nil && messageListInfo != nil && inputInfo != nil {
                return .stop
            }
            if Self.leafRoles.contains(info.role) {
                return .skipChildren
            }
            return .expand(limit: 32)
        }
        if context.isAborted { return nil }

        // Accept focused AXTextArea as input fallback only when chat_message_list confirms chat UI.
        if inputInfo == nil, messageListInfo != nil,
           let focus = context.focus, let focusInfo = context.inspect(focus), focusInfo.role == "AXTextArea" {
            inputInfo = focusInfo
        }
        if context.isAborted { return nil }

        // Fall back to standard weighted traversal if neither chat list nor chat input is present.
        guard messageListInfo != nil || inputInfo != nil else { return nil }

        var emitter = SurfaceNodeEmitter(context: context)
        emitter.emit(rootInfo, parent: nil, role: "container", text: nil)

        if let titleInfo = chatNameInfo ?? fallbackTitleInfo,
           emitter.remainingSlots > 0,
           !emitter.contains(titleInfo.handle),
           let titleText = context.text(of: titleInfo.handle),
           !titleText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            emitter.emit(titleInfo, parent: context.root, role: "text", text: titleText)
        }

        let reserveInputSlot = (inputInfo != nil && !emitter.contains(inputInfo!.handle)) ? 1 : 0
        var truncatedTail = false

        if let listInfo = messageListInfo, emitter.count + reserveInputSlot < emitter.maxNodes {
            let listReady = listInfo.handle == context.root
                || emitter.emit(listInfo, parent: context.root, role: "container", text: nil)
            if listReady {
                let messageSlots = max(0, emitter.maxNodes - emitter.count - reserveInputSlot)
                truncatedTail = extractTailMessages(
                    context: context,
                    listInfo: listInfo,
                    messageSlots: messageSlots,
                    emitter: &emitter
                )
            }
        }

        if let inputInfo, emitter.remainingSlots > 0, !emitter.contains(inputInfo.handle) {
            let draft = context.text(of: inputInfo.handle)
            emitter.emit(inputInfo, parent: context.root, role: "editable", text: draft)
        }

        if context.isAborted { return nil }
        return CustomSurfaceResult(
            nodes: emitter.nodes,
            complete: false,
            missingReasons: truncatedTail ? ["tree-output-budget"] : []
        )
    }

    private func extractTailMessages(
        context: SafeAXContext,
        listInfo: AXNodeInfo,
        messageSlots: Int,
        emitter: inout SurfaceNodeEmitter
    ) -> Bool {
        let tailLimit = min(Self.tailMessageLimit, listInfo.childCount)
        var truncated = listInfo.childCount > tailLimit
        guard tailLimit > 0, messageSlots > 0, context.canContinue else { return truncated }
        let tailOffset = max(0, listInfo.childCount - tailLimit)
        guard let tailChildren = context.children(of: listInfo.handle, offset: tailOffset, limit: tailLimit) else {
            return truncated
        }
        var collected: [(info: AXNodeInfo, text: String)] = []
        var localSeen = Set<AXNodeHandle>()

        func appendTextLeaf(_ info: AXNodeInfo) {
            guard collected.count < messageSlots,
                  !emitter.contains(info.handle),
                  localSeen.insert(info.handle).inserted,
                  let body = context.text(of: info.handle),
                  !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            collected.append((info: info, text: body))
        }

        for child in tailChildren.reversed() {
            guard collected.count < messageSlots, context.canContinue else {
                truncated = true
                break
            }
            guard let childInfo = context.inspect(child),
                  childInfo.identifier != "virtual_cell",
                  !emitter.hasZeroSize(child) else { continue }
            if childInfo.role == "AXStaticText" {
                appendTextLeaf(childInfo)
            } else if childInfo.childCount > 0, !Self.skippedContainerRoles.contains(childInfo.role) {
                // Bounded unwrap for container-wrapped message cells (up to 8 children).
                guard let nested = context.children(of: child, offset: 0, limit: min(childInfo.childCount, 8)) else { continue }
                for sub in nested.reversed() {
                    guard collected.count < messageSlots, context.canContinue else {
                        truncated = true
                        break
                    }
                    guard let subInfo = context.inspect(sub),
                          subInfo.identifier != "virtual_cell",
                          subInfo.role == "AXStaticText",
                          !emitter.hasZeroSize(sub) else { continue }
                    appendTextLeaf(subInfo)
                }
            }
        }
        for item in collected.reversed() {
            emitter.emit(item.info, parent: listInfo.handle, role: "text", text: item.text)
        }
        return truncated
    }
}
