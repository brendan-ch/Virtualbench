import Foundation

/// Pure command builders for the guest UI-driving tools. Each returned string
/// runs as the guest user over SSH: it pushes the embedded `VMCPAXHelper`
/// binary into `/tmp/vmcp-ax` (per-boot cache), resolves the target process
/// with `pgrep`, and invokes one helper mode. The helper runs as the guest
/// user — never root — because the TCC grants (Accessibility, PostEvent) are
/// baked for the sshd attribution identities.
enum GuestAXCommands {
    static let helperName = "VMCPAXHelper"
    static let guestHelperPath = "/tmp/vmcp-ax"

    /// The `[ -x … ] || {…}` clause that materializes the helper in the
    /// guest's /tmp when absent. The base64 blob ships from the app bundle.
    static func ensureHelperCommand(base64: String) -> String {
        "[ -x \(guestHelperPath) ] || { printf '%s' '\(base64)' | "
            + "base64 -d > \(guestHelperPath); chmod 700 \(guestHelperPath); };"
    }

    /// `dump PID` — the helper's JSON array of AX elements.
    static func uiElementsCommand(process: String) -> String {
        resolveCommand(process: process)
            + " \(guestHelperPath) dump $P"
    }

    /// `press PID ROLE TITLE` (mode `ax`, with the internal CGEventPostToPid
    /// fallback) or `press-click PID ROLE TITLE` (mode `click`, which forces
    /// the click path).
    static func uiPressCommand(process: String, role: String, title: String, mode: String) -> String {
        let verb = mode == "click" ? "press-click" : "press"
        return resolveCommand(process: process)
            + " \(guestHelperPath) \(verb) $P \(GuestSSH.shellQuote(role)) \(GuestSSH.shellQuote(title))"
    }

    /// `type PID TEXT` — focus-independent keystrokes via CGEventPostToPid.
    static func uiTypeCommand(process: String, text: String) -> String {
        resolveCommand(process: process)
            + " \(guestHelperPath) type $P \(GuestSSH.shellQuote(text))"
    }

    /// One command string combining the ensure clause with a mode invocation.
    static func command(base64: String, _ invocation: String) -> String {
        "\(ensureHelperCommand(base64: base64)) \(invocation)"
    }

    /// Reads the embedded helper binary from the app bundle and base64s it
    /// for the /tmp push. Cached after the first read.
    static func helperBase64(bundle: Bundle = .main) -> String? {
        if let cached = cachedBase64 { return cached }
        guard let path = bundle.path(forAuxiliaryExecutable: helperName),
              let data = FileManager.default.contents(atPath: path) else {
            return nil
        }
        let encoded = data.base64EncodedString()
        cachedBase64 = encoded
        return encoded
    }

    private static var cachedBase64: String?

    private static func resolveCommand(process: String) -> String {
        let quoted = GuestSSH.shellQuote(process)
        return "P=$(pgrep -f \(quoted) | head -1); "
            + "[ -n \"$P\" ] || { echo \"process not running: \(process)\" >&2; exit 3; };"
    }
}
