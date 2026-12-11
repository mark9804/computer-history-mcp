import XCTest
import Foundation
import ApplicationServices
import CollectorCore
@testable import CollectorRuntime

/// Exercises the production request/decoder with synthetic CF values only.
/// Creating an own-PID AX handle performs no AX IPC; every read injects copy,
/// so these tests never inspect the desktop, request TCC or read any AX value.
final class AXMetadataBatchTests: XCTestCase {
    private func handle() -> AXUIElement { AXUIElementCreateApplication(ProcessInfo.processInfo.processIdentifier) }
    private func array(_ values: [AnyObject]) -> CFArray { values as CFArray }
    private func error(_ status: AXError) -> AXValue {
        var status = status
        return AXValueCreate(.axError, &status)!
    }
    private func point(_ x: CGFloat, _ y: CGFloat) -> AXValue {
        var value = CGPoint(x: x, y: y)
        return AXValueCreate(.cgPoint, &value)!
    }
    private func size(_ width: CGFloat, _ height: CGFloat) -> AXValue {
        var value = CGSize(width: width, height: height)
        return AXValueCreate(.cgSize, &value)!
    }
    private func read(_ values: CFArray?, status: AXError = .success) -> AXMetadataBatch.Snapshot {
        AXMetadataBatch.read(element: handle(), permit: { true }, copy: { _, _, _, output in
            output.pointee = values
            return status
        })
    }

    private func fullArray(
        role: AnyObject,
        subrole: AnyObject,
        protected: AnyObject,
        enabled: AnyObject? = nil,
        title: AnyObject? = nil,
        description: AnyObject? = nil,
        url: AnyObject? = nil,
        position: AnyObject? = nil,
        size: AnyObject? = nil,
        identifier: AnyObject? = nil,
        document: AnyObject? = nil
    ) -> CFArray {
        let missing = error(.noValue)
        return array([
            role,
            subrole,
            protected,
            enabled ?? missing,
            title ?? missing,
            description ?? missing,
            url ?? missing,
            position ?? missing,
            size ?? missing,
            identifier ?? missing,
            document ?? missing,
        ])
    }

    func testOnePermittedRequestUsesOnlyTheFixedElevenMetadataAttributesWithoutValueAndOptionsZero() {
        let element = handle()
        var permits = 0, requests = 0
        let snapshot = AXMetadataBatch.read(element: element, permit: { permits += 1; return true }, copy: { receiver, attributes, options, output in
            requests += 1
            XCTAssertTrue(CFEqual(receiver, element))
            let names = attributes as? [String]
            XCTAssertEqual(names, [
                "AXRole",
                "AXSubrole",
                "AXContainsProtectedContent",
                "AXEnabled",
                "AXTitle",
                "AXDescription",
                "AXURL",
                "AXPosition",
                "AXSize",
                "AXIdentifier",
                "AXDocument",
            ])
            XCTAssertFalse(names?.contains("AXValue") ?? true, "AXValue must never be fetched in metadata batch")
            XCTAssertEqual(options.rawValue, 0)
            output.pointee = self.fullArray(
                role: "AXLink" as NSString,
                subrole: self.error(.noValue),
                protected: kCFBooleanFalse!,
                enabled: kCFBooleanTrue!,
                title: "Docs" as NSString,
                description: "Reference link" as NSString,
                url: NSURL(string: "https://example.com/docs")!,
                position: self.point(120, 240),
                size: self.size(320, 44),
                identifier: "chat_message_list" as NSString,
                document: "file:///Users/demo/project.blend" as NSString
            )
            return .success
        })
        XCTAssertEqual(permits, 1)
        XCTAssertEqual(requests, AXMetadataBatch.requestCost)
        XCTAssertEqual(AXMetadataBatch.requestCost, 1)
        XCTAssertEqual(AXMetadataBatch.attributeCount, 11)
        XCTAssertEqual(snapshot.status, .success)
        XCTAssertEqual(snapshot.roleStatus, .value("AXLink"))
        XCTAssertEqual(snapshot.subroleRead, .noValue)
        XCTAssertEqual(snapshot.protectedRead, .value(false))
        XCTAssertEqual(snapshot.isEnabled, true)
        XCTAssertEqual(snapshot.safeTitle, "Docs")
        XCTAssertEqual(snapshot.safeDescription, "Reference link")
        XCTAssertEqual(snapshot.safeURL, "https://example.com/docs")
        XCTAssertEqual(snapshot.safeRect, SurfaceAbsoluteRect(x: 120, y: 240, width: 320, height: 44))
        XCTAssertEqual(snapshot.safeIdentifier, "chat_message_list")
        XCTAssertEqual(snapshot.safeDocument, "file:///Users/demo/project.blend")
        XCTAssertFalse(snapshot.hasSensitiveEvidence)

        // String URLs, CFURL AXDocument, empty identifiers/documents, and missing geometry decode cleanly.
        let stringURL = read(fullArray(
            role: "AXWindow" as NSString,
            subrole: error(.noValue),
            protected: error(.attributeUnsupported),
            enabled: kCFBooleanTrue!,
            title: "Home" as NSString,
            description: error(.noValue),
            url: "https://example.org" as NSString,
            identifier: "" as NSString,
            document: NSURL(string: "file:///Users/demo/scene.c4d")!
        ))
        XCTAssertEqual(stringURL.safeTitle, "Home")
        XCTAssertEqual(stringURL.safeURL, "https://example.org")
        XCTAssertNil(stringURL.safeRect)
        XCTAssertNil(stringURL.safeIdentifier)
        XCTAssertEqual(stringURL.safeDocument, "file:///Users/demo/scene.c4d")

        let emptyDocument = read(fullArray(
            role: "AXWindow" as NSString,
            subrole: error(.noValue),
            protected: error(.attributeUnsupported),
            document: "" as NSString
        ))
        XCTAssertNil(emptyDocument.safeDocument)
    }

