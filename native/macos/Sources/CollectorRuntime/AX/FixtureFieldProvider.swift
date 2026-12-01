import Foundation
import CollectorCore

/// Synthetic in-process `TextFieldProvider` used exclusively by `--fixture`
/// scenarios. Isolated from live AX code so no fixture logic lives in `AXFieldProvider`.
final class SyntheticFieldProvider: TextFieldProvider {
    let scenario: String
    var content: String {
        scenario == "empty" ? "" : (scenario == "partial" ? String(repeating: "Synthetic \u{1F9EA} ", count: 1000) : "Synthetic \u{1F9EA} text")
    }
    init(_ scenario: String) { self.scenario = scenario }
    func application() -> ApplicationIdentity? {
        ApplicationIdentity(applicationId: scenario == "browser" ? "com.apple.Safari" : "test.allowed", processId: 4242, processStartTime: "fixture-birth-1")
    }
    func resolveFocusedField() -> Bool { scenario != "focus-loss" }
    func role() -> String? { "AXTextField" }
    func secureStatus() -> SecureStatus { scenario == "sensitive" ? .sensitive : .safe }
    func numberOfCharacters() -> Int? { content.utf16.count }
    func visibleRange() -> TextSelection? {
        if scenario == "partial" { return TextSelection(start: 130, length: 260) }
        let start = content.isEmpty ? 0 : 10
        return TextSelection(start: start, length: content.utf16.count - start)
    }
    func stringForRange(start: Int, length: Int) -> String? {
        guard scenario != "value", scenario != "readerror" else { return nil }
        return boundedUTF16Slice(content, start: start, length: length)
    }
    func boundedKnownLengthValue() -> String? { scenario == "readerror" ? nil : content }
    func selectedRange() -> TextSelection? { TextSelection(start: 0, length: 0) }
    func remainsSameFocusAndWindow() -> Bool { true }
}
