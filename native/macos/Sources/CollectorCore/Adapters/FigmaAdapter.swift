import Foundation

/// Custom application adapter for macOS Figma Desktop (Electron four-zone canvas layout).
public struct FigmaAdapter: AppAdapter {
    public let spec = AppAdapterSpec(
        id: "figma",
        displayName: GeneratedPolicyCatalog.displayName(forAdapter: "figma", fallback: "Figma"),
        matchBundleIds: GeneratedPolicyCatalog.bundleIds(forAdapter: "figma"),
        activation: .enhancedUI,
        windowAnchor: .allowUnfocusedWindow,
        staticTextProbe: .boundedRangeProbe(maxUnits: 256),
        preferredRoles: [
            "AXWebArea",
            "AXHeading",
            "AXStaticText",
            "AXTextField",
            "AXTextArea",
            "AXComboBox",
            "AXCheckBox",
            "AXRadioButton",
            "AXButton",
            "AXRow",
        ],
        ignoredRoles: ["AXMenuBar", "AXMenu", "AXMenuItem", "AXToolbar", "AXScrollBar", "AXSlider"],
        pageSize: 16,
        maxNodeTextUnits: 256,
        blockPrivateWindows: false,
        collapseEmptyContainers: true
    )

    private struct WebAreaPair {
        let tabBar: AXNodeInfo?
        let main: AXNodeInfo
    }

    private struct LandmarkZones {
        let main: AXNodeInfo
        let rightSidebar: AXNodeInfo?
        let leftSidebar: AXNodeInfo?
    }

    private struct ZoneBudget {
        let canvasLimit: Int
        let rightReserve: Int
        let leftReserve: Int
    }

    private static let maxShellDepth = 12
    private static let maxShellVisits = 64
    private static let maxLandmarkDepth = 12
    private static let maxLandmarkVisits = 96
    private static let maxZoneDepth = 12
    private static let maxTabDepth = 10
    private static let maxTabVisits = 64
    private static let maxCanvasVisits = 80
    private static let maxSidebarVisits = 120

    private static let ignoredChromeRoles: Set<String> = [
        "AXToolbar", "AXMenuBar", "AXMenu", "AXMenuItem", "AXScrollBar", "AXSlider", "AXImage",
    ]
    private static let shellSkippedRoles: Set<String> = [
        "AXButton", "AXToolbar", "AXMenuBar", "AXMenu", "AXMenuItem",
        "AXScrollBar", "AXSlider", "AXStaticText", "AXTextField", "AXTextArea", "AXImage",
    ]
    private static let landmarkLocatorSkippedRoles: Set<String> = [
        "AXButton", "AXToolbar", "AXMenuBar", "AXMenu", "AXMenuItem",
        "AXScrollBar", "AXSlider", "AXStaticText", "AXTextField", "AXTextArea",
        "AXComboBox", "AXCheckBox", "AXRadioButton", "AXTabButton", "AXTabGroup",
        "AXTable", "AXColumn", "AXOutline", "AXList", "AXImage", "AXHeading", "AXLink",
    ]
    private static let tabChromeNoise: Set<String> = [
        "Close tab",
        "New file",
        "Open tabs and recently closed items",
    ]
    private static let rightSidebarChromeNoise: Set<String> = [
        "Apply variable",
        "Apply variable mode",
        "Apply variable/property",
        "Toggle visibility",
        "Prototype view",
        "Add fill",
        "Add stroke",
        "Add effect",
        "Add layout guide",
        "Add export settings",
        "Align left",
        "Align horizontal centers",
        "Align right",
        "Align top",
        "Align vertical centers",
        "Align bottom",
        "Distribute horizontal spacing",
        "Distribute vertical spacing",
        "Ignore auto layout",
        "Edit object",
        "Create link",
        "Create instance swap property",
        "Component configuration",
        "Edit template style",
        "Remix template colors",
        "Adjust tone",
        "Resize handle",
        "Select matching layers",
        "More actions",
        "Present",
        "Share",
        "Help",
        "Multiplayer tools",
    ]
    private static let leftSidebarChromeNoise: Set<String> = [
        "Minimize UI",
        "Collapse layers",
        "Find",
        "Add new page",
        "Navigation Bar",
        "Resize handle",
    ]
    private static let leftSidebarItemRoles: Set<String> = [
        "AXRow", "AXCell", "AXStaticText", "AXHeading",
        "AXButton", "AXRadioButton", "AXTabButton", "AXTextField", "AXTextArea",
    ]