    func testBatchSuccessPreservesPerAttributeAbsenceErrorsNullAndMalformed() {
        let absent = read(fullArray(role: "AXTextArea" as NSString, subrole: error(.noValue), protected: error(.attributeUnsupported)))
        XCTAssertEqual(absent.status, .success)
        XCTAssertEqual(absent.role, "AXTextArea")
        XCTAssertEqual(absent.subroleStatus, .noValue)
        XCTAssertEqual(absent.protectedStatus, .attributeUnsupported)
        XCTAssertEqual(absent.subroleStatus.axError?.rawValue, -25212)
        XCTAssertEqual(absent.protectedStatus.axError?.rawValue, -25205)
        XCTAssertEqual(absent.subroleRead, .noValue)
        XCTAssertEqual(absent.protectedRead, .attributeUnsupported)
        XCTAssertNil(absent.isEnabled)
        XCTAssertNil(absent.safeRect)

        // CFNull does not mean noValue/unsupported; numeric 1 is not CFBoolean.
        let failed = read(fullArray(
            role: kCFNull!,
            subrole: error(.cannotComplete),
            protected: NSNumber(value: 1),
            title: "Never exposed" as NSString,
            position: point(10, 20),
            size: size(100, 30),
            identifier: "never_exposed_id" as NSString,
            document: "file:///never/exposed.blend" as NSString
        ))
        XCTAssertEqual(failed.status, .success)
        XCTAssertEqual(failed.roleStatus, .null)
        XCTAssertNil(failed.role)
        XCTAssertEqual(failed.subroleStatus, .apiFailure(.cannotComplete))
        XCTAssertEqual(failed.subroleStatus.axError?.rawValue, -25204)
        XCTAssertEqual(failed.protectedStatus, .malformed)
        XCTAssertEqual(failed.subroleRead, .failure)
        XCTAssertEqual(failed.protectedRead, .malformed)
        XCTAssertNil(failed.safeTitle, "Failed/malformed security metadata must suppress display attributes")
        XCTAssertNil(failed.safeRect, "Failed/malformed security metadata must suppress safeRect")
        XCTAssertNil(failed.safeIdentifier, "Failed/malformed security metadata must suppress safeIdentifier")
        XCTAssertNil(failed.safeDocument, "Failed/malformed security metadata must suppress safeDocument")
        XCTAssertFalse(TextSecurityGate.mayTraverse(subrole: failed.subroleRead, protectedContent: failed.protectedRead))

        // Invalid geometry values (negative size, NaN, mismatched AXValue type) return nil safeRect.
        let negativeSize = read(fullArray(
            role: "AXStaticText" as NSString,
            subrole: error(.noValue),
            protected: kCFBooleanFalse!,
            position: point(10, 20),
            size: size(-5, 30)
        ))
        XCTAssertNil(negativeSize.safeRect)
        let nanPoint = read(fullArray(
            role: "AXStaticText" as NSString,
            subrole: error(.noValue),
            protected: kCFBooleanFalse!,
            position: point(.nan, 20),
            size: size(50, 30)
        ))
        XCTAssertNil(nanPoint.safeRect)
        var cfRange = CFRange(location: 0, length: 5)
        let wrongAXValue = AXValueCreate(.cfRange, &cfRange)!
        let wrongGeometryType = read(fullArray(
            role: "AXStaticText" as NSString,
            subrole: error(.noValue),
            protected: kCFBooleanFalse!,
            position: wrongAXValue,
            size: size(50, 30)
        ))
        XCTAssertNil(wrongGeometryType.safeRect)
        // A non-error AXValue placed in a string slot must remain malformed.
        let pointInRoleSlot = read(fullArray(
            role: point(1, 2),
            subrole: error(.noValue),
            protected: kCFBooleanFalse!,
            position: point(10, 20),
            size: size(50, 30)
        ))
        XCTAssertEqual(pointInRoleSlot.roleStatus, .malformed)
        XCTAssertNil(pointInRoleSlot.safeRect)

        let nullProtected = read(fullArray(role: "AXTextArea" as NSString, subrole: "" as NSString, protected: kCFNull!))
        XCTAssertEqual(nullProtected.protectedStatus, .null)
        XCTAssertEqual(nullProtected.protectedRead, .malformed)
        // An AXError.success wrapper still contains no typed metadata value.
        let wrappedSuccess = read(fullArray(role: error(.success), subrole: "" as NSString, protected: kCFBooleanFalse!))
        XCTAssertEqual(wrappedSuccess.roleStatus, .malformed)
    }

