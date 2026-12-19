/// Lookup helpers binding adapter metadata directly to the generated policy catalog SSOT.
extension GeneratedPolicyCatalog {
    static func bundleIds(forAdapter id: String) -> Set<String> {
        Set(builtInAdapters.first(where: { $0.id == id })?.bundleIds ?? [])
    }

    static func displayName(forAdapter id: String, fallback: String) -> String {
        builtInAdapters.first(where: { $0.id == id })?.displayName ?? fallback
    }
}

/// Data-driven adapter for all purely declarative applications.
/// Adding a new declarative app requires only adding a spec entry here and in `policy-catalog.json`.
public struct DeclarativeAdapter: AppAdapter, Equatable {
    public let spec: AppAdapterSpec

    public init(spec: AppAdapterSpec) {
        self.spec = spec
    }

    public static let generic = DeclarativeAdapter(spec: AppAdapterSpec(
        id: "generic",
        displayName: GeneratedPolicyCatalog.displayName(forAdapter: "generic", fallback: "Generic Desktop Adapter"),
        matchBundleIds: GeneratedPolicyCatalog.bundleIds(forAdapter: "generic"),
        activation: .none,
        windowAnchor: .allowUnfocusedWindow,
        staticTextProbe: .standard,
        preferredRoles: ["AXTextArea", "AXTextField", "AXStaticText", "AXWebArea"],
        ignoredRoles: ["AXMenuBar", "AXMenu", "AXScrollBar"],
        pageSize: 16,
        maxNodeTextUnits: 256,
        collapseEmptyContainers: true,
        surfaceMode: .axWithVisualFallback
    ))

    public static let vscodeFamily = DeclarativeAdapter(spec: AppAdapterSpec(
        id: "vscode-family",
        displayName: GeneratedPolicyCatalog.displayName(forAdapter: "vscode-family", fallback: "VSCode & Electron Editors"),
        matchBundleIds: GeneratedPolicyCatalog.bundleIds(forAdapter: "vscode-family"),
        activation: .manualAccessibility,
        windowAnchor: .allowUnfocusedWindow,
        staticTextProbe: .boundedRangeProbe(maxUnits: 256),
        preferredRoles: [
            "AXTextArea",
            "AXWebArea",
            "AXDocument",
            "AXTabGroup",
            "AXTabButton",
            "AXRadioButton",
            "AXHeading",
            "AXScrollArea",
            "AXTextField",
            "AXStaticText",
        ],
        ignoredRoles: ["AXMenuBar", "AXMenu", "AXMenuItem", "AXToolbar", "AXScrollBar"],
        ignoredSubroles: ["AXApplicationStatus"],
        pageSize: 16,
        maxNodeTextUnits: 256,
        collapseEmptyContainers: true
    ))

    public static let browserFamily = DeclarativeAdapter(spec: AppAdapterSpec(
        id: "browser-family",
        displayName: GeneratedPolicyCatalog.displayName(forAdapter: "browser-family", fallback: "Web Browsers (Chromium & Firefox)"),
        matchBundleIds: GeneratedPolicyCatalog.bundleIds(forAdapter: "browser-family"),
        activation: .manualAccessibility,
        windowAnchor: .allowUnfocusedWindow,
        staticTextProbe: .standard,
        preferredRoles: ["AXWebArea", "AXDocument", "AXHeading", "AXStaticText", "AXTextArea", "AXTextField", "AXLink", "AXScrollArea"],
        ignoredRoles: ["AXMenuBar", "AXMenu", "AXMenuItem", "AXScrollBar"],
        pageSize: 16,
        maxNodeTextUnits: 256,
        blockPrivateWindows: true,
        collapseEmptyContainers: true
    ))