    public init() {}

    public func extractSurface(context: SafeAXContext) -> CustomSurfaceResult? {
        guard let rootInfo = context.inspect(context.root), !context.isAborted else { return nil }
        guard let webAreas = locateWebAreas(context: context, rootInfo: rootInfo), !context.isAborted else { return nil }
        // Fall back to standard weighted traversal on Home / File Browser screens without canvas.
        guard let zones = locateLandmarks(context: context, mainWebArea: webAreas.main), !context.isAborted else {
            return nil
        }

        var emitter = SurfaceNodeEmitter(context: context)
        var truncated = false

        // Zone 1: Root container + Main AXWebArea (title + Figma URL) + Open File Tabs.
        let rootText = webAreas.main.handle == context.root ? context.displayText(of: webAreas.main.handle) : nil
        emitter.emit(rootInfo, parent: nil, role: "container", text: rootText)
        if webAreas.main.handle != context.root, emitter.remainingSlots > 0 {
            emitter.emit(
                webAreas.main,
                parent: context.root,
                role: "container",
                text: context.displayText(of: webAreas.main.handle)
            )
        }
        if let tabBar = webAreas.tabBar {
            extractTabBar(context: context, tabBarWebArea: tabBar, mainWebArea: webAreas.main, emitter: &emitter)
        }
        if context.isAborted { return nil }

        let budget = computeZoneBudget(
            remainingAfterHeader: emitter.remainingSlots,
            hasRight: zones.rightSidebar != nil,
            hasLeft: zones.leftSidebar != nil
        )

        // Zone 2: Selected Canvas Hierarchy (AXLandmarkMain).
        extractCanvas(
            context: context,
            mainWebArea: webAreas.main,
            landmarkMain: zones.main,
            limit: budget.canvasLimit,
            emitter: &emitter,
            truncated: &truncated
        )
        if context.isAborted { return nil }

        // Zone 3: Right Design/Prototype Inspector.
        if let rightSidebar = zones.rightSidebar {
            let remainingForRight = max(0, emitter.remainingSlots - budget.leftReserve)
            let rightLimit = zones.leftSidebar != nil
                ? min(max(budget.rightReserve, 28), remainingForRight)
                : emitter.remainingSlots
            extractRightSidebar(
                context: context,
                mainWebArea: webAreas.main,
                rightSidebar: rightSidebar,
                limit: rightLimit,
                emitter: &emitter,
                truncated: &truncated
            )
        }
        if context.isAborted { return nil }

        // Zone 4: Left Sidebar (visible file header + in-viewport Pages and Layers items).
        if let leftSidebar = zones.leftSidebar {
            extractLeftSidebar(
                context: context,
                mainWebArea: webAreas.main,
                leftSidebar: leftSidebar,
                emitter: &emitter,
                truncated: &truncated
            )
        }
        if context.isAborted { return nil }

        return CustomSurfaceResult(
            nodes: emitter.nodes,
            complete: false,
            missingReasons: truncated ? ["tree-output-budget"] : []
        )
    }

    // MARK: - Zone 1a: Locate Shell WebAreas