    func testPositiveSensitiveEvidenceIsNotErasedByAnotherBadAttributeAndStripsDisplayMetadata() {
        let protected = read(fullArray(
            role: NSNumber(value: 7),
            subrole: error(.cannotComplete),
            protected: kCFBooleanTrue!,
            enabled: kCFBooleanTrue!,
            title: "Secret Title" as NSString,
            description: "Secret Desc" as NSString,
            url: NSURL(string: "https://secret.example/token")!,
            position: point(10, 20),
            size: size(200, 40),
            identifier: "secret_protected_id" as NSString,
            document: "file:///secret/vault.key" as NSString
        ))
        XCTAssertEqual(protected.roleStatus, .malformed)
        XCTAssertEqual(protected.protectedStatus, .value(true))
        XCTAssertTrue(protected.hasSensitiveEvidence)
        XCTAssertNil(protected.safeTitle)
        XCTAssertNil(protected.safeDescription)
        XCTAssertNil(protected.safeURL)
        XCTAssertNil(protected.safeRect)
        XCTAssertNil(protected.safeIdentifier)
        XCTAssertNil(protected.safeDocument)
        XCTAssertEqual(TextSecurityGate.classifyMetadata(role: protected.role, subrole: protected.subroleRead,
            protectedContent: protected.protectedRead, policy: CapturePolicy(fieldSecurity: "denylist")), .sensitive)

        let secureRole = read(fullArray(
            role: "AXSecureTextField" as NSString,
            subrole: error(.noValue),
            protected: kCFBooleanFalse!,
            title: "Password" as NSString,
            description: "Enter password" as NSString,
            url: "https://vault.example" as NSString,
            position: point(10, 20),
            size: size(200, 40),
            identifier: "password_input_id" as NSString,
            document: "file:///secret/password.txt" as NSString
        ))
        XCTAssertTrue(secureRole.hasSensitiveEvidence)
        XCTAssertNil(secureRole.safeTitle)
        XCTAssertNil(secureRole.safeDescription)
        XCTAssertNil(secureRole.safeURL)
        XCTAssertNil(secureRole.safeRect)
        XCTAssertNil(secureRole.safeIdentifier)
        XCTAssertNil(secureRole.safeDocument)

        let secureSubrole = read(fullArray(
            role: "AXTextField" as NSString,
            subrole: "AXSecureTextField" as NSString,
            protected: kCFBooleanFalse!,
            title: "PIN" as NSString,
            description: "Secret PIN" as NSString,
            url: NSURL(string: "https://bank.example")!,
            position: point(10, 20),
            size: size(200, 40),
            identifier: "pin_input_id" as NSString,
            document: "file:///secret/pin.txt" as NSString
        ))
        XCTAssertTrue(secureSubrole.hasSensitiveEvidence)
        XCTAssertNil(secureSubrole.safeTitle)
        XCTAssertNil(secureSubrole.safeDescription)
        XCTAssertNil(secureSubrole.safeURL)
        XCTAssertNil(secureSubrole.safeRect)
        XCTAssertNil(secureSubrole.safeIdentifier)
        XCTAssertNil(secureSubrole.safeDocument)
    }

