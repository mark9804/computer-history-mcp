import Foundation

public enum AXActivationMode: String, Codable, Equatable, Sendable {
    case none
    case manualAccessibility = "manual"
    case enhancedUI = "enhanced"
}

public enum WindowAnchorPolicy: String, Codable, Equatable, Sendable {
    case focusedOnly
    case allowTopLevelFallback
    case allowUnfocusedWindow

    public var allowsTopLevelFallback: Bool {
        self == .allowTopLevelFallback || self == .allowUnfocusedWindow
    }

    public var allowsUnfocusedWindow: Bool {
        self == .allowUnfocusedWindow
    }
}

public enum StaticTextPolicy: Equatable, Sendable {
    case standard
    case boundedRangeProbe(maxUnits: Int)
}

/// Non-authorizing adapter hint describing whether Layer 1 visual OCR fallback
/// may activate on opaque windows when the user explicitly opts the app in.
public enum SurfaceCaptureMode: String, Codable, Equatable, Sendable {
    case axOnly = "ax-only"
    case axWithVisualFallback = "ax-with-visual-fallback"
    case visualPreferred = "visual-preferred"
}

/// Declarative geometry band locating a pane header directly above a primary
/// content container (such as QQ / Feishu chat headers) from cached bounds.
public struct PaneHeaderBandPolicy: Equatable, Sendable {
    public static let chatHeader = PaneHeaderBandPolicy()

    public let minContentHeight: Double
    public let minHeaderHeight: Double
    public let maxHeaderHeight: Double
    public let topTolerance: Double
    public let bottomTolerance: Double
    public let maxRelativeDepth: Int
    public let maxProbes: Int
    public let maxTextHits: Int

    public init(
        minContentHeight: Double = 200,
        minHeaderHeight: Double = 24,
        maxHeaderHeight: Double = 120,
        topTolerance: Double = 4,
        bottomTolerance: Double = 8,
        maxRelativeDepth: Int = 6,
        maxProbes: Int = 12,
        maxTextHits: Int = 2
    ) {
        self.minContentHeight = max(0, minContentHeight)
        self.minHeaderHeight = max(0, minHeaderHeight)
        self.maxHeaderHeight = max(self.minHeaderHeight, maxHeaderHeight)
        self.topTolerance = max(0, topTolerance)
        self.bottomTolerance = max(0, bottomTolerance)
        self.maxRelativeDepth = min(16, max(1, maxRelativeDepth))
        self.maxProbes = min(32, max(1, maxProbes))
        self.maxTextHits = min(8, max(1, maxTextHits))
    }
}

/// Declarative geometry policy pruning auxiliary left/right sidebars and
/// collapsed virtualized stubs in multi-column chat windows (such as QQ NT)
/// while preserving top-bar profile chrome and the active chat column.
public struct ChatPaneViewportPolicy: Equatable, Sendable {
    public static let multiColumnChat = ChatPaneViewportPolicy()

    public let topChromeBandHeight: Double
    public let leftSidebarMaxRightRatio: Double
    public let rightSidebarMinLeftRatio: Double
    public let rightSidebarMaxWidthRatio: Double
    public let auxiliaryColumnMinHeightRatio: Double
    public let composerMinWidthRatio: Double
    public let composerMinTopRatio: Double
    public let columnBoundaryInset: Double
    public let minSubstantiveHeight: Double

    public init(
        topChromeBandHeight: Double = 36,
        leftSidebarMaxRightRatio: Double = 0.31,
        rightSidebarMinLeftRatio: Double = 0.72,
        rightSidebarMaxWidthRatio: Double = 0.28,
        auxiliaryColumnMinHeightRatio: Double = 0.45,
        composerMinWidthRatio: Double = 0.35,
        composerMinTopRatio: Double = 0.50,
        columnBoundaryInset: Double = 2,
        minSubstantiveHeight: Double = 4
    ) {
        self.topChromeBandHeight = Self.clampNonNegative(topChromeBandHeight, default: 36, max: 240)
        self.leftSidebarMaxRightRatio = Self.clampRatio(leftSidebarMaxRightRatio, default: 0.31)
        self.rightSidebarMinLeftRatio = Self.clampRatio(rightSidebarMinLeftRatio, default: 0.72)
        self.rightSidebarMaxWidthRatio = Self.clampRatio(rightSidebarMaxWidthRatio, default: 0.28)
        self.auxiliaryColumnMinHeightRatio = Self.clampRatio(auxiliaryColumnMinHeightRatio, default: 0.45)
        self.composerMinWidthRatio = Self.clampRatio(composerMinWidthRatio, default: 0.35)
        self.composerMinTopRatio = Self.clampRatio(composerMinTopRatio, default: 0.50)
        self.columnBoundaryInset = Self.clampNonNegative(columnBoundaryInset, default: 2, max: 64)
        self.minSubstantiveHeight = Self.clampNonNegative(minSubstantiveHeight, default: 4, max: 64)
    }

