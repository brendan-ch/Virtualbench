import Foundation

/// The base image of an environment: OS-only data that is shared by many states.
/// Never written while any state references it.
struct VMImage: Codable, Identifiable, Equatable {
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

/// A disk attached to a state in addition to the boot disk.
struct ExtraDisk: Codable, Identifiable, Equatable {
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

/// A runnable environment derived from a VM image: RAM and storage allocation,
/// mounted disks, per-state overlay, machine identity, and at most one active
/// agentic session. The saved machine state (`.vzvmsave`) is valid only for the
/// exact configuration that produced it.
struct VMState: Codable, Identifiable, Equatable {
    var id: UUID
    var name: String
    var notes: String
    var imageID: UUID
    var cpuCount: Int
    var memorySizeBytes: UInt64
    var machineIdentifierData: Data
    var extraDisks: [ExtraDisk]
    var savedStateFileName: String?
    var activeSessionID: String?
    var createdAt: Date

    init(id: UUID = UUID(),
         name: String,
         notes: String = "",
         imageID: UUID,
         cpuCount: Int,
         memorySizeBytes: UInt64,
         machineIdentifierData: Data,
         extraDisks: [ExtraDisk] = [],
         savedStateFileName: String? = nil,
         activeSessionID: String? = nil,
         createdAt: Date = Date()) {
        self.id = id
        self.name = name
        self.notes = notes
        self.imageID = imageID
        self.cpuCount = cpuCount
        self.memorySizeBytes = memorySizeBytes
        self.machineIdentifierData = machineIdentifierData
        self.extraDisks = extraDisks
        self.savedStateFileName = savedStateFileName
        self.activeSessionID = activeSessionID
        self.createdAt = createdAt
    }
}

struct Library: Codable, Equatable {
    var images: [VMImage] = []
    var states: [VMState] = []
}

enum LibraryError: LocalizedError, Equatable {
    case imageNotFound(UUID)
    case stateNotFound(UUID)
    case imageInUse(UUID, stateCount: Int)
    case stateRunning(UUID)
    case stateBusy(UUID, reason: String)
    case sessionConflict(UUID)
    case notTheOwningSession(UUID)
    case invalidName
    case io(String)

    var errorDescription: String? {
        switch self {
        case .imageNotFound(let id):
            return "VM image \(id) does not exist."
        case .stateNotFound(let id):
            return "VM state \(id) does not exist."
        case .imageInUse(let id, let count):
            return "VM image \(id) is used by \(count) state(s). Delete those states first."
        case .stateRunning(let id):
            return "VM state \(id) is running. Stop it before performing this operation."
        case .stateBusy(let id, let reason):
            return "VM state \(id) is busy: \(reason)."
        case .sessionConflict(let id):
            return "VM state \(id) already has an active agentic session."
        case .notTheOwningSession(let id):
            return "The given session does not own VM state \(id)."
        case .invalidName:
            return "The name must contain at least one non-whitespace character."
        case .io(let message):
            return message
        }
    }
}
