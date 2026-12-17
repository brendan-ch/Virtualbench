import Combine
import Foundation
import Virtualization

/// Owns the catalog (images + states) and the on-disk artifacts backing them.
/// All mutations go through this store so the catalog and the file system stay
/// consistent. `baseDirectory` is injectable for tests.
@MainActor
final class LibraryStore: ObservableObject {
    static var defaultBaseDirectory: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return support.appendingPathComponent("VirtualizationMCP", isDirectory: true)
    }

    let baseDirectory: URL
    let guestCredentials: GuestCredentialsStore

    @Published private(set) var library: LibraryEntity {
        didSet { persist() }
    }

    /// Status of a running macOS restore-image install, for the UI.
    struct InstallStatus: Equatable {
        var imageID: UUID?
        var imageName: String
        var fractionCompleted: Double
        var stage: String
        /// True while a restore image is being downloaded (fractionCompleted
        /// is only meaningful once the remote size is known).
        var isDownload: Bool = false
    }

    @Published private(set) var activeInstall: InstallStatus?

    /// The image currently being produced by a restore-image install; catalog
    /// mutations that would conflict with the installer are rejected.
    var installingImageID: UUID? { activeInstall?.imageID }

    #if DEBUG
    /// Preview-only hook so #Preview blocks can stage install states.
    func setActiveInstallForPreview(_ status: InstallStatus?) {
        activeInstall = status
    }
    #endif

    /// Reports whether a state currently has a running VM. Wired to the VM
    /// manager; defaults to "never running" so the store is testable in isolation.
    var isStateRunning: (UUID) -> Bool = { _ in false }

    private var imagesDirectory: URL { baseDirectory.appendingPathComponent("Images", isDirectory: true) }
    private var statesDirectory: URL { baseDirectory.appendingPathComponent("States", isDirectory: true) }

    /// The stable shared root mounted into every VM (virtiofs tag "vmex").
    /// Projects attach/detach via symlinks inside it; uploaded projects are
    /// materialized under Uploads/.
    func exchangeDirectory() -> URL {
        let url = baseDirectory.appendingPathComponent("Exchange", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(
            at: url.appendingPathComponent("Uploads", isDirectory: true),
            withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(
            at: url.appendingPathComponent("Projects", isDirectory: true),
            withIntermediateDirectories: true)
        return url
    }

    init(baseDirectory: URL) {
        self.baseDirectory = baseDirectory
        self.guestCredentials = GuestCredentialsStore(baseDirectory: baseDirectory)
        var loaded = try? Self.loadLibrary(from: baseDirectory)
        if loaded == nil {
            let libraryURL = baseDirectory.appendingPathComponent("library.json")
            if FileManager.default.fileExists(atPath: libraryURL.path) {
                let backup = baseDirectory.appendingPathComponent(
                    "library.corrupt-\(UUID().uuidString).json")
                try? FileManager.default.moveItem(at: libraryURL, to: backup)
                EventLogService.shared.log("Library",
                                    "Corrupt library.json moved to "
                                        + "\(backup.lastPathComponent); starting with an empty catalog",
                                    level: .error)
            }
            loaded = LibraryEntity()
        }
        library = loaded!
        for index in library.states.indices where library.states[index].activeSessionID != nil {
            library.states[index].activeSessionID = nil
        }
    }

    /// A corrupt catalog file must never be silently overwritten: it is moved
    /// aside during init (see init) so it can be inspected or repaired.

    /// Session leases must not survive app relaunches: a crashed session would
    /// otherwise lock its state forever. Cold start means nothing is running,
    /// so every recorded lease is stale; init clears them inline.
    func clearStaleSessionLeases() {
        for index in library.states.indices where library.states[index].activeSessionID != nil {
            library.states[index].activeSessionID = nil
        }
    }

    // MARK: - Paths

    func imageDirectory(_ imageID: UUID) -> URL {
        imagesDirectory.appendingPathComponent(imageID.uuidString, isDirectory: true)
    }

    func imageDiskURL(_ imageID: UUID) throws -> URL {
        guard let image = library.images.first(where: { $0.id == imageID }) else {
            throw LibraryError.imageNotFound(imageID)
        }
        return imageDirectory(imageID).appendingPathComponent(image.diskFileName)
    }

    func stateDirectory(_ stateID: UUID) -> URL {
        statesDirectory.appendingPathComponent(stateID.uuidString, isDirectory: true)
    }

    // MARK: - Images

    /// Creates a VM image by installing macOS from a local restore image
    /// (`.ipsw`) onto a freshly created blank base disk. The image is
    /// registered in the catalog before installation starts; on failure the
    /// artifacts are removed and the image is dropped from the catalog.
    func createImageFromRestoreImage(name: String,
                                     notes: String = "",
                                     restoreImageURL: URL,
                                     diskSizeBytes: Int64) async throws -> VMImageEntity {
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty else { throw LibraryError.invalidName }
        guard activeInstall == nil else {
            throw LibraryError.io("Another macOS install is already running.")
        }

        activeInstall = InstallStatus(imageID: nil, imageName: cleanName,
                                      fractionCompleted: 0,
                                      stage: "Loading restore image…")
        var createdImage: VMImageEntity?
        do {
            let restoreImage = try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<VZMacOSRestoreImage, Error>) in
                VZMacOSRestoreImage.load(from: restoreImageURL) { result in
                    switch result {
                    case .success(let image): continuation.resume(returning: image)
                    case .failure(let error): continuation.resume(throwing: error)
                    }
                }
            }
            guard let requirements = restoreImage.mostFeaturefulSupportedConfiguration else {
                throw LibraryError.io("The restore image is not supported on this host.")
            }
            let hardwareModel = requirements.hardwareModel
            let version = restoreImage.operatingSystemVersion
            let versionString = "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"

            let image = VMImageEntity(name: cleanName,
                                notes: notes,
                                diskFileName: "disk.img",
                                hardwareModelData: hardwareModel.dataRepresentation,
                                macOSVersion: versionString)
            createdImage = image
            activeInstall?.imageID = image.id

            let directory = imageDirectory(image.id)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

            activeInstall?.stage = "Creating blank base disk…"
            let diskURL = directory.appendingPathComponent(image.diskFileName)
            try Self.createRawDiskImage(at: diskURL, sizeBytes: diskSizeBytes)
            try hardwareModel.dataRepresentation.write(
                to: directory.appendingPathComponent("HardwareModel.data"))

            let auxiliaryStorage = try VZMacAuxiliaryStorage(
                creatingStorageAt: directory.appendingPathComponent("AuxiliaryStorage.img"),
                hardwareModel: hardwareModel,
                options: [])
            let machineIdentifier = VZMacMachineIdentifier()

            library.images.append(image)

            activeInstall?.stage = "Installing macOS…"
            let configuration = try VMConfigurationBuilder.buildInstallConfiguration(
                hardwareModel: hardwareModel,
                machineIdentifier: machineIdentifier,
                auxiliaryStorage: auxiliaryStorage,
                bootDiskURL: diskURL,
                cpuCount: requirements.minimumSupportedCPUCount,
                memorySizeBytes: requirements.minimumSupportedMemorySize)
            let machine = VZVirtualMachine(configuration: configuration)
            let installer = VZMacOSInstaller(virtualMachine: machine,
                                             restoringFromImageAt: restoreImageURL)
            // VZMacOSInstaller.install() asserts the main queue internally; an
            // `async let` child task runs it on the cooperative pool and crashes
            // the process. An unstructured task inherits this MainActor context.
            let installTask = Task { try await installer.install() }
            while !installer.progress.isFinished && !installer.progress.isCancelled {
                activeInstall?.fractionCompleted = installer.progress.fractionCompleted
                try await Task.sleep(for: .milliseconds(300))
            }
            try await installTask.value

            activeInstall = nil
            writeImageMetadata(image)
            return image
        } catch {
            if let image = createdImage {
                library.images.removeAll { $0.id == image.id }
                try? FileManager.default.removeItem(at: imageDirectory(image.id))
            }
            activeInstall = nil
            throw error
        }
    }

    /// Downloads the latest macOS restore image supported by this host into
    /// the library and returns the local file URL for `createImageFromRestoreImage`.
    /// Progress is reported through `activeInstall`; cancelling the enclosing
    /// Task aborts the download and cleans up.
    func downloadLatestRestoreImage() async throws -> URL {
        guard activeInstall == nil else {
            throw LibraryError.io("Another macOS download or install is already running.")
        }
        activeInstall = InstallStatus(imageName: "Latest macOS", fractionCompleted: -1,
                                      stage: "Fetching restore image catalog…", isDownload: true)
        do {
            let restoreImage = try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<VZMacOSRestoreImage, Error>) in
                VZMacOSRestoreImage.fetchLatestSupported { result in
                    switch result {
                    case .success(let image): continuation.resume(returning: image)
                    case .failure(let error): continuation.resume(throwing: error)
                    }
                }
            }
            guard restoreImage.mostFeaturefulSupportedConfiguration != nil else {
                throw LibraryError.io("The latest restore image is not supported on this host.")
            }
            let version = restoreImage.operatingSystemVersion
            let versionString = "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"

            activeInstall?.imageName = "macOS \(versionString)"
            activeInstall?.stage = "Downloading restore image (\(versionString))…"
            let directory = baseDirectory.appendingPathComponent("Restore Images", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let destination = directory
                .appendingPathComponent("macOS-\(versionString)-\(restoreImage.buildVersion).ipsw")

            if FileManager.default.fileExists(atPath: destination.path) {
                activeInstall = nil
                return destination
            }

            let location = try await Self.downloadFile(from: restoreImage.url) {
                [weak self] written, expected in
                guard let self, expected > 0 else { return }
                self.activeInstall?.fractionCompleted = Double(written) / Double(expected)
            }
            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
            }
            try FileManager.default.moveItem(at: location, to: destination)
            activeInstall = nil
            return destination
        } catch {
            activeInstall = nil
            throw error
        }
    }

    /// Performs a URLSession download with progress reporting; cancelling the
    /// surrounding Task cancels the underlying download task.
    private static func downloadFile(
        from url: URL,
        onProgress: @escaping @MainActor @Sendable (Int64, Int64) -> Void
    ) async throws -> URL {
        let delegate = RestoreImageDownloadDelegate(onProgress: onProgress)
        let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let task = session.downloadTask(with: url)
        task.resume()
        return try await withTaskCancellationHandler(operation: {
            try await delegate.completion()
        }, onCancel: {
            task.cancel()
        })
    }

    /// Bridges a URLSession download task into async/await: forwards progress
    /// to a MainActor callback and yields the (moved) temporary file URL on
    /// completion. All state is guarded by `lock` because the delegate methods
    /// run on the session's queue. Progress forwards are throttled to UI
    /// cadence: Apple's CDN fires `didWriteData` hundreds of times per second,
    /// and each forward becomes a MainActor task plus a `@Published` mutation,
    /// which floods the UI for the whole multi-gigabyte download otherwise.
    final class RestoreImageDownloadDelegate: NSObject, URLSessionDownloadDelegate,
                                                       @unchecked Sendable {
        nonisolated private let onProgress: @MainActor @Sendable (Int64, Int64) -> Void
        nonisolated private let lock = NSLock()
        nonisolated(unsafe) private var downloadedFile: URL?
        nonisolated(unsafe) private var result: Result<URL, Error>?
        nonisolated(unsafe) private var continuation: CheckedContinuation<URL, Error>?
        nonisolated(unsafe) private var lastProgressForwardNs: UInt64 = 0
        nonisolated private static let minimumProgressIntervalNs: UInt64 = 50_000_000

        nonisolated init(onProgress: @escaping @MainActor @Sendable (Int64, Int64) -> Void) {
            self.onProgress = onProgress
        }

        nonisolated func completion() async throws -> URL {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                defer { lock.unlock() }
                if let result {
                    continuation.resume(with: result)
                } else {
                    self.continuation = continuation
                }
            }
        }

        nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                                    didWriteData bytesWritten: Int64,
                                    totalBytesWritten: Int64,
                                    totalBytesExpectedToWrite: Int64) {
            lock.lock()
            let nowNs = DispatchTime.now().uptimeNanoseconds
            let forward = nowNs >= lastProgressForwardNs &+ Self.minimumProgressIntervalNs
            if forward { lastProgressForwardNs = nowNs }
            lock.unlock()
            guard forward else { return }
            let progress = onProgress
            Task { @MainActor in
                progress(totalBytesWritten, totalBytesExpectedToWrite)
            }
        }

        nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                                    didFinishDownloadingTo location: URL) {
            // The temporary file is deleted when this method returns; move it
            // to a stable location first.
            let stable = FileManager.default.temporaryDirectory
                .appendingPathComponent("restore-image-\(UUID().uuidString).ipsw")
            try? FileManager.default.moveItem(at: location, to: stable)
            lock.lock()
            downloadedFile = stable
            lock.unlock()
        }

        nonisolated func urlSession(_ session: URLSession, task: URLSessionTask,
                                    didCompleteWithError error: Error?) {
            let outcome: Result<URL, Error>
            if let error {
                lock.lock()
                let file = downloadedFile
                lock.unlock()
                if let file { try? FileManager.default.removeItem(at: file) }
                outcome = .failure(error)
            } else {
                lock.lock()
                let file = downloadedFile
                lock.unlock()
                if let file {
                    outcome = .success(file)
                } else {
                    outcome = .failure(URLError(.badServerResponse))
                }
            }
            lock.lock()
            result = outcome
            let continuation = self.continuation
            self.continuation = nil
            lock.unlock()
            if let continuation {
                continuation.resume(with: outcome)
            }
        }
    }

    /// Creates a VM image by importing an existing disk image file. The file is
    /// moved into the library (instant on the same volume).
    func createImage(name: String, notes: String = "", diskSourceURL: URL) throws -> VMImageEntity {
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty else { throw LibraryError.invalidName }

        var isDirectory = ObjCBool(false)
        guard FileManager.default.fileExists(atPath: diskSourceURL.path, isDirectory: &isDirectory),
              !isDirectory.boolValue else {
            throw LibraryError.io("Disk image not found at \(diskSourceURL.path).")
        }

        let image = VMImageEntity(name: cleanName, notes: notes,
                            diskFileName: diskSourceURL.lastPathComponent)
        let directory = imageDirectory(image.id)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        do {
            try FileManager.default.moveItem(at: diskSourceURL,
                                             to: directory.appendingPathComponent(image.diskFileName))
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw LibraryError.io("Could not import disk image: \(error.localizedDescription)")
        }

        library.images.append(image)
        writeImageMetadata(image)
        return image
    }

    func renameImage(_ imageID: UUID, to name: String) throws {
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty else { throw LibraryError.invalidName }
        guard let index = library.images.firstIndex(where: { $0.id == imageID }) else {
            throw LibraryError.imageNotFound(imageID)
        }
        library.images[index].name = cleanName
        writeImageMetadata(library.images[index])
    }

    func updateImage(_ imageID: UUID, notes: String) throws {
        guard let index = library.images.firstIndex(where: { $0.id == imageID }) else {
            throw LibraryError.imageNotFound(imageID)
        }
        library.images[index].notes = notes
        writeImageMetadata(library.images[index])
    }

    /// Deletes an image and its artifacts. Refuses while states reference it
    /// or while the image is being created by a running install.
    func deleteImage(_ imageID: UUID) throws {
        guard imageID != installingImageID else {
            throw LibraryError.io("This image is being created by a running macOS install.")
        }
        let referencingStates = library.states.filter { $0.imageID == imageID }
        guard referencingStates.isEmpty else {
            throw LibraryError.imageInUse(imageID, stateCount: referencingStates.count)
        }
        guard let index = library.images.firstIndex(where: { $0.id == imageID }) else {
            throw LibraryError.imageNotFound(imageID)
        }
        library.images.remove(at: index)
        try FileManager.default.removeItem(at: imageDirectory(imageID))
    }

    // MARK: - States

    /// Creates a state derived from an image with its own RAM/CPU allocation and
    /// machine identity. The writable overlay is created lazily on first start.
    func createState(fromImage imageID: UUID,
                     name: String,
                     notes: String = "",
                     cpuCount: Int,
                     memorySizeBytes: UInt64) throws -> VMStateEntity {
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty else { throw LibraryError.invalidName }
        guard library.images.contains(where: { $0.id == imageID }) else {
            throw LibraryError.imageNotFound(imageID)
        }
        guard imageID != installingImageID else {
            throw LibraryError.io("This image is being created by a running macOS install.")
        }

        let identifier = VZMacMachineIdentifier()
        let state = VMStateEntity(name: cleanName,
                            notes: notes,
                            imageID: imageID,
                            cpuCount: cpuCount,
                            memorySizeBytes: memorySizeBytes,
                            machineIdentifierData: identifier.dataRepresentation)
        let directory = stateDirectory(state.id)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        do {
            try identifier.dataRepresentation.write(
                to: directory.appendingPathComponent("MachineIdentifier.data"))
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw LibraryError.io("Could not write machine identifier: \(error.localizedDescription)")
        }

        library.states.append(state)
        return state
    }

    func renameState(_ stateID: UUID, to name: String) throws {
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty else { throw LibraryError.invalidName }
        guard let index = library.states.firstIndex(where: { $0.id == stateID }) else {
            throw LibraryError.stateNotFound(stateID)
        }
        library.states[index].name = cleanName
    }

    func updateState(_ stateID: UUID, notes: String) throws {
        guard let index = library.states.firstIndex(where: { $0.id == stateID }) else {
            throw LibraryError.stateNotFound(stateID)
        }
        library.states[index].notes = notes
    }

    /// Updates RAM/CPU/storage allocation. Only allowed while the state's VM is
    /// stopped; discards any saved machine state because a restore is only valid
    /// for the configuration that saved it. `baseStorageSizeBytes` (nil =
    /// inherit the base image's disk size) is grow-only: the boot disk is never
    /// resized below the base image or below the overlay's current size, since
    /// shrinking would cut off the guest's filesystem.
    func configureState(_ stateID: UUID,
                        cpuCount: Int,
                        memorySizeBytes: UInt64,
                        extraDisks: [ExtraDiskEntity],
                        baseStorageSizeBytes: Int64?) throws {
        guard let index = library.states.firstIndex(where: { $0.id == stateID }) else {
            throw LibraryError.stateNotFound(stateID)
        }
        guard !isStateRunning(stateID) else { throw LibraryError.stateRunning(stateID) }
        guard cpuCount >= 1, memorySizeBytes > 0 else {
            throw LibraryError.io("CPU count must be >= 1 and memory must be positive.")
        }
        if let requested = baseStorageSizeBytes {
            let bounds = try baseStorageBounds(for: stateID)
            guard requested >= bounds.minimumBytes else {
                throw LibraryError.io("Base storage cannot be smaller than "
                                      + "\(Self.gigabyteLabel(bounds.minimumBytes)); the disk "
                                      + "cannot be shrunk.")
            }
            library.states[index].baseStorageSizeBytes = requested
        } else {
            library.states[index].baseStorageSizeBytes = nil
        }
        library.states[index].cpuCount = cpuCount
        library.states[index].memorySizeBytes = memorySizeBytes
        library.states[index].extraDisks = extraDisks
        discardSavedMachineState(stateID: stateID)
    }

    struct BaseStorageBounds {
        /// The capacity the state has now or materializes with on the next start.
        var currentBytes: Int64
        /// The smallest capacity the state can be resized to: never below the
        /// base image, and never below what the overlay already occupies.
        var minimumBytes: Int64
    }

    /// The boot disk capacity bounds of a state, computed from the base image
    /// and the on-disk overlay. nil when the state or its image is missing.
    func baseStorageBounds(for stateID: UUID) throws -> BaseStorageBounds {
        guard let state = state(withID: stateID) else {
            throw LibraryError.stateNotFound(stateID)
        }
        let baseDiskURL = try imageDiskURL(state.imageID)
        let baseSize = try Self.logicalFileSize(baseDiskURL)
        let overlayURL = stateDirectory(stateID).appendingPathComponent("overlay.asif")
        let overlaySize = FileManager.default.fileExists(atPath: overlayURL.path)
            ? try Self.logicalFileSize(overlayURL) : 0
        let current = max(Int64(baseSize), state.baseStorageSizeBytes ?? 0)
        return BaseStorageBounds(currentBytes: current,
                                 minimumBytes: max(Int64(baseSize), Int64(overlaySize)))
    }

    private static func logicalFileSize(_ url: URL) throws -> Int64 {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return attributes[.size] as? Int64 ?? 0
    }

    private static func gigabyteLabel(_ bytes: Int64) -> String {
        String(format: "%.1f GiB", Double(bytes) / 1_073_741_824)
    }

    /// Adds an extra disk to a state's storage allocation and creates its file
    /// (RAW format, sized via truncate).
    func addExtraDisk(_ stateID: UUID, sizeBytes: Int64, readOnly: Bool = false) throws -> ExtraDiskEntity {
        guard sizeBytes > 0 else {
            throw LibraryError.io("Disk size must be positive.")
        }
        guard let index = library.states.firstIndex(where: { $0.id == stateID }) else {
            throw LibraryError.stateNotFound(stateID)
        }
        guard !isStateRunning(stateID) else { throw LibraryError.stateRunning(stateID) }

        let diskID = UUID()
        let disk = ExtraDiskEntity(id: diskID,
                             fileName: "ExtraDisk-\(diskID.uuidString).img",
                             sizeBytes: sizeBytes, readOnly: readOnly)
        let url = stateDirectory(stateID).appendingPathComponent(disk.fileName)
        do {
            try Self.createRawDiskImage(at: url, sizeBytes: sizeBytes)
        } catch {
            throw LibraryError.io("Could not create extra disk: \(error.localizedDescription)")
        }
        library.states[index].extraDisks.append(disk)
        return disk
    }

    /// Removes an extra disk from a state and deletes its file.
    func removeExtraDisk(_ stateID: UUID, diskID: UUID) throws {
        guard let index = library.states.firstIndex(where: { $0.id == stateID }) else {
            throw LibraryError.stateNotFound(stateID)
        }
        guard !isStateRunning(stateID) else { throw LibraryError.stateRunning(stateID) }
        guard let diskIndex = library.states[index].extraDisks.firstIndex(where: { $0.id == diskID }) else {
            throw LibraryError.io("Extra disk \(diskID) is not attached to this state.")
        }
        let disk = library.states[index].extraDisks.remove(at: diskIndex)
        let url = stateDirectory(stateID).appendingPathComponent(disk.fileName)
        try? FileManager.default.removeItem(at: url)
    }

    /// Deletes a state and all of its artifacts. Refuses while its VM runs.
    func deleteState(_ stateID: UUID) throws {
        guard let index = library.states.firstIndex(where: { $0.id == stateID }) else {
            throw LibraryError.stateNotFound(stateID)
        }
        guard !isStateRunning(stateID) else { throw LibraryError.stateRunning(stateID) }
        library.states.remove(at: index)
        try FileManager.default.removeItem(at: stateDirectory(stateID))
    }

    /// Duplicates a stopped state as a full clone for safekeeping: the whole
    /// per-state artifact directory (overlay with everything the guest wrote,
    /// extra disks, auxiliary storage, machine identifier, saved machine
    /// state) is copied under a new ID with a matching catalog record. The
    /// session lease is not inherited. Refuses while the state's VM runs,
    /// because copying a live overlay is not safe.
    func duplicateState(_ stateID: UUID, name suggestedName: String? = nil) throws -> VMStateEntity {
        guard let sourceIndex = library.states.firstIndex(where: { $0.id == stateID }) else {
            throw LibraryError.stateNotFound(stateID)
        }
        let source = library.states[sourceIndex]
        guard !isStateRunning(stateID) else { throw LibraryError.stateRunning(stateID) }
        let name: String
        if let suggestedName {
            name = suggestedName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { throw LibraryError.invalidName }
        } else {
            name = source.name + " copy"
        }

        let copy = VMStateEntity(name: name,
                                 notes: source.notes,
                                 imageID: source.imageID,
                                 cpuCount: source.cpuCount,
                                 memorySizeBytes: source.memorySizeBytes,
                                 baseStorageSizeBytes: source.baseStorageSizeBytes,
                                 machineIdentifierData: source.machineIdentifierData,
                                 extraDisks: source.extraDisks,
                                 savedStateFileName: source.savedStateFileName,
                                 savedStateDiskSignature: source.savedStateDiskSignature,
                                 provisioning: source.provisioning)
        do {
            try FileManager.default.copyItem(at: stateDirectory(source.id),
                                             to: stateDirectory(copy.id))
        } catch {
            try? FileManager.default.removeItem(at: stateDirectory(copy.id))
            throw LibraryError.io("Could not duplicate the state's artifacts: "
                                      + "\(error.localizedDescription)")
        }
        library.states.append(copy)
        EventLogService.shared.log("Library",
                            "Duplicated state \u{201C}\(source.name)\u{201D} "
                                + "to \u{201C}\(name)\u{201D} (\(copy.id.uuidString))",
                            stateID: source.id)
        return copy
    }

    /// Registers a saved machine state file (written by the VM manager) in the
    /// catalog, replacing any previous save. The boot overlay's fingerprint is
    /// captured with it: a restore is only valid on the exact disk the save
    /// was taken from, so the fingerprint is what lets a later start tell a
    /// restorable save from a stale one.
    func setSavedMachineState(_ stateID: UUID, fileName: String) throws {
        guard let index = library.states.firstIndex(where: { $0.id == stateID }) else {
            throw LibraryError.stateNotFound(stateID)
        }
        library.states[index].savedStateFileName = fileName
        library.states[index].savedStateDiskSignature = Self
            .overlaySignature(at: stateDirectory(stateID).appendingPathComponent("overlay.asif"))
    }

    /// True when the recorded save was taken on the overlay as it exists now.
    /// A save without a signature predates signature tracking and can never
    /// be verified, so it counts as stale.
    func savedMachineStateMatchesOverlay(_ stateID: UUID) -> Bool {
        guard let state = state(withID: stateID),
              let signature = state.savedStateDiskSignature else { return false }
        return Self.overlaySignature(at: stateDirectory(stateID)
            .appendingPathComponent("overlay.asif")) == signature
    }

    /// The fingerprint of an overlay file: allocated size plus modification
    /// timestamp, as an exact string. A guest write either grows the overlay
    /// or rewrites blocks in place, so every drift changes at least one of
    /// the two.
    private static func overlaySignature(at url: URL) -> String? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attributes[.size] as? Int64,
              let modified = attributes[.modificationDate] as? Date else { return nil }
        return "\(size):\(modified.timeIntervalSinceReferenceDate)"
    }

    func discardSavedMachineState(stateID: UUID) {
        guard let index = library.states.firstIndex(where: { $0.id == stateID }) else { return }
        guard let fileName = library.states[index].savedStateFileName else { return }
        library.states[index].savedStateFileName = nil
        library.states[index].savedStateDiskSignature = nil
        let url = stateDirectory(stateID).appendingPathComponent(fileName)
        try? FileManager.default.removeItem(at: url)
    }

    /// Updates a state's post-setup provisioning record (step completion
    /// and failures). Written by the proactive provisioning run only.
    func recordProvisioning(_ stateID: UUID, record: ProvisioningEntity) throws {
        guard let index = library.states.firstIndex(where: { $0.id == stateID }) else {
            throw LibraryError.stateNotFound(stateID)
        }
        library.states[index].provisioning = record
    }

    /// Discards everything the guest wrote: deletes the per-state overlay so
    /// the next start recreates it from the untouched base image. The saved
    /// machine state is invalid afterwards and is removed as well, and the
    /// provisioning record no longer describes the fresh guest, so it goes
    /// too — the next start re-provisions from scratch.
    func resetStateToFresh(_ stateID: UUID) throws {
        guard let index = library.states.firstIndex(where: { $0.id == stateID }) else {
            throw LibraryError.stateNotFound(stateID)
        }
        guard !isStateRunning(stateID) else { throw LibraryError.stateRunning(stateID) }
        library.states[index].provisioning = nil
        let overlayURL = stateDirectory(stateID).appendingPathComponent("overlay.asif")
        guard FileManager.default.fileExists(atPath: overlayURL.path) else { return }
        try FileManager.default.removeItem(at: overlayURL)
        discardSavedMachineState(stateID: stateID)
    }

    // MARK: - Session leases

    /// Only one active agentic session may be tied to a state at a time.
    func beginSession(_ stateID: UUID, sessionID: String) throws {
        guard let index = library.states.firstIndex(where: { $0.id == stateID }) else {
            throw LibraryError.stateNotFound(stateID)
        }
        if let current = library.states[index].activeSessionID {
            guard current == sessionID else { throw LibraryError.sessionConflict(stateID) }
            return
        }
        library.states[index].activeSessionID = sessionID
        EventLogService.shared.log("Library",
                            "Session \(sessionID) claimed the lease on state "
                                + "\(stateID.uuidString)",
                            stateID: stateID)
    }

    func endSession(_ stateID: UUID, sessionID: String) throws {
        guard let index = library.states.firstIndex(where: { $0.id == stateID }) else {
            throw LibraryError.stateNotFound(stateID)
        }
        guard library.states[index].activeSessionID == sessionID else {
            throw LibraryError.notTheOwningSession(stateID)
        }
        library.states[index].activeSessionID = nil
        EventLogService.shared.log("Library",
                            "Session \(sessionID) released the lease on state "
                                + "\(stateID.uuidString)",
                            stateID: stateID)
    }

    // MARK: - Lookup

    func image(withID id: UUID) -> VMImageEntity? {
        library.images.first { $0.id == id }
    }

    func state(withID id: UUID) -> VMStateEntity? {
        library.states.first { $0.id == id }
    }

    func states(referencing imageID: UUID) -> [VMStateEntity] {
        library.states.filter { $0.imageID == imageID }
    }

    // MARK: - Persistence

    private func writeImageMetadata(_ image: VMImageEntity) {
        let url = imageDirectory(image.id).appendingPathComponent("image.json")
        do {
            let data = try Self.encoder.encode(image)
            try data.write(to: url, options: .atomic)
        } catch {
            EventLogService.shared.log("Library",
                                "Failed to write image metadata for \(image.name): "
                                    + "\(error.localizedDescription)",
                                level: .error)
        }
    }

    private func persist() {
        guard !isPersisting else { return }
        isPersisting = true
        defer { isPersisting = false }
        do {
            try persistLibrary()
        } catch {
            // Keep the in-memory catalog authoritative; surface the failure on
            // the next attempt. Never roll back here: assigning `library`
            // re-enters didSet and would recurse.
            EventLogService.shared.log("Library",
                                "Failed to persist catalog: \(error.localizedDescription)",
                                level: .error)
        }
    }

    private var isPersisting = false

    private func persistLibrary() throws {
        let url = baseDirectory.appendingPathComponent("library.json")
        let data = try Self.encoder.encode(library)
        try FileManager.default.createDirectory(at: baseDirectory, withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }

    private static func loadLibrary(from baseDirectory: URL) throws -> LibraryEntity {
        let url = baseDirectory.appendingPathComponent("library.json")
        let data = try Data(contentsOf: url)
        return try decoder.decode(LibraryEntity.self, from: data)
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    // MARK: - Disk image helpers

    /// Creates a RAW disk image by truncating an empty file; the Virtualization
    /// framework accepts RAW images directly.
    static func createRawDiskImage(at url: URL, sizeBytes: Int64) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.truncate(atOffset: UInt64(sizeBytes))
    }
}