    private func locateWebAreas(context: SafeAXContext, rootInfo: AXNodeInfo) -> WebAreaPair? {
        var webAreas: [AXNodeInfo] = []
        AXSubtreeHelper.boundedBFS(
            context: context,
            rootInfo: rootInfo,
            maxDepth: Self.maxShellDepth,
            maxVisits: Self.maxShellVisits
        ) { info, _, isRoot in
            if info.role == "AXWebArea" {
                webAreas.append(info)
                if webAreas.count >= 2 {
                    let hasTabCandidate = webAreas.contains { area in
                        if let rect = context.bounds(of: area.handle)?.bounds, rect.height > 0 {
                            return rect.height <= 60
                        }
                        return area.label == "Figma"
                    }
                    let hasMainCandidate = webAreas.contains { area in
                        if let rect = context.bounds(of: area.handle)?.bounds, rect.height > 0 {
                            return rect.height > 100
                        }
                        return area.label != "Figma"
                    }
                    if hasTabCandidate && hasMainCandidate { return .stop }
                }
                return .skipChildren
            }
            if !isRoot, Self.shellSkippedRoles.contains(info.role) {
                return .skipChildren
            }
            return .expand(limit: 32)
        }
        guard !context.isAborted else { return nil }

        var tabBarWebArea: AXNodeInfo?
        var mainWebArea: AXNodeInfo?
        var largestMainArea: Double = -1
        for area in webAreas {
            if let rect = context.bounds(of: area.handle)?.bounds, rect.width > 0, rect.height > 0 {
                if rect.height <= 60 {
                    if tabBarWebArea == nil { tabBarWebArea = area }
                } else if rect.height > 100 {
                    let areaSize = rect.width * rect.height
                    if areaSize > largestMainArea {
                        largestMainArea = areaSize
                        mainWebArea = area
                    }
                } else if mainWebArea == nil {
                    mainWebArea = area
                }
            } else if area.label == "Figma" {
                if tabBarWebArea == nil { tabBarWebArea = area }
            } else if mainWebArea == nil {
                mainWebArea = area
            }
        }
        if mainWebArea == nil, webAreas.count == 1, let only = webAreas.first {
            mainWebArea = only
            tabBarWebArea = nil
        }
        guard let mainWebArea else { return nil }
        return WebAreaPair(tabBar: tabBarWebArea, main: mainWebArea)
    }

    // MARK: - Zone 1b: Locate Canvas & Sidebar Landmarks

    private func locateLandmarks(context: SafeAXContext, mainWebArea: AXNodeInfo) -> LandmarkZones? {
        var landmarkMain: AXNodeInfo?
        var rightSidebar: AXNodeInfo?
        var leftSidebar: AXNodeInfo?

        AXSubtreeHelper.boundedBFS(
            context: context,
            rootInfo: mainWebArea,
            maxDepth: Self.maxLandmarkDepth,
            maxVisits: Self.maxLandmarkVisits
        ) { info, _, isRoot in
            if !isRoot {
                if info.subrole == "AXLandmarkMain" {
                    landmarkMain = info
                    return (rightSidebar != nil && leftSidebar != nil) ? .stop : .skipChildren
                }
                if info.subrole == "AXLandmarkRegion" {
                    let lowered = info.label?.lowercased()
                    if lowered == "right sidebar" {
                        rightSidebar = info
                        return (landmarkMain != nil && leftSidebar != nil) ? .stop : .skipChildren
                    }
                    if lowered == "left sidebar" {
                        leftSidebar = info
                        return (landmarkMain != nil && rightSidebar != nil) ? .stop : .skipChildren
                    }
                }
                if Self.landmarkLocatorSkippedRoles.contains(info.role) {
                    return .skipChildren
                }
            }
            if landmarkMain != nil && rightSidebar != nil && leftSidebar != nil {
                return .stop
            }
            return .expand(limit: 32)
        }
        guard !context.isAborted, let landmarkMain else { return nil }
        return LandmarkZones(main: landmarkMain, rightSidebar: rightSidebar, leftSidebar: leftSidebar)
    }

    // MARK: - Zone 1c: Extract Top File Tab Bar

