import Foundation
import ApplicationServices
import CollectorCore

/// Centralized CoreFoundation / AXValue type-checked decoding helpers so callers
/// never scatter raw `CFGetTypeID` checks and unchecked casts across AX code paths.
enum AXValueCodec {
    static func isNull(_ value: CFTypeRef) -> Bool {
        CFGetTypeID(value) == CFNullGetTypeID()
    }

    static func element(_ value: CFTypeRef?) -> AXUIElement? {
        guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    static func string(_ value: CFTypeRef?) -> String? {
        guard let value, CFGetTypeID(value) == CFStringGetTypeID() else { return nil }
        return value as? String
    }

    static func bool(_ value: CFTypeRef?) -> Bool? {
        guard let value, CFGetTypeID(value) == CFBooleanGetTypeID() else { return nil }
        return CFBooleanGetValue((value as! CFBoolean))
    }

    static func urlString(_ value: CFTypeRef?) -> String? {
        guard let value else { return nil }
        if CFGetTypeID(value) == CFURLGetTypeID() {
            return (value as? URL)?.absoluteString
        }
        return string(value)
    }

    static func safeNonNegativeInt(_ value: CFTypeRef?) -> Int? {
        guard let value, CFGetTypeID(value) == CFNumberGetTypeID(),
              let number = value as? NSNumber,
              number.doubleValue.isFinite,
              number.doubleValue.rounded() == number.doubleValue,
              number.doubleValue >= 0,
              number.doubleValue <= 9_007_199_254_740_991 else {
            return nil
        }
        return number.intValue
    }

    static func finiteDouble(_ value: CFTypeRef?) -> Double? {
        guard let value, CFGetTypeID(value) == CFNumberGetTypeID(),
              let number = value as? NSNumber,
              number.doubleValue.isFinite else {
            return nil
        }
        return number.doubleValue
    }

    /// Type-checked decoder for post-gate `AXValue` on value-bearing controls.
    /// Checks `CFBoolean` before `CFNumber` because booleans bridge to `NSNumber`.
    static func controlValue(_ value: CFTypeRef?) -> AXControlRawValue? {
        if let flag = bool(value) { return .bool(flag) }
        if let number = finiteDouble(value) { return .number(number) }
        if let text = string(value) { return .string(text) }
        return nil
    }

    static func axValue(_ value: CFTypeRef?) -> AXValue? {
        guard let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        return (value as! AXValue)
    }

    static func axError(_ value: CFTypeRef?) -> AXError? {
        guard let wrapped = axValue(value), AXValueGetType(wrapped) == .axError else { return nil }
        var error = AXError.failure
        guard AXValueGetValue(wrapped, .axError, &error) else { return nil }
        return error
    }

    static func cgPoint(_ value: CFTypeRef?) -> CGPoint? {
        guard let wrapped = axValue(value), AXValueGetType(wrapped) == .cgPoint else { return nil }
        var point = CGPoint.zero
        guard AXValueGetValue(wrapped, .cgPoint, &point),
              point.x.isFinite, point.y.isFinite else { return nil }
        return point
    }

    static func cgSize(_ value: CFTypeRef?) -> CGSize? {
        guard let wrapped = axValue(value), AXValueGetType(wrapped) == .cgSize else { return nil }
        var size = CGSize.zero
        guard AXValueGetValue(wrapped, .cgSize, &size),
              size.width.isFinite, size.height.isFinite else { return nil }
        return size
    }

    static func textRange(_ value: CFTypeRef?) -> TextSelection? {
        guard let wrapped = axValue(value), AXValueGetType(wrapped) == .cfRange else { return nil }
        var range = CFRange(location: 0, length: 0)
        guard AXValueGetValue(wrapped, .cfRange, &range),
              range.location >= 0, range.length >= 0,
              range.location <= 9_007_199_254_740_991,
              range.length <= 9_007_199_254_740_991 else { return nil }
        return TextSelection(start: range.location, length: range.length)
    }

    static func array(_ value: CFTypeRef?) -> CFArray? {
        guard let value, CFGetTypeID(value) == CFArrayGetTypeID() else { return nil }
        return (value as! CFArray)
    }

    static func arrayElement(_ array: CFArray, at index: Int) -> AnyObject? {
        guard index >= 0, index < CFArrayGetCount(array),
              let ptr = CFArrayGetValueAtIndex(array, index) else { return nil }
        return Unmanaged<AnyObject>.fromOpaque(ptr).takeUnretainedValue()
    }

    /// Type-checked decoder for `[AXUIElement]`. Unlike Swift's `as? [AXUIElement]`
    /// (which accepts arbitrary `__NSCFType` objects such as `CFString` or `CFNull`),
    /// this checks `CFArrayGetTypeID()` and validates `AXUIElementGetTypeID()` on
    /// every single element, rejecting the whole array on any mismatch or overflow.
    static func elements(_ value: CFTypeRef?, maxCount: Int) -> [AXUIElement]? {
        guard maxCount >= 0, let cfArray = array(value) else { return nil }
        let count = CFArrayGetCount(cfArray)
        guard count >= 0, count <= maxCount else { return nil }
        var result: [AXUIElement] = []
        result.reserveCapacity(count)
        for index in 0..<count {
            guard let raw = arrayElement(cfArray, at: index),
                  let element = element(raw) else {
                return nil
            }
            result.append(element)
        }
        return result
    }
}