    func testNilOrWrongLengthSuccessfulArraysRejectTheWholeShapeWithoutRetry() {
        // Fixed positional interpretation is valid only for exactly eleven slots.
        let replies: [CFArray?] = [nil, array([]),
            array(["AXTextArea" as NSString, "" as NSString, kCFBooleanFalse!]),
            array(["AXTextArea" as NSString, "" as NSString, kCFBooleanFalse!, kCFBooleanTrue!, "T" as NSString, "D" as NSString, "https://example.com" as NSString, kCFNull!, kCFNull!, kCFNull!]),
            array(["AXSecureTextField" as NSString, "" as NSString, kCFBooleanTrue!, kCFNull!, kCFNull!, kCFNull!, kCFNull!, kCFNull!, kCFNull!, kCFNull!, kCFNull!, kCFNull!])]
        for reply in replies {
            var requests = 0
            let snapshot = AXMetadataBatch.read(element: handle(), permit: { true }, copy: { _, _, _, output in
                requests += 1; output.pointee = reply; return .success
            })
            XCTAssertEqual(requests, 1)
            XCTAssertEqual(snapshot.status, .malformed)
            XCTAssertEqual(snapshot.roleStatus, .malformed)
            XCTAssertEqual(snapshot.subroleStatus, .malformed)
            XCTAssertEqual(snapshot.protectedStatus, .malformed)
            XCTAssertNil(snapshot.safeTitle)
            XCTAssertNil(snapshot.safeDescription)
            XCTAssertNil(snapshot.safeURL)
            XCTAssertNil(snapshot.safeRect)
            XCTAssertNil(snapshot.safeIdentifier)
            XCTAssertNil(snapshot.safeDocument)
            XCTAssertFalse(snapshot.hasSensitiveEvidence)
        }
    }

    func testWholeRequestErrorsNeverBecomeOptionalAbsenceOrTriggerFallback() {
        for status in [AXError.notImplemented, .attributeUnsupported, .apiDisabled] {
            var requests = 0
            let snapshot = AXMetadataBatch.read(element: handle(), permit: { true }, copy: { _, _, _, output in
                requests += 1
                output.pointee = self.fullArray(role: "AXTextArea" as NSString, subrole: "" as NSString, protected: kCFBooleanFalse!)
                return status
            })
            XCTAssertEqual(requests, 1)
            XCTAssertEqual(snapshot.status, .apiFailure(status))
            XCTAssertEqual(snapshot.status.axError, status)
            XCTAssertEqual(snapshot.roleStatus, .notRead)
            XCTAssertEqual(snapshot.subroleStatus, .notRead)
            XCTAssertEqual(snapshot.protectedStatus, .notRead)
            XCTAssertEqual(snapshot.subroleRead, .failure)
            XCTAssertEqual(snapshot.protectedRead, .failure)
            XCTAssertNil(snapshot.safeTitle)
        }
    }