    private func extractTabBar(
        context: SafeAXContext,
        tabBarWebArea: AXNodeInfo,
        mainWebArea: AXNodeInfo,
        emitter: inout SurfaceNodeEmitter
    ) {
        guard tabBarWebArea.handle != context.root,
              tabBarWebArea.handle != mainWebArea.handle,
              emitter.remainingSlots >= 2,
              context.canContinue,
              !context.isAborted else { return }

        let maxTabItems = min(10, max(1, emitter.remainingSlots - 1))
        var collectedTabs: [(AXNodeInfo, String)] = []

        AXSubtreeHelper.boundedBFS(
            context: context,
            rootInfo: tabBarWebArea,
            maxDepth: Self.maxTabDepth,
            maxVisits: Self.maxTabVisits
        ) { info, _, isRoot in
            guard collectedTabs.count < maxTabItems else { return .stop }
            if !isRoot {
                if Self.ignoredChromeRoles.contains(info.role) || emitter.hasZeroSize(info.handle) {
                    return .skipChildren
                }
            }
            if info.role == "AXRadioButton" || info.role == "AXTabButton" {
                var tabLabel = context.displayText(of: info.handle)
                if tabLabel == nil, info.childCount > 0,
                   let tabChildren = context.children(of: info.handle, offset: 0, limit: min(info.childCount, 4)) {
                    for child in tabChildren where context.canContinue && !context.isAborted {
                        if let childInfo = context.inspect(child), childInfo.role == "AXStaticText",
                           let raw = context.text(of: child) {
                            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                            if !trimmed.isEmpty, !isPrivateUseOnlyText(trimmed) {
                                tabLabel = trimmed
                                break
                            }
                        }
                    }
                }
                if let tabLabel, !tabLabel.isEmpty, !isPrivateUseOnlyText(tabLabel),
                   !Self.tabChromeNoise.contains(tabLabel) {
                    collectedTabs.append((info, tabLabel))
                    if collectedTabs.count >= maxTabItems { return .stop }
                }
                return .skipChildren
            }
            if info.role == "AXButton" || info.role == "AXStaticText"
                || info.role == "AXTextField" || info.role == "AXTextArea" {
                return .skipChildren
            }
            return .expand(limit: 24)
        }

        guard !collectedTabs.isEmpty,
              emitter.emit(
                  tabBarWebArea,
                  parent: context.root,
                  role: "container",
                  text: context.displayText(of: tabBarWebArea.handle)
              ) else { return }
        for (tabInfo, tabText) in collectedTabs where emitter.remainingSlots > 0 {
            emitter.emit(tabInfo, parent: tabBarWebArea.handle, role: "container", text: tabText)
        }
    }

    // MARK: - Zone 2: Extract Selected Canvas Hierarchy

    private func extractCanvas(
        context: SafeAXContext,
        mainWebArea: AXNodeInfo,
        landmarkMain: AXNodeInfo,
        limit canvasLimit: Int,
        emitter: inout SurfaceNodeEmitter,
        truncated: inout Bool
    ) {
        guard canvasLimit > 0,
              emitter.emit(
                  landmarkMain,
                  parent: mainWebArea.handle,
                  role: "container",
                  text: context.displayText(of: landmarkMain.handle)
              ) else { return }

        var canvasEmitted = 1
        var canvasVisits = 0
        var canvasVisited: Set<AXNodeHandle> = [landmarkMain.handle]

        func walk(_ parentInfo: AXNodeInfo, emittedParent: AXNodeHandle, depth: Int) {
            guard canvasEmitted < canvasLimit,
                  emitter.remainingSlots > 0,
                  canvasVisits < Self.maxCanvasVisits,
                  depth < Self.maxZoneDepth,
                  parentInfo.childCount > 0,
                  context.canContinue,
                  !context.isAborted else {
                if parentInfo.childCount > 0 && canvasEmitted >= canvasLimit { truncated = true }
                return
            }
            let pageLimit = min(parentInfo.childCount, 24)
            if parentInfo.childCount > pageLimit { truncated = true }
            guard let children = context.children(of: parentInfo.handle, offset: 0, limit: pageLimit) else { return }
            for child in children {
                guard canvasEmitted < canvasLimit, emitter.remainingSlots > 0 else {
                    truncated = true
                    return
                }
                guard canvasVisits < Self.maxCanvasVisits, context.canContinue, !context.isAborted else { return }
                guard canvasVisited.insert(child).inserted else { continue }
                canvasVisits += 1
                guard let info = context.inspect(child), !Self.ignoredChromeRoles.contains(info.role) else { continue }
                let isFocusNode = (context.focus == info.handle) || info.isFocused
                if info.subrole == "AXApplicationGroup" {
                    let label = context.displayText(of: info.handle)
                    var nextParent = emittedParent
                    if (label != nil || isFocusNode),
                       emitter.emit(info, parent: emittedParent, role: "container", text: label) {
                        canvasEmitted += 1
                        nextParent = info.handle
                    }
                    if info.childCount > 0 {
                        walk(info, emittedParent: nextParent, depth: depth + 1)
                    }
                } else if info.role == "AXStaticText" {
                    guard let raw = context.text(of: info.handle) else { continue }
                    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty, !isPrivateUseOnlyText(trimmed), trimmed != "Dimensions" else { continue }
                    if emitter.emit(info, parent: emittedParent, role: "text", text: trimmed) {
                        canvasEmitted += 1
                    }
                } else if info.role == "AXTextField" || info.role == "AXTextArea" {
                    guard let raw = context.text(of: info.handle) else { continue }
                    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard isFocusNode || (!trimmed.isEmpty && !isPrivateUseOnlyText(trimmed)) else { continue }
                    if emitter.emit(info, parent: emittedParent, role: "editable", text: raw) {
                        canvasEmitted += 1
                    }
                } else if info.role == "AXHeading" {
                    if let label = context.displayText(of: info.handle),
                       !isPrivateUseOnlyText(label),
                       label != "Dimensions",
                       emitter.emit(info, parent: emittedParent, role: "text", text: label) {
                        canvasEmitted += 1
                    } else if info.childCount > 0 {
                        walk(info, emittedParent: emittedParent, depth: depth + 1)
                    }
                } else if info.childCount > 0 {
                    walk(info, emittedParent: emittedParent, depth: depth + 1)
                }
            }
        }

        walk(landmarkMain, emittedParent: landmarkMain.handle, depth: 0)
    }

