import Foundation
import Virtualization
#if canImport(DiskImageKit)
import DiskImageKit
#endif

enum VMConfigurationError: LocalizedError {
    case missingHardwareModel(UUID)
    case machineIdentifierCorrupt(UUID)
    case baseDiskMissing(String)
    case blankBaseDisk(String)
    case incompatibleOverlay(UUID, underlying: String)
    case clampingFailed(String)

    var errorDescription: String? {
        switch self {
        case .missingHardwareModel(let id):
            return "VM image \(id) has no hardware model. Images must be created from a macOS restore image."
        case .machineIdentifierCorrupt(let id):
            return "The machine identifier of VM state \(id) is corrupt."
        case .baseDiskMissing(let path):
            return "The base disk image is missing at \(path)."
        case .blankBaseDisk(let path):
            return "The base disk at \(path) is blank; macOS was never installed on it. "
                   + "Delete the image and create it again, letting the install finish."
        case .incompatibleOverlay(let id, let underlying):
            return "The overlay of state \(id) is incompatible with the base image (\(underlying)). Reset the state to fix."
        case .clampingFailed(let message):
            return message
        }
    }
}

/// Builds a validated `VZVirtualMachineConfiguration` from an image (OS) and a
/// state (RAM/CPU/storage allocation + identity), mirroring Apple's
/// `sharedBaseImageSampleApp`: a read-only base image plus a per-state ASIF
/// overlay layer stacked with DiskImageKit.
@MainActor
enum VMConfigurationBuilder {

    /// The virtiofs tag and named-share key used for the stable Exchange
    /// directory mounted into every VM. The guest sees the Exchange root at
    /// `/Volumes/<tag>/<name>` (e.g. `/Volumes/vmex/Exchange`).
    static let exchangeShareTag = "vmex"
    static let exchangeShareName = "Exchange"

    static func build(image: VMImageEntity,
                      state: VMStateEntity,
                      store: LibraryStore,
                      helperDiskAttachment: VZStorageDeviceAttachment? = nil) async throws -> VZVirtualMachineConfiguration {
        let exchangeURL = store.exchangeDirectory()

        // Platform: hardware model comes from the image; machine identity is per state.
        guard let hardwareModelData = image.hardwareModelData,
              let hardwareModel = VZMacHardwareModel(dataRepresentation: hardwareModelData) else {
            throw VMConfigurationError.missingHardwareModel(image.id)
        }
        guard let machineIdentifier = VZMacMachineIdentifier(
            dataRepresentation: state.machineIdentifierData) else {
            throw VMConfigurationError.machineIdentifierCorrupt(state.id)
        }

        let auxiliaryStorage = try makeAuxiliaryStorage(image: image, state: state,
                                                        hardwareModel: hardwareModel,
                                                        store: store)
        let macPlatform = VZMacPlatformConfiguration()
        macPlatform.hardwareModel = hardwareModel
        macPlatform.machineIdentifier = machineIdentifier
        macPlatform.auxiliaryStorage = auxiliaryStorage

        let configuration = VZVirtualMachineConfiguration()
        configuration.platform = macPlatform
        configuration.bootLoader = VZMacOSBootLoader()

        let (cpuCount, memorySize) = try clampResources(cpuCount: state.cpuCount,
                                                        memorySizeBytes: state.memorySizeBytes)
        configuration.cpuCount = cpuCount
        configuration.memorySize = memorySize

        // Storage: stacked base image (read-only) + per-state overlay (writable),
        // then any extra disks from the state's storage allocation.
        let bootDisk = try await makeBootDiskAttachment(image: image, state: state, store: store)
        var storageDevices: [VZStorageDeviceConfiguration] = [
            VZVirtioBlockDeviceConfiguration(attachment: bootDisk)
        ]
        for disk in state.extraDisks {
            let diskURL = store.stateDirectory(state.id).appendingPathComponent(disk.fileName)
            let attachment = try VZDiskImageStorageDeviceAttachment(url: diskURL,
                                                                    readOnly: disk.readOnly)
            storageDevices.append(VZVirtioBlockDeviceConfiguration(attachment: attachment))
        }
        // A helper VM receives another state's boot disk as a USB mass
        // storage device: an external disk is not a firmware boot candidate
        // (a second internal virtio disk wedges the boot on a black screen)
        // and tolerates the raw writes the resize surgery needs.
        if let helperDiskAttachment {
            let xhci = VZXHCIControllerConfiguration()
            xhci.usbDevices = [VZUSBMassStorageDeviceConfiguration(
                attachment: helperDiskAttachment)]
            configuration.usbControllers = [xhci]
        }
        configuration.storageDevices = storageDevices

        // Graphics are configured whenever the VM runs, independent of viewers.
        let graphics = VZMacGraphicsDeviceConfiguration()
        graphics.displays = [
            VZMacGraphicsDisplayConfiguration(widthInPixels: 1920,
                                              heightInPixels: 1200,
                                              pixelsPerInch: 110)
        ]
        configuration.graphicsDevices = [graphics]

        configuration.networkDevices = [makeNetworkDevice(state: state)]
        configuration.directorySharingDevices = [makeDirectorySharingDevice(exchangeURL: exchangeURL)]

        configuration.keyboards = [VZMacKeyboardConfiguration()]
        configuration.pointingDevices = [VZMacTrackpadConfiguration()]
        configuration.audioDevices = [makeAudioDevice()]

        try configuration.validate()
        try configuration.validateSaveRestoreSupport()
        return configuration
    }

