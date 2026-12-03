import Combine
import Foundation

/// Settings for the MCP server, persisted in UserDefaults.
@MainActor
final class MCPServerSettingsStore: ObservableObject {
    static let portKey = "mcp.port"
    static let exposeOnLANKey = "mcp.exposeOnLAN"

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
        port = storedPort > 0 ? storedPort : 7717
        exposeOnLAN = defaults.bool(forKey: Self.exposeOnLANKey)
    }
}
