import Foundation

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