    /// Configuration for the one-shot installer VM that turns a blank base
    /// disk into a bootable macOS image (see VZMacOSInstaller).
    static func buildInstallConfiguration(hardwareModel: VZMacHardwareModel,
                                          machineIdentifier: VZMacMachineIdentifier,
                                          auxiliaryStorage: VZMacAuxiliaryStorage,
                                          bootDiskURL: URL,
                                          cpuCount: Int,
                                          memorySizeBytes: UInt64) throws -> VZVirtualMachineConfiguration {
        let macPlatform = VZMacPlatformConfiguration()
        macPlatform.hardwareModel = hardwareModel
        macPlatform.machineIdentifier = machineIdentifier
        macPlatform.auxiliaryStorage = auxiliaryStorage

        let configuration = VZVirtualMachineConfiguration()
        configuration.platform = macPlatform
        configuration.bootLoader = VZMacOSBootLoader()
        configuration.cpuCount = cpuCount
        configuration.memorySize = memorySizeBytes

        let attachment = try VZDiskImageStorageDeviceAttachment(url: bootDiskURL, readOnly: false)
        configuration.storageDevices = [VZVirtioBlockDeviceConfiguration(attachment: attachment)]

        let graphics = VZMacGraphicsDeviceConfiguration()
        graphics.displays = [
            VZMacGraphicsDisplayConfiguration(widthInPixels: 1920,
                                              heightInPixels: 1200,
                                              pixelsPerInch: 110)
        ]
        configuration.graphicsDevices = [graphics]

        let network = VZVirtioNetworkDeviceConfiguration()
        network.attachment = VZNATNetworkDeviceAttachment()
        configuration.networkDevices = [network]

        configuration.keyboards = [VZMacKeyboardConfiguration()]
        configuration.pointingDevices = [VZMacTrackpadConfiguration()]

        try configuration.validate()
        return configuration
    }

    // MARK: - Pieces

    /// Each state owns a copy of the image's auxiliary storage (NVRAM/boot
    /// configuration), per Apple's sample; created on demand, never
    /// regenerated afterwards. Images without a template (imported disks) get
    /// freshly initialized auxiliary storage.
    private static func makeAuxiliaryStorage(image: VMImageEntity,
                                             state: VMStateEntity,
                                             hardwareModel: VZMacHardwareModel,
                                             store: LibraryStore) throws -> VZMacAuxiliaryStorage {
        let url = store.stateDirectory(state.id).appendingPathComponent("AuxiliaryStorage.img")
        if FileManager.default.fileExists(atPath: url.path) {
            return VZMacAuxiliaryStorage(contentsOf: url)
        }
        let templateURL = store.imageDirectory(image.id)
            .appendingPathComponent("AuxiliaryStorage.img")
        if FileManager.default.fileExists(atPath: templateURL.path) {
            try FileManager.default.copyItem(at: templateURL, to: url)
            return VZMacAuxiliaryStorage(contentsOf: url)
        }
        let storage = try VZMacAuxiliaryStorage(creatingStorageAt: url,
                                                hardwareModel: hardwareModel,
                                                options: [])
        return storage
    }

