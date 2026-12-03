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
    var machineIdentifierData: Data
    var extraDisks: [ExtraDiskEntity]
    var savedStateFileName: String?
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
         machineIdentifierData: Data,
         extraDisks: [ExtraDiskEntity] = [],
         savedStateFileName: String? = nil,
         activeSessionID: String? = nil,
         provisioning: ProvisioningEntity? = nil,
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
        self.provisioning = provisioning
        self.createdAt = createdAt
    }
}
