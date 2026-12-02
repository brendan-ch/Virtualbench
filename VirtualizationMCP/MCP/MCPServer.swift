import Combine
import Foundation
import Network

/// Settings for the MCP server, persisted in UserDefaults.
@MainActor
final class MCPServerSettings: ObservableObject {
    static let portKey = "mcp.port"
    static let exposeOnLANKey = "mcp.exposeOnLAN"
    static let defaultPort = 7717

    private let defaults: UserDefaults

    @Published var port: Int {
        didSet { defaults.set(port, forKey: Self.portKey) }
    }

    /// When false (default) the server only listens on the loopback interface.
    @Published var exposeOnLAN: Bool {
        didSet { defaults.set(exposeOnLAN, forKey: Self.exposeOnLANKey) }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let storedPort = defaults.integer(forKey: Self.portKey)
        port = storedPort > 0 ? storedPort : Self.defaultPort
        if let argumentPort = defaults.volatileDomain(forName: UserDefaults.argumentDomain)[Self.portKey] as? Int,
           argumentPort > 0 {
            ErrorLog.shared.log("MCP Server",
                                "Port \(argumentPort) set by launch argument -\(Self.portKey)")
        }
        exposeOnLAN = defaults.bool(forKey: Self.exposeOnLANKey)
    }
}

/// Minimal HTTP server speaking MCP Streamable HTTP on top of Network.framework.
/// POST /mcp carries JSON-RPC messages; responses are plain JSON (no SSE
/// streams needed because the server sends no unsolicited messages).
@MainActor
final class MCPServer: ObservableObject {
    @Published private(set) var isRunning = false
    @Published private(set) var boundAddress: String?

    private var listener: NWListener?
    private let service: MCPService
    private var settings: MCPServerSettings
    private let sessionID = UUID().uuidString
    private var pendingBuffers: [ObjectIdentifier: Data] = [:]

    init(library: LibraryStore, vmManager: VMManager, exchange: ProjectExchange,
         settings: MCPServerSettings) {
        self.service = MCPService(library: library, vmManager: vmManager, exchange: exchange)
        self.settings = settings
    }

    func start() throws {
        guard !isRunning else { return }
        do {
            let parameters = NWParameters.tcp
            let port = NWEndpoint.Port(integerLiteral: UInt16(clamping: settings.port))
            if settings.exposeOnLAN {
                // Listen on all interfaces (the user opted into LAN exposure).
                let listener = try NWListener(using: parameters, on: port)
                self.listener = listener
                beginAccepting(listener, addressDescription: "*:\(port.rawValue)")
            } else {
                // Loopback only.
                parameters.requiredLocalEndpoint = NWEndpoint.hostPort(
                    host: .ipv4(.loopback), port: port)
                let listener = try NWListener(using: parameters)
                self.listener = listener
                beginAccepting(listener, addressDescription: "127.0.0.1:\(port.rawValue)")
            }
        } catch {
            ErrorLog.shared.log("MCP Server",
                                "Failed to start on port \(settings.port): \(error.localizedDescription)")
            throw error
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
        isRunning = false
        boundAddress = nil
        pendingBuffers.removeAll()
    }

    private func beginAccepting(_ listener: NWListener, addressDescription: String) {
        listener.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            Task { @MainActor in
                switch state {
                case .ready:
                    self.isRunning = true
                    self.boundAddress = addressDescription
                case .failed(let error):
                    self.isRunning = false
                    self.boundAddress = "failed: \(error.localizedDescription)"
                    ErrorLog.shared.log("MCP Server",
                                        "Listener failed: \(error.localizedDescription)")
                case .cancelled:
                    self.isRunning = false
                default:
                    break
                }
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            Task { @MainActor in
                self.accept(connection)
            }
        }
        listener.start(queue: .global(qos: .utility))
    }

    private func accept(_ connection: NWConnection) {
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection, state == .ready else { return }
            Task { @MainActor in
                self.receiveLoop(connection)
            }
        }
        connection.start(queue: .global(qos: .utility))
    }

    private func receiveLoop(_ connection: NWConnection) {
        let key = ObjectIdentifier(connection)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) {
            [weak self] data, _, isComplete, error in
            guard let self else { return }
            Task { @MainActor in
                if let data, !data.isEmpty {
                    self.pendingBuffers[key, default: Data()].append(data)
                    self.processBuffer(connection, key: key)
                }
                if error != nil || isComplete {
                    self.pendingBuffers.removeValue(forKey: key)
                    connection.cancel()
                } else {
                    self.receiveLoop(connection)
                }
            }
        }
    }

    /// Parses complete HTTP requests from the buffer and responds.
    private func processBuffer(_ connection: NWConnection, key: ObjectIdentifier) {
        guard var buffer = pendingBuffers[key], !buffer.isEmpty else { return }
        guard let headerEnd = buffer.range(of: Data("\r\n\r\n".utf8)) else { return }

        let headerData = buffer[buffer.startIndex..<headerEnd.lowerBound]
        guard let headerText = String(data: headerData, encoding: .utf8) else {
            respond(connection, status: "400 Bad Request", body: "Unreadable request")
            return
        }
        let contentLength = parseContentLength(headerText)
        let bodyStart = headerEnd.upperBound
        let available = buffer.distance(from: bodyStart, to: buffer.endIndex)
        guard available >= contentLength else { return }

        let bodyData = buffer[bodyStart..<buffer.index(bodyStart, offsetBy: contentLength)]
        buffer.removeSubrange(buffer.startIndex..<buffer.index(bodyStart, offsetBy: contentLength))
        pendingBuffers[key] = buffer

        guard isPOSTToMCPEndpoint(headerText) else {
            respond(connection, status: "404 Not Found", body: "Not found")
            return
        }
        Task { @MainActor in
            let response = await service.handle(Data(bodyData))
            switch response {
            case .some(let rpcResponse):
                respond(connection, status: "200 OK", body: rpcResponse.encodedString,
                        sessionID: sessionID)
            case .none:
                // Notification: acknowledge without a body.
                respond(connection, status: "202 Accepted", body: "")
            }
        }
    }

    private func isPOSTToMCPEndpoint(_ headerText: String) -> Bool {
        guard let requestLine = headerText.split(separator: "\r\n", maxSplits: 1).first else {
            return false
        }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else { return false }
        return parts[0] == "POST" && (parts[1] == "/mcp" || parts[1] == "/mcp/")
    }

    private func parseContentLength(_ headerText: String) -> Int {
        for line in headerText.split(separator: "\r\n") {
            let lowered = line.lowercased()
            if lowered.hasPrefix("content-length:") {
                return Int(line.dropFirst("content-length:".count)
                    .trimmingCharacters(in: .whitespaces)) ?? 0
            }
        }
        return 0
    }

    private func respond(_ connection: NWConnection,
                         status: String,
                         body: String,
                         sessionID: String? = nil) {
        var headers = "HTTP/1.1 \(status)\r\n"
        + "Content-Type: application/json\r\n"
        + "Content-Length: \(body.utf8.count)\r\n"
        + "Connection: close\r\n"
        if let sessionID {
            headers += "Mcp-Session-Id: \(sessionID)\r\n"
        }
        headers += "\r\n"
        let payload = Data(headers.utf8) + Data(body.utf8)
        connection.send(content: payload, completion: .contentProcessed { [weak connection] _ in
            connection?.cancel()
        })
    }
}