    /// Boots from `base image (read-only) + per-state overlay (writable)`.
    /// The overlay is created on first start by DiskImageKit; existing overlays
    /// are re-opened so the environment keeps its changes across restarts.
    /// On macOS 26 (no DiskImageKit) the per-state overlay is instead a
    /// copy-on-write clone of the base disk attached read-write — the same
    /// never-write-the-base architecture, with the clone byte-identical to
    /// its RAW base image.
    /// Builds the state's stacked boot disk attachment (base + overlay).
    /// Used for the state's own boot and, via a helper VM, for attaching
    /// another state's boot disk as a secondary device.
    static func makeBootDiskAttachment(image: VMImageEntity,
                                               state: VMStateEntity,
                                               store: LibraryStore) async throws -> VZDiskImageStorageDeviceAttachment {
        let baseDiskURL = try store.imageDiskURL(image.id)
        let overlayURL = store.stateDirectory(state.id).appendingPathComponent("overlay.asif")
        let baseStorageSizeBytes = state.baseStorageSizeBytes
        let stateID = state.id
        let attachment: VZDiskImageStorageDeviceAttachment = try await Task.detached(priority: .userInitiated) {
            try makeBootDiskContents(baseDiskURL: baseDiskURL,
                                     overlayURL: overlayURL,
                                     baseStorageSizeBytes: baseStorageSizeBytes,
                                     stateID: stateID)
        }.value
        return attachment
    }

