import Foundation

/// A runnable environment derived from a VM image: RAM and storage allocation,
/// mounted disks, per-state overlay, machine identity, and at most one active
/// agentic session. The saved machine state (`.vzvmsave`) is valid only for the
/// exact configuration that produced it.
struct VMStateEntity: Codable, Identifiable, Equatable {
    var id: UUID
    var name: String
    var notes: String
    var imageID: UUID
    var cpuCount: Int
    var memorySizeBytes: UInt64
    /// The boot disk capacity the state should have, overriding the base
    /// image's disk size. nil means inherit. Grow-only: the disk is never
    /// shrunk below what it already occupies.
    var baseStorageSizeBytes: Int64?
    var machineIdentifierData: Data
    var extraDisks: [ExtraDiskEntity]
    var savedStateFileName: String?
    /// Fingerprint (allocated size and modification timestamp) of the boot
    /// overlay captured while the VM was paused for the save. A saved machine
    /// state is only valid on the exact disk it was saved with; a nil or
    /// mismatched signature means the save is stale and must not be restored.
    var savedStateDiskSignature: String?
    var activeSessionID: String?
    /// Post-setup step completion; nil until the first provisioning run.
    var provisioning: ProvisioningEntity?
    var createdAt: Date

    init(id: UUID = UUID(),
         name: String,
         notes: String = "",
         imageID: UUID,
         cpuCount: Int,
         memorySizeBytes: UInt64,
         baseStorageSizeBytes: Int64? = nil,
         machineIdentifierData: Data,
         extraDisks: [ExtraDiskEntity] = [],
         savedStateFileName: String? = nil,
         savedStateDiskSignature: String? = nil,
         activeSessionID: String? = nil,
         provisioning: ProvisioningEntity? = nil,
         createdAt: Date = Date()) {
        self.id = id
        self.name = name
        self.notes = notes
        self.imageID = imageID
        self.cpuCount = cpuCount
        self.memorySizeBytes = memorySizeBytes
        self.baseStorageSizeBytes = baseStorageSizeBytes
        self.machineIdentifierData = machineIdentifierData
        self.extraDisks = extraDisks
        self.savedStateFileName = savedStateFileName
        self.savedStateDiskSignature = savedStateDiskSignature
        self.activeSessionID = activeSessionID
        self.provisioning = provisioning
        self.createdAt = createdAt
    }
}
