import Foundation

/// A disk attached to a state in addition to the boot disk.
struct ExtraDiskEntity: Codable, Identifiable, Equatable {
    var id: UUID
    var fileName: String
    var sizeBytes: Int64
    var readOnly: Bool

    init(id: UUID = UUID(), fileName: String, sizeBytes: Int64, readOnly: Bool = false) {
        self.id = id
        self.fileName = fileName
        self.sizeBytes = sizeBytes
        self.readOnly = readOnly
    }
}
