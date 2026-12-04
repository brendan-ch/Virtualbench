import Foundation

// The App Sandbox forbids exec of app-written scripts, so ssh's askpass
// helper must be a compiled binary embedded in the app bundle. OpenSSH
// execs it with the prompt as argv[1] and reads one line from stdout.
print(ProcessInfo.processInfo.environment["VMCP_PASSWORD"] ?? "")