    func testDiagnosticsKeepTypedShapeAndRealErrorsButNeverMetadataValues() {
        let absent = read(fullArray(
            role: "SYNTHETIC_PRIVATE_ROLE" as NSString,
            subrole: error(.noValue),
            protected: error(.attributeUnsupported),
            title: "SYNTHETIC_PRIVATE_TITLE" as NSString,
            description: "SYNTHETIC_PRIVATE_DESC" as NSString,
            url: "https://synthetic.private/path" as NSString,
            identifier: "SYNTHETIC_PRIVATE_ID" as NSString
        ))
        XCTAssertEqual(absent.debugNumbers, ["batchStatus": 1, "roleStatus": 1, "subroleStatus": 2, "protectedStatus": 3,
            "subroleAXError": -25212, "protectedAXError": -25205])
        let failed = read(fullArray(role: kCFNull!, subrole: error(.cannotComplete), protected: NSNumber(value: 1)))
        XCTAssertEqual(failed.debugNumbers, ["batchStatus": 1, "roleStatus": 4, "subroleStatus": 7, "protectedStatus": 5, "subroleAXError": -25204])
        let request = read(nil, status: .cannotComplete)
        XCTAssertEqual(request.debugNumbers, ["batchStatus": 7, "roleStatus": 6, "subroleStatus": 6, "protectedStatus": 6, "batchAXError": -25204])
        XCTAssertFalse(String(describing: absent.debugNumbers).contains("SYNTHETIC_PRIVATE"))
    }

    func testPermitDenialPerformsNoCopy() {
        var permits = 0, requests = 0
        let snapshot = AXMetadataBatch.read(element: handle(), permit: { permits += 1; return false }, copy: { _, _, _, _ in
            requests += 1; XCTFail("copy must not run after the gate refused"); return .success
        })
        XCTAssertEqual(permits, 1)
        XCTAssertEqual(requests, 0)
        XCTAssertEqual(snapshot.status, .notPermitted)
        XCTAssertEqual(snapshot.roleStatus, .notRead)
        XCTAssertEqual(snapshot.subroleRead, .failure)
        XCTAssertEqual(snapshot.protectedRead, .failure)
    }

    func testReadSecurityQueriesThreeAttributesDetectsSensitivityAndFlagsDisplayMetadataAbsent() {
        var requestedAttributes: [String] = []
        let ok = AXMetadataBatch.readSecurity(element: handle(), permit: { true }, copy: { _, attrs, _, output in
            requestedAttributes = (attrs as? [String]) ?? []
            output.pointee = self.array(["AXStaticText" as NSString, "" as NSString, kCFBooleanFalse!])
            return .success
        })
        XCTAssertEqual(requestedAttributes, AXMetadataBatch.securityAttributeNames)
        XCTAssertEqual(requestedAttributes.count, 3)
        XCTAssertEqual(ok.status, .success)
        XCTAssertEqual(ok.role, "AXStaticText")
        XCTAssertEqual(ok.subroleRead, .value(""))
        XCTAssertEqual(ok.protectedRead, .value(false))
        XCTAssertFalse(ok.hasSensitiveEvidence)
        XCTAssertFalse(ok.includesDisplayMetadata, "3-attribute security batch must signal display metadata was not read")
        XCTAssertNil(ok.safeTitle)
        XCTAssertNil(ok.safeDescription)

        let full = read(fullArray(role: "AXStaticText" as NSString, subrole: "" as NSString, protected: kCFBooleanFalse!, title: "Hello" as NSString))
        XCTAssertTrue(full.includesDisplayMetadata)
        XCTAssertEqual(full.safeTitle, "Hello")

        let sensitive = AXMetadataBatch.readSecurity(element: handle(), permit: { true }, copy: { _, _, _, output in
            output.pointee = self.array(["AXTextField" as NSString, "AXSecureTextField" as NSString, kCFBooleanTrue!])
            return .success
        })
        XCTAssertTrue(sensitive.hasSensitiveEvidence)
        XCTAssertFalse(sensitive.includesDisplayMetadata)

        let malformed = AXMetadataBatch.readSecurity(element: handle(), permit: { true }, copy: { _, _, _, output in
            output.pointee = self.array(["AXStaticText" as NSString, "" as NSString])
            return .success
        })
        XCTAssertEqual(malformed.status, .malformed)
        XCTAssertEqual(malformed.roleStatus, .malformed)
        XCTAssertFalse(TextSecurityGate.mayTraverse(subrole: malformed.subroleRead, protectedContent: malformed.protectedRead))

        // Partial attribute error in a 3-attribute security read must also fail mayTraverse
        // so static label / rect caches evict fail-closed even when role is AXStaticText.
        let untraversable = AXMetadataBatch.readSecurity(element: handle(), permit: { true }, copy: { _, _, _, output in
            output.pointee = self.array(["AXStaticText" as NSString, self.error(.cannotComplete), kCFBooleanFalse!])
            return .success
        })
        XCTAssertEqual(untraversable.status, .success)
        XCTAssertEqual(untraversable.role, "AXStaticText")
        XCTAssertFalse(untraversable.hasSensitiveEvidence)
        XCTAssertFalse(untraversable.includesDisplayMetadata)
        XCTAssertFalse(TextSecurityGate.mayTraverse(subrole: untraversable.subroleRead, protectedContent: untraversable.protectedRead))

        let denied = AXMetadataBatch.readSecurity(element: handle(), permit: { false }, copy: { _, _, _, _ in
            XCTFail("copy must not run when permit fails")
            return .success
        })
        XCTAssertEqual(denied.status, .notPermitted)
        XCTAssertFalse(denied.includesDisplayMetadata)
    }