    // MARK: - Zone 3: Extract Right Design/Prototype Inspector

    private func extractRightSidebar(
        context: SafeAXContext,
        mainWebArea: AXNodeInfo,
        rightSidebar: AXNodeInfo,
        limit rightLimit: Int,
        emitter: inout SurfaceNodeEmitter,
        truncated: inout Bool
    ) {
        guard rightLimit > 0,
              emitter.remainingSlots > 0,
              context.canContinue,
              emitter.emit(
                  rightSidebar,
                  parent: mainWebArea.handle,
                  role: "container",
                  text: context.displayText(of: rightSidebar.handle)
              ) else { return }

        var rightEmitted = 1
        var rightVisits = 0
        var rightVisited: Set<AXNodeHandle> = [rightSidebar.handle]

        func walk(_ parentInfo: AXNodeInfo, emittedParent: AXNodeHandle, parentText: String?, depth: Int) {
            guard rightEmitted < rightLimit,
                  emitter.remainingSlots > 0,
                  rightVisits < Self.maxSidebarVisits,
                  depth < Self.maxZoneDepth,
                  parentInfo.childCount > 0,
                  context.canContinue,
                  !context.isAborted else {
                if parentInfo.childCount > 0 && rightEmitted >= rightLimit { truncated = true }
                return
            }
            let pageLimit = min(parentInfo.childCount, 24)
            if parentInfo.childCount > pageLimit { truncated = true }
            guard let children = context.children(of: parentInfo.handle, offset: 0, limit: pageLimit) else { return }
            for child in children {
                guard rightEmitted < rightLimit, emitter.remainingSlots > 0 else {
                    truncated = true
                    return
                }
                guard rightVisits < Self.maxSidebarVisits, context.canContinue, !context.isAborted else { return }
                guard rightVisited.insert(child).inserted else { continue }
                rightVisits += 1
                guard let info = context.inspect(child),
                      !Self.ignoredChromeRoles.contains(info.role),
                      !emitter.hasZeroSize(info.handle) else { continue }
                if let rawLabel = info.label, Self.rightSidebarChromeNoise.contains(rawLabel) {
                    continue
                }
                let isFocusNode = (context.focus == info.handle) || info.isFocused
                switch info.role {
                case "AXRadioButton", "AXTabButton", "AXButton", "AXCheckBox":
                    if let label = context.displayText(of: info.handle),
                       !isPrivateUseOnlyText(label),
                       !Self.rightSidebarChromeNoise.contains(label) {
                        if emitter.emit(info, parent: emittedParent, role: "container", text: label) {
                            rightEmitted += 1
                        }
                    } else if info.childCount > 0 {
                        walk(info, emittedParent: emittedParent, parentText: parentText, depth: depth + 1)
                    }
                case "AXHeading":
                    if let label = context.displayText(of: info.handle),
                       !isPrivateUseOnlyText(label),
                       !Self.rightSidebarChromeNoise.contains(label) {
                        if emitter.emit(info, parent: emittedParent, role: "text", text: label) {
                            rightEmitted += 1
                        }
                    } else if info.childCount > 0 {
                        walk(info, emittedParent: emittedParent, parentText: parentText, depth: depth + 1)
                    }
                case "AXComboBox", "AXPopUpButton":
                    var nextParent = emittedParent
                    var nextParentText = parentText
                    if let label = context.displayText(of: info.handle),
                       !isPrivateUseOnlyText(label),
                       !Self.rightSidebarChromeNoise.contains(label),
                       emitter.emit(info, parent: emittedParent, role: "container", text: label) {
                        rightEmitted += 1
                        nextParent = info.handle
                        nextParentText = label
                    }
                    if info.childCount > 0 {
                        walk(info, emittedParent: nextParent, parentText: nextParentText, depth: depth + 1)
                    }
                case "AXTextField", "AXTextArea":
                    guard let raw = context.text(of: info.handle) else { continue }
                    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard isFocusNode || (!trimmed.isEmpty && !isPrivateUseOnlyText(trimmed)) else { continue }
                    if emitter.emit(info, parent: emittedParent, role: "editable", text: raw) {
                        rightEmitted += 1
                    }
                case "AXStaticText":
                    guard let raw = context.text(of: info.handle) else { continue }
                    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty,
                          !isPrivateUseOnlyText(trimmed),
                          !Self.rightSidebarChromeNoise.contains(trimmed),
                          trimmed != parentText else { continue }
                    if emitter.emit(info, parent: emittedParent, role: "text", text: trimmed) {
                        rightEmitted += 1
                    }
                default:
                    if info.childCount > 0 {
                        walk(info, emittedParent: emittedParent, parentText: parentText, depth: depth + 1)
                    }
                }
            }
        }

        walk(rightSidebar, emittedParent: rightSidebar.handle, parentText: nil, depth: 0)
    }

