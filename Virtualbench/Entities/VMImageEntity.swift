import Foundation

/// The base image of an environment: OS-only data that is shared by many states.
/// Never written while any state references it.
struct VMImageEntity: Codable, Identifiable, Equatable {
    var id: UUID
    var name: String
    var notes: String
    var diskFileName: String
    var hardwareModelData: Data?
    var macOSVersion: String?
    var createdAt: Date

    init(id: UUID = UUID(),
         name: String,
         notes: String = "",
         diskFileName: String,
         hardwareModelData: Data? = nil,
         macOSVersion: String? = nil,
         createdAt: Date = Date()) {
        self.id = id
        self.name = name
        self.notes = notes
        self.diskFileName = diskFileName
        self.hardwareModelData = hardwareModelData
        self.macOSVersion = macOSVersion
        self.createdAt = createdAt
    }
}
