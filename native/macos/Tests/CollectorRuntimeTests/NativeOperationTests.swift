import XCTest
import Foundation
import ApplicationServices
import CollectorCore
@testable import CollectorRuntime

final class NativeOperationTests: XCTestCase {
    func testFixedAttributeCodesDoNotExportUnknownNamesOrValues() {
        let names: [(String, Int64)] = [("AXManualAccessibility", 1), ("AXEnhancedUserInterface", 2),
            ("AXFocusedUIElement", 3), ("AXWindow", 5), ("AXTopLevelUIElement", 6), ("AXRole", 7),
            ("AXChildren", 10), ("AXStringForRange", 13), ("AXValue", 14), ("AXValueDescription", 14),
            ("AXVisibleChildren", 19), ("AXTextMarkerForIndex", 21),
            ("AXMainWindow", 24), ("AXMenuBar", 25), ("AXSelectedChildren", 26)]
        for (name, code) in names { XCTAssertEqual(NativeOperation.attribute(name as CFString), code) }
        XCTAssertEqual(NativeOperation.attribute("synthetic-secret-not-an-attribute" as CFString), 0)
    }
    func testAXValueCodecControlValueDistinguishesBoolNumberStringAndRejectsMalformed() {
        XCTAssertEqual(AXValueCodec.controlValue(kCFBooleanTrue), .bool(true))
        XCTAssertEqual(AXValueCodec.controlValue(kCFBooleanFalse), .bool(false))
        XCTAssertEqual(AXValueCodec.controlValue(NSNumber(value: 72.5)), .number(72.5))
        XCTAssertEqual(AXValueCodec.controlValue(NSNumber(value: 1)), .number(1.0))
        XCTAssertEqual(AXValueCodec.controlValue("Rec.709" as NSString), .string("Rec.709"))
        XCTAssertNil(AXValueCodec.controlValue(NSNumber(value: Double.nan)))
        XCTAssertNil(AXValueCodec.controlValue(NSNumber(value: Double.infinity)))
        XCTAssertNil(AXValueCodec.controlValue(kCFNull))
        XCTAssertNil(AXValueCodec.controlValue(["nested"] as NSArray))
        XCTAssertNil(AXValueCodec.controlValue(AXUIElementCreateApplication(ProcessInfo.processInfo.processIdentifier)))
    }
    func testDecodeControlBatchHandlesValuesNullAXErrorsAndUTF16Boundaries() {
        var noVal = AXError.noValue
        let axNoVal = AXValueCreate(.axError, &noVal)!
        var unsupported = AXError.attributeUnsupported
        let axUnsupported = AXValueCreate(.axError, &unsupported)!

        // Number + human-readable description.
        let batch1 = [NSNumber(value: 0.75), "75%" as NSString] as CFArray
        let decoded1 = AXSurfaceBackendSession.decodeControlBatch(batch1, maxUnits: 16)
        XCTAssertEqual(decoded1.rawValue, .number(0.75))
        XCTAssertEqual(decoded1.valueDescription, "75%")

        // Boolean + AXError(.noValue) description.
        let batch2 = [kCFBooleanTrue!, axNoVal] as CFArray
        let decoded2 = AXSurfaceBackendSession.decodeControlBatch(batch2, maxUnits: 16)
        XCTAssertEqual(decoded2.rawValue, .bool(true))
        XCTAssertNil(decoded2.valueDescription)

        // CFNull value + AXError(.attributeUnsupported) description -> both nil.
        let batch3 = [kCFNull!, axUnsupported] as CFArray
        let decoded3 = AXSurfaceBackendSession.decodeControlBatch(batch3, maxUnits: 16)
        XCTAssertNil(decoded3.rawValue)
        XCTAssertNil(decoded3.valueDescription)

        // String clamping at UTF-16 surrogate pair boundary (A + 𠮷(2 units) + B clamped to 2 units -> "A").
        let batch4 = ["A𠮷B" as NSString, "Desc𠮷End" as NSString] as CFArray
        let decoded4 = AXSurfaceBackendSession.decodeControlBatch(batch4, maxUnits: 2)
        XCTAssertEqual(decoded4.rawValue, .string("A"))
        XCTAssertEqual(decoded4.valueDescription, "De")

        // Leading surrogate pair with maxUnits == 1 must return nil (not empty string) to avoid wasted post-read IPC.
        let batch5 = ["𠮷" as NSString, "𠮷desc" as NSString] as CFArray
        let decoded5 = AXSurfaceBackendSession.decodeControlBatch(batch5, maxUnits: 1)
        XCTAssertNil(decoded5.rawValue)
        XCTAssertNil(decoded5.valueDescription)

        // Wrong array length rejected cleanly.
        let malformed = [NSNumber(value: 1)] as CFArray
        let decodedMalformed = AXSurfaceBackendSession.decodeControlBatch(malformed, maxUnits: 16)
        XCTAssertNil(decodedMalformed.rawValue)
        XCTAssertNil(decodedMalformed.valueDescription)
    }
    func testAXAndValueDiagnosticsPreserveOriginalSingleCallResults() {
        var calls = 0
        for result: AXError in [.success, .cannotComplete, .attributeUnsupported] {
            XCTAssertEqual(WorkerProgress.withCall(api: .copyAttributeValue, attribute: .manualAccessibility, { calls += 1; return result }), result)
        }
        XCTAssertEqual(calls, 3)
        let value = WorkerProgress.withValue(api: .desktopAssessment, { calls += 1; return false })
        XCTAssertFalse(value); XCTAssertEqual(calls, 4)
    }
}
