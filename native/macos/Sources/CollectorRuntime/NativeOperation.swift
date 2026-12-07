import Foundation
import ApplicationServices

/// Closed diagnostic codes for native OS / AX API calls recorded in shared memory.
enum NativeAPI: Int64, CaseIterable, Sendable {
    case none = 0
    case setMessagingTimeout = 1
    case copyAttributeNames = 2
    case copyAttributeValue = 3
    case isAttributeSettable = 4
    case setAttributeValue = 5
    case copyMultipleAttributeValues = 6
    case getPid = 7
    case getAttributeValueCount = 8
    case copyAttributeValues = 9
    case copyParameterizedAttributeNames = 10
    case copyParameterizedAttributeValue = 11
    case observerCreate = 12
    case observerAddNotification = 13
    case observerRemoveNotification = 14
    case desktopAssessment = 15
    case axIsProcessTrusted = 16
    case isSecureEventInputEnabled = 17
    case frontmostApplication = 18
    case applicationIdentity = 19
    case cgSessionCopyCurrentDictionary = 20
    case ioRegistryGetRootEntry = 21
    case ioRegistryEntryCreateCFProperty = 22
    case auditSession = 23
}

/// Closed diagnostic codes for queried AX / IOKit attribute names.
/// Unknown attribute names map to `.none` (0) and never leave the worker process.
enum NativeAttribute: Int64, CaseIterable, Sendable {
    case none = 0
    case manualAccessibility = 1
    case enhancedUserInterface = 2
    case focusedUIElement = 3
    case focusedWindow = 4
    case window = 5
    case topLevelUIElement = 6
    case role = 7
    case subrole = 8
    case containsProtectedContent = 9
    case children = 10
    case parent = 11
    case numberOfCharacters = 12
    case stringForRange = 13
    case value = 14
    case position = 15
    case size = 16
    case editable = 17
    case selectedTextRange = 18
    case visibleRangeOrChildren = 19
    case metadataBatch = 20
    case textMarker = 21
    case ioConsoleLocked = 22
    case ioConsoleUsers = 23
    case mainWindow = 24
    case menuBar = 25
    case selectedChildren = 26
    case menuMetadataBatch = 27
    case securityMetadataBatch = 28
    case controlValueBatch = 29
}

/// Closed diagnostic codes for worker execution stages recorded in shared memory
/// and the background watchdog.
enum WorkerOperation: Int64, CaseIterable, Sendable {
    case none = 0
    case authority = 1
    case enablement = 2
    case focusedReader = 3
    case fieldGate = 4
    case observerRemove = 5
    case observerCreate = 6
    case observerAdd = 7
    case selection = 8
    case surface = 9
    case finalField = 10
    case finalDesktop = 11
    case inputBegin = 12
    case inputDrain = 13
    case windowAnchor = 14
    case completed = 15
    case requestBegin = 16
    case postReadPoll = 17
    case responseEncode = 18
    case idlePoll = 19
    case pipeWrite = 20
    case runLoopWait = 21
    case retire = 22
}

typealias SessionReadOperation = WorkerOperation

/// Fixed numeric diagnostics around the existing AX C calls. No new queries, text,
/// handles or attribute names leave this process; unknown names map to `.none`.
/// These wrappers return the original status/value without granting authority.
enum NativeOperation {
    static func attributeCode(_ name: CFString) -> NativeAttribute {
        switch name as String {
        case "AXManualAccessibility": return .manualAccessibility
        case "AXEnhancedUserInterface": return .enhancedUserInterface
        case "AXFocusedUIElement": return .focusedUIElement
        case "AXFocusedWindow": return .focusedWindow
        case "AXMainWindow": return .mainWindow
        case "AXMenuBar": return .menuBar
        case "AXSelectedChildren": return .selectedChildren
        case "AXWindow": return .window
        case "AXTopLevelUIElement": return .topLevelUIElement
        case "AXRole": return .role
        case "AXSubrole": return .subrole
        case "AXContainsProtectedContent": return .containsProtectedContent
        case "AXChildren": return .children
        case "AXParent": return .parent
        case "AXNumberOfCharacters": return .numberOfCharacters
        case "AXStringForRange": return .stringForRange
        case "AXValue", "AXValueDescription": return .value
        case "AXPosition": return .position
        case "AXSize": return .size
        case "AXEditable": return .editable
        case "AXSelectedTextRange": return .selectedTextRange
        case "AXVisibleChildren", "AXVisibleCharacterRange": return .visibleRangeOrChildren
        case "AXTextMarkerForIndex", "AXStringForTextMarkerRange": return .textMarker
        default: return .none
        }
    }

    static func attribute(_ name: CFString) -> Int64 {
        attributeCode(name).rawValue
    }