    /// The store-free core of the boot disk attachment: validates the base
    /// disk, applies the state's base storage size to the overlay (grow-only),
    /// and attaches. Extracted so tests can drive every overlay flavor
    /// without a library.
    nonisolated static func makeBootDiskContents(baseDiskURL: URL,
                                                 overlayURL: URL,
                                                 baseStorageSizeBytes: Int64?,
                                                 stateID: UUID) throws -> VZDiskImageStorageDeviceAttachment {
        guard FileManager.default.fileExists(atPath: baseDiskURL.path) else {
            throw VMConfigurationError.baseDiskMissing(baseDiskURL.path)
        }
        // A truncate-created, never-installed base disk has no allocated
        // blocks. VZ boots such a disk without error, producing a VM that
        // runs forever with a black screen; fail fast instead.
        let allocatedBytes = (try? baseDiskURL
            .resourceValues(forKeys: [.fileAllocatedSizeKey])
            .fileAllocatedSize) ?? 0
        guard allocatedBytes > 1_048_576 else {
            throw VMConfigurationError.blankBaseDisk(baseDiskURL.path)
        }
        let baseSize = try logicalFileSize(baseDiskURL)
        let requested = UInt64(max(0, baseStorageSizeBytes ?? 0))
        let targetSize = max(baseSize, requested)
        #if canImport(DiskImageKit)
        if #available(macOS 27.0, *) {
            return try makeBootDiskAttachmentOnHost27(baseDiskURL: baseDiskURL,
                                                      overlayURL: overlayURL,
                                                      targetSizeBytes: targetSize,
                                                      stateID: stateID)
        }
        #endif
        try materializeOverlayClone(baseDiskURL: baseDiskURL, overlayURL: overlayURL)
        try extendRawImageIfSmaller(overlayURL, toBytes: targetSize)
        try validateRawOverlayPair(baseDiskURL: baseDiskURL,
                                   overlayURL: overlayURL,
                                   stateID: stateID)
        return try VZDiskImageStorageDeviceAttachment(url: overlayURL, readOnly: false)
    }

    /// The macOS 27+ attachment: DiskImageKit stacks the overlay on the
    /// read-only base. An overlay without the "shdw" magic is a RAW clone
    /// written by a macOS 26 host (states survive a host upgrade to 27):
    /// it is a complete standalone disk that DiskImageKit cannot stack
    /// ("cannot add a layer without layer UUID"), so it is attached directly
    /// read-write instead — same content, same file, no migration needed.
    /// `targetSizeBytes` grows the overlay when the stack is smaller: the
    /// topmost layer determines the stack's size, and `truncate(blockCount:)`
    /// extends exactly that layer.
    #if canImport(DiskImageKit)
    @available(macOS 27.0, *)
    nonisolated static func makeBootDiskAttachmentOnHost27(baseDiskURL: URL,
                                                           overlayURL: URL,
                                                           targetSizeBytes: UInt64,
                                                           stateID: UUID) throws -> VZDiskImageStorageDeviceAttachment {
        let baseImage = try DiskImage(opening: .open(url: baseDiskURL, mode: .readOnly))
        if FileManager.default.fileExists(atPath: overlayURL.path) {
            if startsWithShadowMagic(overlayURL) {
                let overlayImage = try DiskImage(opening: .open(url: overlayURL))
                guard overlayImage.layerUUID != nil else {
                    throw VMConfigurationError.incompatibleOverlay(
                        stateID,
                        underlying: "the overlay is a full ASIF disk, not a writable layer")
                }
                let stacked = try baseImage.appending(overlayImage)
                try growStackedImage(stacked, toBytes: targetSizeBytes)
                return try VZDiskImageStorageDeviceAttachment(diskImage: stacked)
            }
            try extendRawImageIfSmaller(overlayURL, toBytes: targetSizeBytes)
            return try VZDiskImageStorageDeviceAttachment(url: overlayURL, readOnly: false)
        }
        let stacked = try baseImage.appending(.asifLayer(url: overlayURL, type: .overlay))
        try growStackedImage(stacked, toBytes: targetSizeBytes)
        return try VZDiskImageStorageDeviceAttachment(diskImage: stacked)
    }

    /// Extends a stacked image's top layer when the stack is smaller than the
    /// target. Truncating below the current size is never done — the guest's
    /// filesystem lives at the far end of the disk.
    @available(macOS 27.0, *)
    nonisolated private static func growStackedImage(_ stacked: any StackedImage,
                                                     toBytes targetSize: UInt64) throws {
        guard UInt64(stacked.size) < targetSize else { return }
        let blockSize = stacked.blockSize.rawValue
        let blockCount = (Int(targetSize) + blockSize - 1) / blockSize
        try stacked.truncate(blockCount: blockCount)
    }
    #endif

    /// Grows a RAW overlay file in place when it is smaller than the target;
    /// the extension is unallocated until the guest writes there. Never
    /// truncates existing content.
    nonisolated private static func extendRawImageIfSmaller(_ url: URL,
                                                            toBytes targetSize: UInt64) throws {
        guard try logicalFileSize(url) < targetSize else { return }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.truncate(atOffset: targetSize)
    }

    /// The RAW attachment can only mount RAW images: ASIF/DiskImageKit files
    /// carry a "shdw" header that VZ would expose to the guest as block 0 of
    /// the disk. The clone fallback therefore rejects a "shdw" base or
    /// overlay — a base in that format can never boot on this path, and an
    /// overlay with it was written by a DiskImageKit build — plus an overlay
    /// smaller than the base, which means it does not belong to this image.
    /// A grown overlay is legitimate: base storage can be resized up.
    nonisolated static func validateRawOverlayPair(baseDiskURL: URL,
                                                   overlayURL: URL,
                                                   stateID: UUID) throws {
        if startsWithShadowMagic(baseDiskURL) || startsWithShadowMagic(overlayURL) {
            throw VMConfigurationError.incompatibleOverlay(
                stateID,
                underlying: "the boot disk is in ASIF/DiskImageKit format, which "
                    + "only macOS 27 or newer can attach")
        }
        let overlaySize = try logicalFileSize(overlayURL)
        let baseSize = try logicalFileSize(baseDiskURL)
        guard overlaySize >= baseSize else {
            throw VMConfigurationError.incompatibleOverlay(
                stateID,
                underlying: "the overlay size \(overlaySize) is smaller than the "
                    + "base image size \(baseSize); reset the state")
        }
    }

    nonisolated private static func startsWithShadowMagic(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let header = try? handle.read(upToCount: 4) else { return false }
        return header == Data("shdw".utf8)
    }

    nonisolated private static func logicalFileSize(_ url: URL) throws -> UInt64 {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return attributes[.size] as? UInt64 ?? 0
    }

    /// macOS 26 boot-disk fallback: materializes the state's writable disk as
    /// an APFS copy-on-write clone of the base image when it does not exist
    /// yet. Existing overlays are never touched, so a state keeps its changes
    /// across restarts and stays compatible with the DiskImageKit layout.
    nonisolated static func materializeOverlayClone(baseDiskURL: URL,
                                                    overlayURL: URL) throws {
        guard !FileManager.default.fileExists(atPath: overlayURL.path) else { return }
        try FileManager.default.copyItem(at: baseDiskURL, to: overlayURL)
    }

    private static func clampResources(cpuCount: Int,
                                       memorySizeBytes: UInt64) throws -> (Int, UInt64) {
        guard cpuCount >= 1 else {
            throw VMConfigurationError.clampingFailed("CPU count must be at least 1.")
        }
        // macOS guests require at least 2 vCPUs and memory in 1 MiB granularity
        // with a 4 GiB floor in practice. Use saturating arithmetic: extreme
        // input values must not trap.
        let clampedCPU = max(2, cpuCount % 2 == 0 ? cpuCount : cpuCount + 1)
        let minimumMemory = UInt64(4) * 1_073_741_824
        let roundedMemory: UInt64
        if memorySizeBytes > UInt64.max - 1_048_575 {
            roundedMemory = UInt64.max
        } else {
            roundedMemory = ((memorySizeBytes + 1_048_575) / 1_048_576) * 1_048_576
        }
        let clampedMemory = max(minimumMemory, roundedMemory)
        return (clampedCPU, clampedMemory)
    }

    /// Deterministic, locally administered MAC derived from the machine
    /// identifier so a state keeps its DHCP lease across restarts. The 3-byte
    /// XOR-fold makes collisions unlikely for realistic library sizes but does
    /// not guarantee uniqueness across arbitrarily many states.
    static func guestMACAddressString(for state: VMStateEntity) -> String {
        let data = state.machineIdentifierData
        var bytes = [UInt8](repeating: 0, count: 3)
        for (index, byte) in data.enumerated() {
            bytes[index % 3] ^= byte
        }
        return String(format: "d6:a7:58:%02x:%02x:%02x", bytes[0], bytes[1], bytes[2])
    }

    private static func makeNetworkDevice(state: VMStateEntity) -> VZVirtioNetworkDeviceConfiguration {
        let device = VZVirtioNetworkDeviceConfiguration()
        device.macAddress = VZMACAddress(string: guestMACAddressString(for: state))
            ?? VZMACAddress(string: "d6:a7:58:01:01:01")!
        device.attachment = VZNATNetworkDeviceAttachment()
        return device
    }

    /// One stable shared directory (the Exchange root) is mounted into every
    /// VM; projects attach/detach by symlink inside it, without restarts.
    private static func makeDirectorySharingDevice(exchangeURL: URL) -> VZVirtioFileSystemDeviceConfiguration {
        let share = VZMultipleDirectoryShare(directories: [
            exchangeShareName: VZSharedDirectory(url: exchangeURL, readOnly: false),
        ])
        let configuration = VZVirtioFileSystemDeviceConfiguration(tag: exchangeShareTag)
        configuration.share = share
        return configuration
    }

    private static func makeAudioDevice() -> VZVirtioSoundDeviceConfiguration {
        let audio = VZVirtioSoundDeviceConfiguration()
        audio.streams = [
            VZVirtioSoundDeviceOutputStreamConfiguration(),
            VZVirtioSoundDeviceInputStreamConfiguration(),
        ]
        return audio
    }
}
