/// Registry list of all built-in application adapters shipped with `computer-history-collector`.
public enum BuiltInAdapters {
    public static let specialized: [any AppAdapter] = [
        DeclarativeAdapter.vscodeFamily,
        DeclarativeAdapter.browserFamily,
        DeclarativeAdapter.terminalFamily,
        DeclarativeAdapter.qq,
        DeclarativeAdapter.feishu,
        WeChatAdapter(),
        DeclarativeAdapter.slack,
        DeclarativeAdapter.typora,
        FigmaAdapter(),
    ]

    public static let all: [any AppAdapter] = [DeclarativeAdapter.generic] + specialized
}