    func testDocumentSlotMalformedAndErrorValuesStayIsolatedFromOtherMetadataAndTraversal() {
        let badDocuments: [AnyObject] = [
            kCFNull!,
            NSNumber(value: 42),
            point(1, 2),
            error(.cannotComplete),
        ]
        for badDocument in badDocuments {
            let snapshot = read(fullArray(
                role: "AXWindow" as NSString,
                subrole: "AXStandardWindow" as NSString,
                protected: kCFBooleanFalse!,
                enabled: kCFBooleanTrue!,
                title: "Main Window" as NSString,
                url: "https://example.com/page" as NSString,
                position: point(0, 30),
                size: size(1200, 800),
                document: badDocument
            ))
            XCTAssertEqual(snapshot.status, .success)
            XCTAssertNil(snapshot.safeDocument)
            XCTAssertEqual(snapshot.safeTitle, "Main Window")
            XCTAssertEqual(snapshot.safeURL, "https://example.com/page")
            XCTAssertEqual(snapshot.safeRect, SurfaceAbsoluteRect(x: 0, y: 30, width: 1200, height: 800))
            XCTAssertTrue(TextSecurityGate.mayTraverse(subrole: snapshot.subroleRead, protectedContent: snapshot.protectedRead))
        }
    }

    func testSelfFocusedWindowDecisionEnforcesPIDAndNonBrowserSecurityFailClosed() {
        // 1. Pre-verified normal browser window skips redundant security snapshot read.
        var snapshotCalls = 0
        let preverified = AXFieldProvider.evaluateSelfFocusedWindow(
            expectedPID: 42,
            windowPID: 42,
            preverifiedBrowserWindow: true,
            securitySnapshot: {
                snapshotCalls += 1
                return self.read(self.fullArray(role: "AXWindow" as NSString, subrole: "" as NSString, protected: kCFBooleanFalse!))
            }
        )
        XCTAssertEqual(preverified, .fallbackToUnfocusedWindow)
        XCTAssertEqual(snapshotCalls, 0)

        // 2. Non-browser safe AXWindow routes cleanly to unfocused-window fallback.
        let safeWindow = AXFieldProvider.evaluateSelfFocusedWindow(
            expectedPID: 42,
            windowPID: 42,
            preverifiedBrowserWindow: false,
            securitySnapshot: {
                snapshotCalls += 1
                return self.read(self.fullArray(role: "AXWindow" as NSString, subrole: "AXStandardWindow" as NSString, protected: self.error(.attributeUnsupported)))
            }
        )
        XCTAssertEqual(safeWindow, .fallbackToUnfocusedWindow)
        XCTAssertEqual(snapshotCalls, 1)

        // 3. Non-browser sensitive AXWindow (AXContainsProtectedContent or sensitive subrole) fails closed.
        let protectedWindow = AXFieldProvider.evaluateSelfFocusedWindow(
            expectedPID: 42,
            windowPID: 42,
            preverifiedBrowserWindow: false,
            securitySnapshot: {
                self.read(self.fullArray(role: "AXWindow" as NSString, subrole: "AXStandardWindow" as NSString, protected: kCFBooleanTrue!))
            }
        )
        XCTAssertEqual(protectedWindow, .sensitiveBlocked)

        let sensitiveSubroleWindow = AXFieldProvider.evaluateSelfFocusedWindow(
            expectedPID: 42,
            windowPID: 42,
            preverifiedBrowserWindow: false,
            securitySnapshot: {
                self.read(self.fullArray(role: "AXWindow" as NSString, subrole: "AXProtectedDialog" as NSString, protected: kCFBooleanFalse!))
            }
        )
        XCTAssertEqual(sensitiveSubroleWindow, .sensitiveBlocked)

        // 4. Budget/timeout denial, AX error, malformed security, and wrong role fail with required boundary codes.
        let notPermitted = AXFieldProvider.evaluateSelfFocusedWindow(
            expectedPID: 42,
            windowPID: 42,
            preverifiedBrowserWindow: false,
            securitySnapshot: {
                AXMetadataBatch.Snapshot(status: .notPermitted, roleStatus: .notRead, subroleStatus: .notRead, protectedStatus: .notRead)
            }
        )
        XCTAssertEqual(notPermitted, .boundaryFailed(status: .notPermitted, surfaceFailure: .boundaryIncomplete, error: nil))

        let apiFailed = AXFieldProvider.evaluateSelfFocusedWindow(
            expectedPID: 42,
            windowPID: 42,
            preverifiedBrowserWindow: false,
            securitySnapshot: {
                AXMetadataBatch.Snapshot(status: .apiFailure(.cannotComplete), roleStatus: .notRead, subroleStatus: .notRead, protectedStatus: .notRead)
            }
        )
        XCTAssertEqual(apiFailed, .boundaryFailed(status: .unavailable, surfaceFailure: .boundaryUnverified, error: .cannotComplete))

        let wrongRole = AXFieldProvider.evaluateSelfFocusedWindow(
            expectedPID: 42,
            windowPID: 42,
            preverifiedBrowserWindow: false,
            securitySnapshot: {
                self.read(self.fullArray(role: "AXGroup" as NSString, subrole: self.error(.noValue), protected: kCFBooleanFalse!))
            }
        )
        XCTAssertEqual(wrongRole, .boundaryFailed(status: .unavailable, surfaceFailure: .boundaryUnverified, error: nil))

        let untraversable = AXFieldProvider.evaluateSelfFocusedWindow(
            expectedPID: 42,
            windowPID: 42,
            preverifiedBrowserWindow: false,
            securitySnapshot: {
                self.read(self.fullArray(role: "AXWindow" as NSString, subrole: self.error(.cannotComplete), protected: kCFBooleanFalse!))
            }
        )
        XCTAssertEqual(untraversable, .boundaryFailed(status: .unavailable, surfaceFailure: .boundaryUnverified, error: nil))

        // 5. Missing, mismatched, or malformed PID fails before inspecting window metadata.
        XCTAssertEqual(
            AXFieldProvider.evaluateSelfFocusedWindow(expectedPID: 42, windowPID: nil, preverifiedBrowserWindow: false, securitySnapshot: {
                XCTFail("securitySnapshot must not run when window PID is unavailable")
                return AXMetadataBatch.Snapshot(status: .notPermitted, roleStatus: .notRead, subroleStatus: .notRead, protectedStatus: .notRead)
            }),
            .boundaryFailed(status: .unavailable, surfaceFailure: .boundaryAXFailed, error: nil)
        )
        XCTAssertEqual(
            AXFieldProvider.evaluateSelfFocusedWindow(expectedPID: 42, windowPID: 99, preverifiedBrowserWindow: false, securitySnapshot: {
                XCTFail("securitySnapshot must not run on PID mismatch")
                return AXMetadataBatch.Snapshot(status: .notPermitted, roleStatus: .notRead, subroleStatus: .notRead, protectedStatus: .notRead)
            }),
            .boundaryFailed(status: .mismatch, surfaceFailure: .boundaryMismatch, error: nil)
        )
        XCTAssertEqual(
            AXFieldProvider.evaluateSelfFocusedWindow(expectedPID: 42, windowPID: 0, preverifiedBrowserWindow: false, securitySnapshot: {
                XCTFail("securitySnapshot must not run on invalid PID")
                return AXMetadataBatch.Snapshot(status: .notPermitted, roleStatus: .notRead, subroleStatus: .notRead, protectedStatus: .notRead)
            }),
            .boundaryFailed(status: .malformed, surfaceFailure: .boundaryAXFailed, error: nil)
        )

        // 6. Latching window boundary failure or sensitive window immediately blocks unfocused-window fallback
        //    so rejected cross-PID / boundary-failed windows never enter resolveUnfocusedWindow().
        let app = ApplicationIdentity(applicationId: "org.blenderfoundation.blender", processId: 42, processStartTime: "birth")
        let boundaryProvider = AXFieldProvider(expected: app, timeoutMs: 250)
        XCTAssertTrue(boundaryProvider.canFallbackToUnfocusedWindow)
        boundaryProvider.markWindowBoundaryFailed(.boundaryMismatch)
        XCTAssertTrue(boundaryProvider.isWindowBoundaryFailed)
        XCTAssertFalse(boundaryProvider.canFallbackToUnfocusedWindow)
        XCTAssertEqual(boundaryProvider.surfaceFailure, .boundaryMismatch)

        let sensitiveProvider = AXFieldProvider(expected: app, timeoutMs: 250)
        sensitiveProvider.markSensitiveWindowBlocked()
        XCTAssertFalse(sensitiveProvider.canFallbackToUnfocusedWindow)
        XCTAssertEqual(sensitiveProvider.surfaceFailure, .securityExcluded)
    }