    private static func clampNonNegative(_ value: Double, default fallback: Double, max upper: Double) -> Double {
        guard value.isFinite else { return fallback }
        return min(upper, max(0, value))
    }

    private static func clampRatio(_ value: Double, default fallback: Double) -> Double {
        guard value.isFinite else { return fallback }
        return min(1, max(0, value))
    }
}

/// Opt-in AX notification subscription for an adapter. Callbacks strictly set the
/// session dirty flag under the shared observer budget and never read AX values.
public struct ObservedAXNotification: Hashable, Sendable {
    public enum Scope: String, Hashable, Sendable {
        case application
        case window
        case focusedField
    }

    public let scope: Scope
    public let name: String

    public init(scope: Scope, name: String) {
        self.scope = scope
        self.name = name
    }
}

/// Declarative adapter specification covering standard per-app AX differences.
public struct AppAdapterSpec: Equatable, Sendable {
    public static let maxExtraObservedNotifications = 8

    /// Core focus/text/menu notifications owned directly by `AXSessionObserver`;
    /// extra adapter subscriptions cannot duplicate or hijack menu callbacks.
    public static let reservedNotificationNames: Set<String> = [
        "AXFocusedUIElementChanged",
        "AXFocusedWindowChanged",
        "AXValueChanged",
        "AXSelectedTextChanged",
        "AXMenuOpened",
        "AXMenuClosed",
        "AXSelectedChildrenChanged",
    ]

    public let id: String
    public let displayName: String
    public let matchBundleIds: Set<String>
    public let activation: AXActivationMode
    public let windowAnchor: WindowAnchorPolicy
    public let staticTextProbe: StaticTextPolicy
    public let preferredRoles: Set<String>
    public let ignoredRoles: Set<String>
    public let ignoredSubroles: Set<String>
    public let pageSize: Int
    public let maxNodeTextUnits: Int
    public let blockPrivateWindows: Bool
    public let collapseEmptyContainers: Bool
    public let surfaceMode: SurfaceCaptureMode
    public let paneHeaderBand: PaneHeaderBandPolicy?
    public let chatPaneViewport: ChatPaneViewportPolicy?
    public let extraRolePolicies: [String: WeightedSurfaceRolePolicy]
    public let extraObservedNotifications: [ObservedAXNotification]

    public init(
        id: String,
        displayName: String,
        matchBundleIds: Set<String> = [],
        activation: AXActivationMode = .none,
        windowAnchor: WindowAnchorPolicy = .focusedOnly,
        staticTextProbe: StaticTextPolicy = .standard,
        preferredRoles: Set<String> = [],
        ignoredRoles: Set<String> = [],
        ignoredSubroles: Set<String> = [],
        pageSize: Int = 8,
        maxNodeTextUnits: Int = 128,
        blockPrivateWindows: Bool = false,
        collapseEmptyContainers: Bool = false,
        surfaceMode: SurfaceCaptureMode = .axOnly,
        paneHeaderBand: PaneHeaderBandPolicy? = nil,
        chatPaneViewport: ChatPaneViewportPolicy? = nil,
        extraRolePolicies: [String: WeightedSurfaceRolePolicy] = [:],
        extraObservedNotifications: [ObservedAXNotification] = []
    ) {
        self.id = id
        self.displayName = displayName
        self.matchBundleIds = matchBundleIds
        self.activation = activation
        self.windowAnchor = windowAnchor
        self.staticTextProbe = staticTextProbe
        self.preferredRoles = preferredRoles
        self.ignoredRoles = ignoredRoles
        self.ignoredSubroles = ignoredSubroles
        self.pageSize = min(64, max(1, pageSize))
        self.maxNodeTextUnits = min(8192, max(1, maxNodeTextUnits))
        self.blockPrivateWindows = blockPrivateWindows
        self.collapseEmptyContainers = collapseEmptyContainers
        self.surfaceMode = surfaceMode
        self.paneHeaderBand = paneHeaderBand
        self.chatPaneViewport = chatPaneViewport
        self.extraRolePolicies = Self.sanitizeExtraRolePolicies(extraRolePolicies)
        self.extraObservedNotifications = Self.sanitizeObservedNotifications(extraObservedNotifications)
    }

