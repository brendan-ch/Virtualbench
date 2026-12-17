import Foundation

/// Minimal JSON-RPC 2.0 value type for MCP message payloads.
enum JSONValue: Codable, Equatable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let bool = try? container.decode(Bool.self) {
            self = .bool(bool)
        } else if let number = try? container.decode(Double.self) {
            self = .number(number)
        } else if let string = try? container.decode(String.self) {
            self = .string(string)
        } else if let array = try? container.decode([JSONValue].self) {
            self = .array(array)
        } else if let object = try? container.decode([String: JSONValue].self) {
            self = .object(object)
        } else {
            throw DecodingError.dataCorruptedError(in: container,
                                                   debugDescription: "Unsupported JSON value")
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .number(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }

    var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    var objectValue: [String: JSONValue]? {
        if case .object(let value) = self { return value }
        return nil
    }

    var arrayValue: [JSONValue]? {
        if case .array(let value) = self { return value }
        return nil
    }

    var intValue: Int? {
        if case .number(let value) = self { return Int(value) }
        return nil
    }

    var doubleValue: Double? {
        if case .number(let value) = self { return value }
        return nil
    }

    var boolValue: Bool? {
        if case .bool(let value) = self { return value }
        return nil
    }

    var encodedString: String {
        let data = (try? JSONEncoder().encode(self)) ?? Data("null".utf8)
        return String(data: data, encoding: .utf8) ?? "null"
    }
}

struct JSONRPCRequest: Codable {
    var jsonrpc: String
    var id: JSONValue?
    var method: String
    var params: JSONValue?
}

struct JSONRPCResponse: Codable {
    var jsonrpc = "2.0"
    var id: JSONValue?
    var result: JSONValue?
    var error: JSONRPCError?

    struct JSONRPCError: Codable {
        var code: Int
        var message: String
        var data: JSONValue?
    }

    static func success(id: JSONValue?, _ result: JSONValue) -> JSONRPCResponse {
        JSONRPCResponse(id: id, result: result, error: nil)
    }

    static func failure(id: JSONValue?, code: Int, message: String,
                        data: JSONValue? = nil) -> JSONRPCResponse {
        JSONRPCResponse(id: id, result: nil,
                        error: JSONRPCError(code: code, message: message, data: data))
    }

    var encodedString: String {
        let data = (try? JSONEncoder().encode(self)) ?? Data("{}".utf8)
        return String(data: data, encoding: .utf8) ?? "{}"
    }
}
