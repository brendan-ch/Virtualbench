import Foundation

/// Guest-side screenshot capture: `screencapture -x` writes a PNG into a
/// dedicated directory inside the Exchange share so the host can read it back.
/// The command runs in the guest user's session by default because Screen
/// Recording permission (TCC) is granted per user session.
@MainActor
enum GuestScreenshot {

    /// Hidden directory at the Exchange root where captures materialize.
    static let directoryName = ".vmcp-screenshots"

    /// Hint appended to failures; Screen Recording TCC is the usual cause.
    static let tccHint = "screencapture needs Screen Recording permission inside "
        + "the guest for SSH sessions — pre-provision the grant in the base image "
        + "(per-user TCC.db for the agent account or a configuration profile), or "
        + "retry with elevated=true to try the root context."

    /// Host-side directory where guest captures materialize.
    static func directoryURL(inExchange exchangeURL: URL) -> URL {
        exchangeURL.appendingPathComponent(directoryName, isDirectory: true)
    }

    /// Pure command construction for tests. `guestPath` must already be the
    /// path as the guest sees it.
    nonisolated static func captureCommand(guestPath: String) -> String {
        "screencapture -x " + GuestSSH.shellQuote(guestPath)
    }

    /// Rejects empty or non-PNG results (a failed capture can still write a
    /// zero-length or unrelated file).
    nonisolated static func isPlausiblePNG(_ data: Data) -> Bool {
        let signature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        return data.count >= 8 && Array(data.prefix(8)) == signature
    }
}
