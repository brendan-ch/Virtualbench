import Foundation

/// Pure logic for completing a base-storage growth from a helper VM: parsing
/// `gpt show` output and building the relocation script. The grown space is
/// stranded behind the installer's trailing `Apple_APFS_Recovery` partition —
/// `diskutil` cannot move partitions and the boot disk refuses raw writes
/// ("Resource busy"), so the relocation runs in a helper VM where the target
/// is attached as a secondary, non-boot disk. Recovery boots keep working:
/// the partition's bytes are copied to the end of the disk and the GPT entry
/// is re-pointed, instead of erasing it.
enum BaseStorageSurgery {
    /// GPT type GUID of the installer's `Apple_APFS_Recovery` partition.
    static let recoveryTypeGUID = "52637672-7900-11AA-AA11-00306543ECAC"
    /// A free span above this many sectors (1 GiB at 512 B/sector) means the
    /// growth has not been attached to the APFS container yet.
    static let pendingFreeSpanSectors: Int64 = 2_097_152

    struct Plan: Equatable {
        /// GPT index of the recovery partition to relocate.
        var recoveryIndex: Int
        /// Size of the recovery partition, in 512-byte sectors.
        var recoverySizeSectors: Int64
        /// Start sector for the relocated copy (end of the disk's usable
        /// space, just below the backup GPT).
        var newStartSector: Int64
        /// GPT index of the APFS container's physical store.
        var apfsIndex: Int
    }

    /// Parses `gpt show <disk>` output (512-byte sectors). Returns nil when
    /// the layout does not match the expected shape (no recovery partition,
    /// or unparseable rows). A grown device may lack the backup GPT rows
    /// entirely — nothing relocated them yet — in which case the last free
    /// span runs to the device end and the new partition leaves room for a
    /// backup GPT (32 table sectors + 1 header) below it.
    static func plan(fromGPTShow output: String) -> Plan? {
        var recovery: (index: Int, size: Int64)?
        var apfsIndex: Int?
        var backupGPTStart: Int64?
        var freeEnd: Int64?
        for line in output.split(separator: "\n") {
            let fields = line.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
            guard fields.count >= 2,
                  let start = Int64(fields[0]), let size = Int64(fields[1]) else { continue }
            if fields.count >= 7, fields[3] == "GPT", fields[4] == "part", fields[5] == "-" {
                guard fields[6] == recoveryTypeGUID else {
                    if fields[6] == "7C3457EF-0000-11AA-AA11-00306543ECAC" {
                        apfsIndex = Int(fields[2])
                    }
                    continue
                }
                guard let index = Int(fields[2]) else { continue }
                recovery = (index, size)
            } else if fields.count >= 5, fields[2] == "Sec", fields[3] == "GPT",
                      fields[4] == "table" {
                backupGPTStart = start
            } else if fields.count == 2 {
                freeEnd = max(freeEnd ?? 0, start + size)
            }
        }
        guard let recovery, let apfsIndex else { return nil }
        let newStart: Int64
        if let backupGPTStart {
            newStart = backupGPTStart - recovery.size
        } else if let freeEnd {
            newStart = freeEnd - 33 - recovery.size
        } else {
            return nil
        }
        guard newStart > 0 else { return nil }
        return Plan(recoveryIndex: recovery.index,
                    recoverySizeSectors: recovery.size,
                    newStartSector: newStart,
                    apfsIndex: apfsIndex)
    }

    /// True when `gpt show <disk>` output contains a free span above the
    /// pending threshold — the signature of a growth that has not been
    /// attached to the APFS container yet.
    static func hasPendingGrowth(_ output: String) -> Bool {
        for line in output.split(separator: "\n") {
            let fields = line.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
            guard fields.count == 2,
                  let size = Int64(fields[1]) else { continue }
            if size > pendingFreeSpanSectors { return true }
        }
        return false
    }

    /// The disk identifiers reported as external by `diskutil list` — the
    /// attached helper disk lives there (internal = the helper's own boot
    /// disk; the external USB disk is also not a firmware boot candidate,
    /// which is exactly why the attachment uses USB).
    static func externalDisks(fromDiskutilList output: String) -> [String] {
        var disks: [String] = []
        for line in output.split(separator: "\n") {
            guard let range = line.range(of: "/dev/disk") else { continue }
            let trimmed = line[range.lowerBound...]
            let fields = trimmed.split(separator: " ", omittingEmptySubsequences: true)
            guard fields.count >= 2, fields[1].contains("external") else { continue }
            disks.append(String(fields[0].dropFirst("/dev/".count)))
        }
        return disks
    }

    /// The shell probe for a pending growth: exits 0 while free space above
    /// 1 GiB remains on the disk.
    static func pendingCheck(disk: String) -> String {
        "gpt show \(disk) | awk 'NF == 2 && $2 > \(pendingFreeSpanSectors) "
            + "{found=1} END {exit !found}'"
    }

    /// Copies the recovery partition to the end of the disk, re-points the
    /// GPT (new entry first — a crash before `remove` leaves both entries
    /// valid; a crash after leaves the copy unused — both recoverable),
    /// then grows the APFS container into the freed span. Order matters at
    /// every step, learned live: (1) the helper's macOS auto-mounts the
    /// foreign container and Spotlight holds files open on it, which keeps
    /// a forced unmount failing — mds is killed and the unmount retried;
    /// (2) the copy goes through a temp file because macOS refuses a
    /// whole-disk write open while any leaf partition of that disk is open
    /// — including dd's own input; (3) the container is unmounted again
    /// right before the whole-disk write, because diskarbitrationd can
    /// re-mount the container during the (slow) first copy.
    static func relocationScript(plan: Plan, disk: String) -> String {
        let apfsStore = "/dev/\(disk)s\(plan.apfsIndex)"
        let recoveryStore = "/dev/\(disk)s\(plan.recoveryIndex)"
        let clearMounts = "pkill -9 mds 2>/dev/null; pkill -9 mds_stores 2>/dev/null; "
            + "for i in 1 2 3 4 5; do diskutil unmountDisk force /dev/\(disk) "
            + "2>/dev/null && break; sleep 2; done; "
        return clearMounts
            + "dd if=\(recoveryStore) of=/var/tmp/recovery-relocate.img bs=1048576 && "
            + clearMounts
            + "dd if=/var/tmp/recovery-relocate.img of=/dev/\(disk) bs=512 "
            + "seek=\(plan.newStartSector) && rm /var/tmp/recovery-relocate.img && "
            + "gpt add -t \(recoveryTypeGUID) -b \(plan.newStartSector) "
            + "-s \(plan.recoverySizeSectors) \(disk) && "
            + "gpt remove -i \(plan.recoveryIndex) \(disk) && "
            + "diskutil apfs resizeContainer \(apfsStore) 0"
    }
}
