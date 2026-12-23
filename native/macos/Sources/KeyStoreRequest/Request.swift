import Foundation

public enum KeyStoreRequestError: Error {
    case invalidArguments
    case invalidInput
    case tooLarge
}

/// Parses bounded JSON stdin requests before touching Keychain APIs.
public struct KeyStoreRequest: Decodable, Equatable {
    public let version: Int
    public let command: String
    public let service: String
    public let account: String

    public static func read(arguments: [String], from input: FileHandle) throws -> KeyStoreRequest {
        guard arguments.count == 3, arguments[1] == "--command", ["get", "create", "delete", "authorize"].contains(arguments[2]) else {
            throw KeyStoreRequestError.invalidArguments
        }
        var bytes = Data()
        while true {
            guard let part = try input.read(upToCount: 2049 - bytes.count), !part.isEmpty else { break }
            bytes.append(part)
            guard bytes.count <= 2048 else { throw KeyStoreRequestError.tooLarge }
        }
        guard let dictionary = try JSONSerialization.jsonObject(with: bytes) as? [String: Any],
              Set(dictionary.keys) == Set(["version", "command", "service", "account"]) else {
            throw KeyStoreRequestError.invalidInput
        }
        let request = try JSONDecoder().decode(KeyStoreRequest.self, from: bytes)
        guard request.version == 1, request.command == arguments[2],
              Self.isValidIdentifier(request.service),
              Self.isValidIdentifier(request.account) else {
            throw KeyStoreRequestError.invalidInput
        }
        return request
    }

    private static func isValidIdentifier(_ value: String) -> Bool {
        let utf8 = value.utf8
        guard !utf8.isEmpty, utf8.count <= 128 else { return false }
        return utf8.allSatisfy { b in
            (b >= 0x30 && b <= 0x39) || // 0-9
            (b >= 0x41 && b <= 0x5A) || // A-Z
            (b >= 0x61 && b <= 0x7A) || // a-z
            b == 0x2E || b == 0x5F || b == 0x2D // . _ -
        }
    }
}
