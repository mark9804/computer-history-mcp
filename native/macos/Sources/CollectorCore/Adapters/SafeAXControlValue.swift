import Foundation

/// Typed control state decoded post-privacy-gate from `AXValue`.
public enum AXControlRawValue: Equatable, Sendable {
    case bool(Bool)
    case number(Double)
    case string(String)
}

/// Pure, bounded control readout formatter for the 7 value-bearing interactive control roles.
/// Never reads AX directly; callers must enforce pre-read privacy gates before querying `AXValue`.
public enum SafeAXControlValue {
    public static let allowedRoles: Set<String> = [
        "AXSlider",
        "AXValueIndicator",
        "AXPopUpButton",
        "AXComboBox",
        "AXCheckBox",
        "AXRadioButton",
        "AXIncrementor",
    ]

    public static let toggleRoles: Set<String> = [
        "AXCheckBox",
        "AXRadioButton",
    ]

    private static let posixLocale = Locale(identifier: "en_US_POSIX")
    private static let maxFormattedMagnitude = 1e15

    /// Editable combo boxes can hold free-form typed text, so strict field security blocks
    /// reading their `AXValue` just like unmarked `AXTextField` controls. Unknown/invalid
    /// `fieldSecurity` strings fail closed for every control role.
    public static func allowsValueRead(role: String, policy: CapturePolicy) -> Bool {
        guard allowedRoles.contains(role), let mode = policy.fieldSecuritySetting else { return false }
        if role == "AXComboBox" && mode != .denylist {
            return false
        }
        return true
    }

    public static func formatValue(
        role: String,
        rawValue: AXControlRawValue?,
        valueDescription: String?
    ) -> String? {
        guard allowedRoles.contains(role) else { return nil }
        let cleanDesc = SafeAXDisplayText.cleanText(valueDescription)
        if toggleRoles.contains(role) {
            if let state = formatToggleState(rawValue: rawValue, valueDescription: cleanDesc) {
                return state
            }
            return cleanDesc
        }
        // Prefer human-readable AXValueDescription (e.g. "72.5%", "-3.5 dB") over raw float AXValue.
        if let cleanDesc {
            return cleanDesc
        }
        guard let rawValue else { return nil }
        switch rawValue {
        case .bool(let flag):
            return flag ? "on" : "off"
        case .number(let number):
            return formatNumber(number)
        case .string(let text):
            return SafeAXDisplayText.cleanText(text)
        }
    }

    /// Formats a concise `label: value` readout (or value/label alone) clamped to `maxUnits` UTF-16 code units.
    public static func formatReadout(
        role: String,
        title: String?,
        description: String?,
        rawValue: AXControlRawValue?,
        valueDescription: String?,
        maxUnits: Int
    ) -> String? {
        guard allowedRoles.contains(role), maxUnits > 0 else { return nil }
        let cleanTitle = SafeAXDisplayText.cleanText(title)
        let cleanDesc = SafeAXDisplayText.cleanText(description)
        let formattedVal = formatValue(role: role, rawValue: rawValue, valueDescription: valueDescription)

        let raw: String?
        if let formattedVal {
            // Avoid duplicating the value when AXTitle mirrors the selected option (common on NSPopUpButton).
            let label: String?
            if let cleanTitle, cleanTitle != formattedVal {
                label = cleanTitle
            } else if let cleanDesc, cleanDesc != formattedVal {
                label = cleanDesc
            } else {
                label = nil
            }
            if let label {
                let combined = "\(label): \(formattedVal)"
                if combined.utf16.count <= maxUnits {
                    raw = combined
                } else if formattedVal.utf16.count + 3 <= maxUnits,
                          let truncatedLabel = boundedUTF16Slice(
                              label,
                              start: 0,
                              length: maxUnits - formattedVal.utf16.count - 2
                          ) {
                    let trimmedLabel = truncatedLabel.trimmingCharacters(in: .whitespacesAndNewlines)
                    // Preserve the high-value control reading when AXDescription carries verbose help text.
                    raw = trimmedLabel.isEmpty ? formattedVal : "\(trimmedLabel): \(formattedVal)"
                } else {
                    raw = formattedVal
                }
            } else {
                raw = formattedVal
            }
        } else {
            raw = cleanTitle ?? cleanDesc
        }

        guard let raw, !raw.isEmpty else { return nil }
        let length = min(raw.utf16.count, maxUnits)
        guard let bounded = boundedUTF16Slice(raw, start: 0, length: length), !bounded.isEmpty else {
            return nil
        }
        return bounded
    }

    private static func formatToggleState(
        rawValue: AXControlRawValue?,
        valueDescription: String?
    ) -> String? {
        if let rawValue {
            switch rawValue {
            case .bool(let flag):
                return flag ? "on" : "off"
            case .number(let number):
                guard number.isFinite else { return nil }
                if number == 0 { return "off" }
                if number == 1 { return "on" }
                if number == 2 || number == -1 { return "mixed" }
                return formatNumber(number)
            case .string(let text):
                guard let cleaned = SafeAXDisplayText.cleanText(text) else { return nil }
                switch cleaned.lowercased() {
                case "0", "false", "off": return "off"
                case "1", "true", "on": return "on"
                case "2", "-1", "mixed": return "mixed"
                default: return cleaned
                }
            }
        }
        return valueDescription
    }

    public static func formatNumber(_ number: Double) -> String? {
        guard number.isFinite, abs(number) < maxFormattedMagnitude else { return nil }
        let normalized = number == 0 ? 0.0 : number
        if normalized.rounded() == normalized {
            return String(Int64(normalized))
        }
        let formatted = String(format: "%.4f", locale: posixLocale, normalized)
        var trimmed = formatted
        while trimmed.last == "0" {
            trimmed.removeLast()
        }
        if trimmed.last == "." {
            trimmed.removeLast()
        }
        if trimmed == "-0" || trimmed.isEmpty {
            return "0"
        }
        return trimmed
    }
}