    static func setTimeout(_ element: AXUIElement, _ seconds: Float) -> AXError {
        WorkerProgress.withCall(api: .setMessagingTimeout) { AXUIElementSetMessagingTimeout(element, seconds) }
    }

    static func copyNames(_ element: AXUIElement, _ value: UnsafeMutablePointer<CFArray?>) -> AXError {
        WorkerProgress.withCall(api: .copyAttributeNames) { AXUIElementCopyAttributeNames(element, value) }
    }

    static func copyValue(_ element: AXUIElement, _ name: CFString, _ value: UnsafeMutablePointer<CFTypeRef?>) -> AXError {
        WorkerProgress.withCall(api: .copyAttributeValue, attribute: attributeCode(name)) {
            AXUIElementCopyAttributeValue(element, name, value)
        }
    }

    static func isAttributeSettable(_ element: AXUIElement, _ name: CFString, _ settable: UnsafeMutablePointer<DarwinBoolean>) -> AXError {
        WorkerProgress.withCall(api: .isAttributeSettable, attribute: attributeCode(name)) {
            AXUIElementIsAttributeSettable(element, name, settable)
        }
    }

    static func setAttributeValue(_ element: AXUIElement, _ name: CFString, _ value: CFTypeRef) -> AXError {
        WorkerProgress.withCall(api: .setAttributeValue, attribute: attributeCode(name)) {
            AXUIElementSetAttributeValue(element, name, value)
        }
    }

    static func copyMultipleValues(
        _ element: AXUIElement,
        _ attributes: CFArray,
        _ options: AXCopyMultipleAttributeOptions = AXCopyMultipleAttributeOptions(rawValue: 0),
        attribute: NativeAttribute = .metadataBatch,
        _ values: UnsafeMutablePointer<CFArray?>
    ) -> AXError {
        WorkerProgress.withCall(api: .copyMultipleAttributeValues, attribute: attribute) {
            AXUIElementCopyMultipleAttributeValues(element, attributes, options, values)
        }
    }

    static func getPid(_ element: AXUIElement, _ value: UnsafeMutablePointer<pid_t>) -> AXError {
        WorkerProgress.withCall(api: .getPid) { AXUIElementGetPid(element, value) }
    }

    static func getCount(_ element: AXUIElement, _ name: CFString, _ value: UnsafeMutablePointer<CFIndex>) -> AXError {
        WorkerProgress.withCall(api: .getAttributeValueCount, attribute: attributeCode(name)) {
            AXUIElementGetAttributeValueCount(element, name, value)
        }
    }

    static func copyValues(
        _ element: AXUIElement,
        _ name: CFString,
        _ offset: CFIndex,
        _ count: CFIndex,
        _ value: UnsafeMutablePointer<CFArray?>
    ) -> AXError {
        WorkerProgress.withCall(api: .copyAttributeValues, attribute: attributeCode(name)) {
            AXUIElementCopyAttributeValues(element, name, offset, count, value)
        }
    }

    static func parameterizedNames(_ element: AXUIElement, _ value: UnsafeMutablePointer<CFArray?>) -> AXError {
        WorkerProgress.withCall(api: .copyParameterizedAttributeNames) {
            AXUIElementCopyParameterizedAttributeNames(element, value)
        }
    }

    static func parameterizedValue(
        _ element: AXUIElement,
        _ name: CFString,
        _ parameter: CFTypeRef,
        _ value: UnsafeMutablePointer<CFTypeRef?>
    ) -> AXError {
        WorkerProgress.withCall(api: .copyParameterizedAttributeValue, attribute: attributeCode(name)) {
            AXUIElementCopyParameterizedAttributeValue(element, name, parameter, value)
        }
    }

    static func observerCreate(
        _ pid: pid_t,
        _ callback: @escaping AXObserverCallback,
        _ observer: UnsafeMutablePointer<AXObserver?>
    ) -> AXError {
        WorkerProgress.withCall(api: .observerCreate) {
            AXObserverCreate(pid, callback, observer)
        }
    }

    static func observerAddNotification(
        _ observer: AXObserver,
        _ element: AXUIElement,
        _ notification: CFString,
        _ refcon: UnsafeMutableRawPointer?
    ) -> AXError {
        WorkerProgress.withCall(api: .observerAddNotification) {
            AXObserverAddNotification(observer, element, notification, refcon)
        }
    }

    static func observerRemoveNotification(
        _ observer: AXObserver,
        _ element: AXUIElement,
        _ notification: CFString
    ) -> AXError {
        WorkerProgress.withCall(api: .observerRemoveNotification) {
            AXObserverRemoveNotification(observer, element, notification)
        }
    }
}