    public static let terminalFamily = DeclarativeAdapter(spec: AppAdapterSpec(
        id: "terminal-family",
        displayName: GeneratedPolicyCatalog.displayName(forAdapter: "terminal-family", fallback: "Terminals & CLI"),
        matchBundleIds: GeneratedPolicyCatalog.bundleIds(forAdapter: "terminal-family"),
        activation: .none,
        windowAnchor: .allowUnfocusedWindow,
        staticTextProbe: .standard,
        preferredRoles: ["AXTextArea", "AXScrollArea", "AXStaticText", "AXTextField"],
        ignoredRoles: ["AXMenuBar", "AXMenu", "AXScrollBar"],
        pageSize: 16,
        maxNodeTextUnits: 1024
    ))

    public static let qq = DeclarativeAdapter(spec: AppAdapterSpec(
        id: "qq",
        displayName: GeneratedPolicyCatalog.displayName(forAdapter: "qq", fallback: "Tencent QQ"),
        matchBundleIds: GeneratedPolicyCatalog.bundleIds(forAdapter: "qq"),
        activation: .manualAccessibility,
        windowAnchor: .allowUnfocusedWindow,
        staticTextProbe: .boundedRangeProbe(maxUnits: 256),
        preferredRoles: ["AXWebArea", "AXList", "AXTable", "AXRow", "AXScrollArea", "AXStaticText", "AXTextArea", "AXTextField"],
        ignoredRoles: ["AXMenuBar", "AXMenu", "AXScrollBar"],
        pageSize: 16,
        maxNodeTextUnits: 256,
        paneHeaderBand: .chatHeader,
        chatPaneViewport: .multiColumnChat
    ))

    public static let feishu = DeclarativeAdapter(spec: AppAdapterSpec(
        id: "feishu",
        displayName: GeneratedPolicyCatalog.displayName(forAdapter: "feishu", fallback: "Feishu / Lark"),
        matchBundleIds: GeneratedPolicyCatalog.bundleIds(forAdapter: "feishu"),
        activation: .manualAccessibility,
        windowAnchor: .allowUnfocusedWindow,
        staticTextProbe: .boundedRangeProbe(maxUnits: 256),
        preferredRoles: ["AXWebArea", "AXList", "AXScrollArea", "AXStaticText", "AXTextArea", "AXTextField"],
        ignoredRoles: ["AXMenuBar", "AXMenu", "AXScrollBar"],
        pageSize: 16,
        maxNodeTextUnits: 256,
        collapseEmptyContainers: true,
        paneHeaderBand: .chatHeader
    ))

    public static let slack = DeclarativeAdapter(spec: AppAdapterSpec(
        id: "slack",
        displayName: GeneratedPolicyCatalog.displayName(forAdapter: "slack", fallback: "Slack"),
        matchBundleIds: GeneratedPolicyCatalog.bundleIds(forAdapter: "slack"),
        activation: .manualAccessibility,
        windowAnchor: .allowUnfocusedWindow,
        staticTextProbe: .boundedRangeProbe(maxUnits: 256),
        preferredRoles: ["AXWebArea", "AXList", "AXScrollArea", "AXStaticText", "AXTextArea", "AXTextField"],
        ignoredRoles: ["AXMenuBar", "AXMenu", "AXScrollBar"],
        pageSize: 16,
        maxNodeTextUnits: 256,
        collapseEmptyContainers: true
    ))

    public static let typora = DeclarativeAdapter(spec: AppAdapterSpec(
        id: "typora",
        displayName: GeneratedPolicyCatalog.displayName(forAdapter: "typora", fallback: "Typora"),
        matchBundleIds: GeneratedPolicyCatalog.bundleIds(forAdapter: "typora"),
        activation: .enhancedUI,
        windowAnchor: .allowUnfocusedWindow,
        staticTextProbe: .standard,
        preferredRoles: ["AXWebArea", "AXDocument", "AXTextArea", "AXHeading", "AXStaticText", "AXTextField", "AXScrollArea"],
        ignoredRoles: ["AXMenuBar", "AXMenu", "AXMenuItem", "AXToolbar", "AXScrollBar"],
        pageSize: 16,
        maxNodeTextUnits: 512
    ))
}
