import Foundation
import Virtualization

/// Builds a sample library on a temporary base directory so previews show
/// realistic content without touching the user's real library.
@MainActor
func previewLibrary() -> LibraryStore {
    let base = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("preview-\(UUID().uuidString)", isDirectory: true)
    let store = LibraryStore(baseDirectory: base)
    guard let source = try? makePreviewDisk(named: "disk-0.img") else { return store }

    guard let image = try? store.createImage(name: "macOS 27.2 base",
                                             notes: "primary base image",
                                             diskSourceURL: source) else { return store }

    _ = try? store.createState(fromImage: image.id, name: "agent-primary",
                               notes: "default agent runner",
                               cpuCount: 4, memorySizeBytes: 8_589_934_592)
    _ = try? store.createState(fromImage: image.id, name: "agent-secondary",
                               cpuCount: 2, memorySizeBytes: 4_294_967_296)
    if store.library.states.count >= 2 {
        _ = try? store.addExtraDisk(store.library.states[0].id,
                                    sizeBytes: 34_359_738_368)
        _ = try? store.setSavedMachineState(store.library.states[1].id,
                                            fileName: "saved.vzvmsave")
    }
    return store
}

private func makePreviewDisk(named name: String) throws -> URL {
    let url = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("preview-\(UUID().uuidString)-\(name)")
    try LibraryStore.createRawDiskImage(at: url, sizeBytes: 1024)
    return url
}

/// A sample MCP server wired to a temporary preview library.
@MainActor
func previewServer() -> MCPServerService {
    let store = LibraryStore(baseDirectory: URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("preview-\(UUID().uuidString)", isDirectory: true))
    let manager = VMManagerService(library: store)
    let exchange = ProjectExchangeService(store: store)
    let settings = MCPServerSettingsStore()
    return MCPServerService(library: store, vmManager: manager,
                     exchange: exchange, settings: settings)
}