    func testAXSurfaceBackendSessionComposesDocumentForAXWindowOnlyAndHonorsCapAndSensitivity() {
        let windowWithDoc = read(fullArray(
            role: "AXWindow" as NSString,
            subrole: "AXStandardWindow" as NSString,
            protected: kCFBooleanFalse!,
            title: "Scene — Blender" as NSString,
            url: "https://fallback.invalid" as NSString,
            document: "file:///Users/demo/scene.blend" as NSString
        ))
        XCTAssertEqual(
            AXSurfaceBackendSession.composeNodeDisplayText(role: "AXWindow", facts: windowWithDoc, maxUnits: 1024),
            "Scene — Blender (file:///Users/demo/scene.blend)"
        )

        // AXWindow display text is strictly capped at SafeAXDisplayText.maxWindowDisplayUnits (256)
        // even when the adapter allows 1024 units for terminal content leaves.
        let longPath = "file:///Users/demo/" + String(repeating: "segment/", count: 40) + "scene.blend"
        let longWindow = read(fullArray(
            role: "AXWindow" as NSString,
            subrole: "AXStandardWindow" as NSString,
            protected: kCFBooleanFalse!,
            title: "Long Project" as NSString,
            document: longPath as NSString
        ))
        let composedLong = AXSurfaceBackendSession.composeNodeDisplayText(role: "AXWindow", facts: longWindow, maxUnits: 1024)
        XCTAssertEqual(composedLong?.utf16.count, SafeAXDisplayText.maxWindowDisplayUnits)

        // When AXDocument is absent, AXWindow falls back to safeURL.
        let windowUrlFallback = read(fullArray(
            role: "AXWindow" as NSString,
            subrole: "AXStandardWindow" as NSString,
            protected: kCFBooleanFalse!,
            title: "Docs" as NSString,
            url: "https://docs.example.com" as NSString
        ))
        XCTAssertEqual(
            AXSurfaceBackendSession.composeNodeDisplayText(role: "AXWindow", facts: windowUrlFallback, maxUnits: 256),
            "Docs (https://docs.example.com)"
        )

        // Sensitive AXWindow suppresses both title and document.
        let sensitiveWindow = read(fullArray(
            role: "AXWindow" as NSString,
            subrole: "AXStandardWindow" as NSString,
            protected: kCFBooleanTrue!,
            title: "Vault" as NSString,
            document: "file:///secret/vault.kdbx" as NSString
        ))
        XCTAssertNil(AXSurfaceBackendSession.composeNodeDisplayText(role: "AXWindow", facts: sensitiveWindow, maxUnits: 256))

        // Non-window roles (AXWebArea / AXLink) ignore AXDocument and use AXURL only.
        let webArea = read(fullArray(
            role: "AXWebArea" as NSString,
            subrole: error(.noValue),
            protected: kCFBooleanFalse!,
            title: "Home" as NSString,
            url: "https://example.com" as NSString,
            document: "file:///should-not-appear.html" as NSString
        ))
        XCTAssertEqual(
            AXSurfaceBackendSession.composeNodeDisplayText(role: "AXWebArea", facts: webArea, maxUnits: 256),
            "Home (https://example.com)"
        )
    }
}