    private static func sanitizeExtraRolePolicies(
        _ raw: [String: WeightedSurfaceRolePolicy]
    ) -> [String: WeightedSurfaceRolePolicy] {
        var sanitized: [String: WeightedSurfaceRolePolicy] = [:]
        for (role, policy) in raw {
            guard !role.isEmpty,
                  policy != .text,
                  policy != .control,
                  WeightedSurfaceTraversal.rolePolicy(for: role) == nil,
                  !WeightedSurfaceTraversal.isForbiddenExtraRole(role) else {
                continue
            }
            sanitized[role] = policy
        }
        return sanitized
    }

    /// Single validator shared by `AppAdapterSpec` and `AXSessionObserver` for
    /// optional adapter-declared notification names.
    public static func isValidExtraNotificationName(_ name: String) -> Bool {
        !name.isEmpty
            && name.utf16.count <= 128
            && !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) || $0.properties.isWhitespace })
            && !reservedNotificationNames.contains(name)
    }

    private static func sanitizeObservedNotifications(
        _ raw: [ObservedAXNotification]
    ) -> [ObservedAXNotification] {
        var seen = Set<ObservedAXNotification>()
        var sanitized: [ObservedAXNotification] = []
        for item in raw {
            guard isValidExtraNotificationName(item.name),
                  seen.insert(item).inserted else {
                continue
            }
            sanitized.append(item)
            if sanitized.count >= maxExtraObservedNotifications { break }
        }
        return sanitized
    }
}

/// Bounded display text extraction from pre-fetched non-sensitive AX metadata.
public enum SafeAXDisplayText {
    public static let maxWindowDisplayUnits = 256

    public static let allowedRoles: Set<String> = [
        "AXHeading",
        "AXLink",
        "AXButton",
        "AXTabButton",
        "AXRadioButton",
        "AXCell",
        "AXWebArea",
        "AXWindow",
    ]

    public static func compose(
        role: String,
        title: String?,
        description: String?,
        url: String?,
        maxUnits: Int
    ) -> String? {
        let effectiveMaxUnits = role == "AXWindow" ? min(maxUnits, maxWindowDisplayUnits) : maxUnits
        guard allowedRoles.contains(role), effectiveMaxUnits > 0 else { return nil }
        let cleanTitle = clean(title)
        let cleanDescription = clean(description)
        let cleanURL = clean(url)
        let raw: String?
        switch role {
        case "AXWebArea", "AXWindow":
            if let cleanTitle, let cleanURL {
                raw = cleanTitle.contains(cleanURL) ? cleanTitle : "\(cleanTitle) (\(cleanURL))"
            } else {
                raw = cleanTitle ?? cleanURL ?? cleanDescription
            }
        case "AXLink":
            let label = cleanTitle ?? cleanDescription
            if let label, let cleanURL, label != cleanURL {
                raw = "\(label) (\(cleanURL))"
            } else {
                raw = label ?? cleanURL
            }
        default:
            raw = cleanTitle ?? cleanDescription ?? cleanURL
        }
        guard let raw, !raw.isEmpty else { return nil }
        let length = min(raw.utf16.count, effectiveMaxUnits)
        guard let bounded = boundedUTF16Slice(raw, start: 0, length: length), !bounded.isEmpty else { return nil }
        return bounded
    }

    /// Bounded non-sensitive label (`title ?? description`) excluding pure PUA icon glyphs.
    public static func label(
        title: String?,
        description: String?,
        maxUnits: Int
    ) -> String? {
        guard maxUnits > 0, let raw = clean(title) ?? clean(description) else { return nil }
        let length = min(raw.utf16.count, maxUnits)
        guard let bounded = boundedUTF16Slice(raw, start: 0, length: length), !bounded.isEmpty else { return nil }
        return bounded
    }

    private static let invisibleNoiseCharacters = CharacterSet(charactersIn: "\u{200B}\u{FEFF}\u{00AD}")
    private static let edgeTrimCharacters = CharacterSet.whitespacesAndNewlines.union(
        CharacterSet(charactersIn: "\u{200C}\u{200D}")
    )

    private static func clean(_ value: String?) -> String? {
        cleanText(value)
    }

    internal static func cleanText(_ value: String?) -> String? {
        guard let value else { return nil }
        let stripped = String(value.unicodeScalars.filter { !invisibleNoiseCharacters.contains($0) })
        let trimmed = stripped.trimmingCharacters(in: edgeTrimCharacters)
        guard !trimmed.isEmpty, !isPrivateUseOnlyText(trimmed) else {
            return nil
        }
        return trimmed
    }
}