    // MARK: - Zone 4: Extract Left Sidebar

    private func extractLeftSidebar(
        context: SafeAXContext,
        mainWebArea: AXNodeInfo,
        leftSidebar: AXNodeInfo,
        emitter: inout SurfaceNodeEmitter,
        truncated: inout Bool
    ) {
        guard emitter.remainingSlots > 0, !emitter.contains(leftSidebar.handle), context.canContinue else { return }
        let leftSidebarBounds = context.bounds(of: leftSidebar.handle)?.bounds
        guard emitter.emit(
            leftSidebar,
            parent: mainWebArea.handle,
            role: "container",
            text: context.displayText(of: leftSidebar.handle)
        ) else { return }

        var leftVisits = 0
        var leftVisited: Set<AXNodeHandle> = [leftSidebar.handle]

        func isVisibleInLeftSidebar(_ handle: AXNodeHandle, isContainer: Bool) -> Bool {
            guard let rect = context.bounds(of: handle)?.bounds else { return true }
            guard rect.width > 0, rect.height > 1 else { return false }
            if let sidebarRect = leftSidebarBounds, rect.y >= sidebarRect.y + sidebarRect.height {
                return false
            }
            return isContainer ? (rect.y + rect.height > 0) : (rect.y >= 0)
        }

        func walk(_ parentInfo: AXNodeInfo, depth: Int) {
            guard emitter.remainingSlots > 0,
                  leftVisits < Self.maxSidebarVisits,
                  depth < Self.maxZoneDepth,
                  parentInfo.childCount > 0,
                  context.canContinue,
                  !context.isAborted else {
                if parentInfo.childCount > 0 && emitter.remainingSlots == 0 { truncated = true }
                return
            }
            let pageCap = ["AXColumn", "AXTable", "AXOutline", "AXList"].contains(parentInfo.role) ? 64 : 24
            let pageLimit = min(parentInfo.childCount, pageCap)
            if parentInfo.childCount > pageLimit { truncated = true }
            guard let children = context.children(of: parentInfo.handle, offset: 0, limit: pageLimit) else { return }
            for child in children {
                guard emitter.remainingSlots > 0 else {
                    truncated = true
                    return
                }
                guard leftVisits < Self.maxSidebarVisits, context.canContinue, !context.isAborted else { return }
                guard leftVisited.insert(child).inserted else { continue }
                leftVisits += 1
                guard let info = context.inspect(child), !Self.ignoredChromeRoles.contains(info.role) else { continue }
                if let rawLabel = info.label, Self.leftSidebarChromeNoise.contains(rawLabel) { continue }
                let isItem = Self.leftSidebarItemRoles.contains(info.role)
                guard isVisibleInLeftSidebar(info.handle, isContainer: !isItem) else { continue }
                let isFocusNode = (context.focus == info.handle) || info.isFocused
                switch info.role {
                case "AXRow", "AXCell", "AXRadioButton", "AXTabButton", "AXButton":
                    if let label = context.displayText(of: info.handle),
                       !isPrivateUseOnlyText(label),
                       !Self.leftSidebarChromeNoise.contains(label) {
                        emitter.emit(info, parent: leftSidebar.handle, role: "container", text: label)
                    } else if info.childCount > 0 {
                        walk(info, depth: depth + 1)
                    }
                case "AXHeading":
                    if let label = context.displayText(of: info.handle),
                       !isPrivateUseOnlyText(label),
                       !Self.leftSidebarChromeNoise.contains(label) {
                        emitter.emit(info, parent: leftSidebar.handle, role: "text", text: label)
                    } else if info.childCount > 0 {
                        walk(info, depth: depth + 1)
                    }
                case "AXTextField", "AXTextArea":
                    guard let raw = context.text(of: info.handle) else { continue }
                    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard isFocusNode || (!trimmed.isEmpty && !isPrivateUseOnlyText(trimmed)) else { continue }
                    emitter.emit(info, parent: leftSidebar.handle, role: "editable", text: raw)
                case "AXStaticText":
                    guard let raw = context.text(of: info.handle) else { continue }
                    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty,
                          !isPrivateUseOnlyText(trimmed),
                          !Self.leftSidebarChromeNoise.contains(trimmed) else { continue }
                    emitter.emit(info, parent: leftSidebar.handle, role: "text", text: trimmed)
                default:
                    if info.childCount > 0 {
                        walk(info, depth: depth + 1)
                    }
                }
            }
        }

        walk(leftSidebar, depth: 0)
    }

    // MARK: - Proportional Zone Slot Reservation

    private func computeZoneBudget(remainingAfterHeader: Int, hasRight: Bool, hasLeft: Bool) -> ZoneBudget {
        let reservePool = max(0, remainingAfterHeader - 1)
        let desiredRight = hasRight ? min(24, max(18, remainingAfterHeader * 45 / 100)) : 0
        let desiredLeft = hasLeft ? min(18, max(8, remainingAfterHeader * 25 / 100)) : 0
        let rightReserve: Int
        let leftReserve: Int
        if desiredRight + desiredLeft <= reservePool {
            rightReserve = desiredRight
            leftReserve = desiredLeft
        } else if reservePool == 0 {
            rightReserve = 0
            leftReserve = 0
        } else {
            rightReserve = hasRight ? max(1, reservePool * 2 / 3) : 0
            leftReserve = hasLeft ? max(0, reservePool - rightReserve) : 0
        }
        return ZoneBudget(
            canvasLimit: max(0, remainingAfterHeader - rightReserve - leftReserve),
            rightReserve: rightReserve,
            leftReserve: leftReserve
        )
    }
}