public struct AXNodeHandle: Hashable, Sendable {
    public let index: Int
    public init(index: Int) { self.index = index }
}

public struct AXNodeInfo: Equatable, Sendable {
    public let handle: AXNodeHandle
    public let role: String
    public let subrole: String?
    public let childCount: Int
    public let isFocused: Bool
    public let observedAtMs: Int64
    public let identifier: String?
    public let label: String?

    public init(
        handle: AXNodeHandle,
        role: String,
        childCount: Int,
        isFocused: Bool,
        observedAtMs: Int64,
        identifier: String? = nil,
        subrole: String? = nil,
        label: String? = nil
    ) {
        self.handle = handle
        self.role = role
        self.subrole = subrole
        self.childCount = childCount
        self.isFocused = isFocused
        self.observedAtMs = observedAtMs
        self.identifier = identifier
        self.label = label
    }
}

public struct CustomSurfaceNode: Equatable, Sendable {
    public let handle: AXNodeHandle
    public let parent: AXNodeHandle?
    public let role: String
    public let axRole: String?
    public let text: String?
    public let isFocused: Bool
    public let observedAtMs: Int64
    public let bounds: SurfaceBounds?
    public let boundsObservedAtMs: Int64?

    public init(
        handle: AXNodeHandle,
        parent: AXNodeHandle? = nil,
        role: String,
        axRole: String? = nil,
        text: String? = nil,
        isFocused: Bool = false,
        observedAtMs: Int64,
        bounds: SurfaceBounds? = nil,
        boundsObservedAtMs: Int64? = nil
    ) {
        self.handle = handle
        self.parent = parent
        self.role = role
        self.axRole = axRole
        self.text = text
        self.isFocused = isFocused
        self.observedAtMs = observedAtMs
        self.bounds = bounds
        self.boundsObservedAtMs = boundsObservedAtMs
    }
}

public struct CustomSurfaceResult: Equatable, Sendable {
    public let nodes: [CustomSurfaceNode]
    public let complete: Bool
    public let missingReasons: [String]

    public init(nodes: [CustomSurfaceNode], complete: Bool = false, missingReasons: [String] = []) {
        self.nodes = nodes
        self.complete = complete
        self.missingReasons = missingReasons
    }
}

/// Pluggable application adapter: pure declarative `spec` by default, optional custom `extractSurface`.
public protocol AppAdapter: Sendable {
    var spec: AppAdapterSpec { get }
    func extractSurface(context: SafeAXContext) -> CustomSurfaceResult?
}

public extension AppAdapter {
    func extractSurface(context: SafeAXContext) -> CustomSurfaceResult? { nil }
}

/// Registry matching exact bundle IDs, dot-boundary family prefixes, and known
/// browser families before falling back to the generic declarative adapter.
public struct AppAdapterRegistry: Sendable {
    public static let shared = AppAdapterRegistry()

    public let adapters: [any AppAdapter]
    public let fallback: any AppAdapter
    private let byBundleId: [String: any AppAdapter]
    private let familyPrefixes: [(prefix: String, adapter: any AppAdapter)]
    private let browserFallback: (any AppAdapter)?

    public init(adapters: [any AppAdapter] = BuiltInAdapters.specialized, fallback: any AppAdapter = DeclarativeAdapter.generic) {
        self.adapters = adapters
        self.fallback = fallback
        var table: [String: any AppAdapter] = [:]
        var prefixes: [(prefix: String, adapter: any AppAdapter)] = []
        var browser: (any AppAdapter)?
        for adapter in adapters {
            if browser == nil, adapter.spec.id == "browser-family" {
                browser = adapter
            }
            for bundleId in adapter.spec.matchBundleIds {
                let normalized = bundleId.lowercased()
                if table[normalized] == nil {
                    table[normalized] = adapter
                    prefixes.append((normalized, adapter))
                }
            }
        }
        prefixes.sort { lhs, rhs in
            if lhs.prefix.count != rhs.prefix.count { return lhs.prefix.count > rhs.prefix.count }
            return lhs.prefix < rhs.prefix
        }
        self.byBundleId = table
        self.familyPrefixes = prefixes
        self.browserFallback = browser
    }

    public func adapter(for bundleId: String) -> any AppAdapter {
        let normalized = bundleId.lowercased()
        if let exact = byBundleId[normalized] {
            return exact
        }
        if let matched = familyPrefixes.first(where: { ApplicationPolicy.matchesFamily(normalized, family: $0.prefix) }) {
            return matched.adapter
        }
        if let browserFallback, BrowserGate.isKnownBrowser(normalized) {
            return browserFallback
        }
        return fallback
    }
}
