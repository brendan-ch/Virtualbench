# Running Xcode UI tests inside a VM state

Findings from dogfooding the app end to end on 2026-12-04 (Test state, macOS
27.2.1 guest, 4 CPU / 4 GB): full Xcode install, build, and a complete
XCUITest run (14/16 passed, 2 timing flakes that pass on rerun).

## Install Xcode in a guest

1. **Command Line Tools** are enough for compiling:
   `softwareupdate --install "Command Line Tools for Xcode <ver>"` after
   `touch /tmp/.com.apple.dt.CommandLineTools.installondemand.in-progress`.
   UI tests need **full Xcode** (`xcodebuild test`, XCTRunner, testmanagerd).
2. **Full Xcode** (~2 GB `.xip` these days): download on the host
   (Apple ID required; scripted `ADCDownloadAuth` cookie capture did **not**
   work from Safari's storage pane — Apple rejected every variant), then drop
   the file into `Exchange/Uploads` via Finder and expand in the guest:
   `cd /Applications && xip --expand /Volumes/vmex/Exchange/Uploads/Xcode_*.xip`,
   then `xcode-select -s /Applications/Xcode.app && xcodebuild -license accept
   && xcodebuild -runFirstLaunch`. Delete the `.xip` afterwards.

## Exchange share quirks

- The virtiofs share does **not** survive a guest restart; remount manually:
  `mkdir -p /Volumes/vmex && mount_virtiofs vmex /Volumes/vmex`
  (the guest sees the Exchange root at `/Volumes/vmex/Exchange`).
- **BUG (attach_project):** attachments are host-absolute symlinks
  (`Projects/<name> -> /Users/…`), which never resolve in the guest — virtiofs
  passes symlinks through and the guest resolves them against its own
  filesystem. Relative symlinks inside the Exchange root do resolve. The Goal 2
  verification ("guest sees `/Volumes/vmex/Projects/<name>`") apparently only
  checked symlink visibility, not traversal. Either store relative targets or
  copy/upload contents.
- Guests can write to the share, so cleanup (deleting a transferred `.xip`)
  works from inside the guest.

## UI test recipe (what actually works)

1. Build/sign ad-hoc — never `CODE_SIGNING_ALLOWED=NO`:
   ```
   xcodebuild test -project P.xcodeproj -scheme S \
     -destination 'platform=macOS' \
     CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM=
   ```
   `CODE_SIGNING_ALLOWED=NO` leaves Apple's pre-signed `XCTRunner.app` template
   with a broken seal (the injected `.xctest` is never re-signed); macOS calls
   that "damaged", refuses to launch it, and xcodebuild reports
   *"Test crashed with signal kill before establishing connection"* after a
   ~300 s hang.
2. **Disable Gatekeeper in the guest** (one-time System Settings → Privacy &
   Security → "Allow applications from" → **Anywhere**; needs the user's
   password in the GUI). `spctl --add` allowlisting is no longer supported on
   macOS 27, and an ad-hoc runner is rejected (`-67062`) otherwise.
   CI golden images (Tart etc.) do the same, which is why they work.
3. **Automation-mode auth gate**: the first XCTest run can stall on
   "XCTest is trying to Enable UI Automation. Enter the password…".
   Provisioning flavor 4 clears this once per state with
   `sudo automationmodetool enable-automationmode-without-authentication`;
   verify in-guest with bare `automationmodetool` (it must print
   "DOES NOT REQUIRE user authentication"). On macOS 27.3+ that command
   needs a one-time GUI approval instead of a shell password.
4. **Run the test command inside the GUI session, not over SSH.** This is the
   critical, easy-to-miss step: launches initiated from `ssh_run` are TCC-
   attributed to `sshd`, and syspolicyd's prompt path for daemon-attributed
   launches **ignores the Gatekeeper-off toggle** — the "damaged" dialog
   returns and the 30 s launch watchdog kills the runner (~39 s failures).
   Working pattern: a LaunchAgent kicked via
   `launchctl kickstart gui/501/dev.bchen.uitest`, running a script that
   redirects xcodebuild output to a log file and writes the exit code to a
   sentinel file.
5. First run shows a TCC prompt ("zsh would like to access files on a network
   volume") — approve it once in the GUI, or pre-grant in provisioning.
6. Slow-guest caveats: the 30 s launch watchdog has little headroom on a
   4-core/4 GB guest, and sub-5-second `waitForExistence` timeouts flake
   (both flaked once, passed on rerun). Also known-but-unconfirmed here:
   Xcode 16+ on virtualized macOS can execute every XCTest twice.

## Other findings

- **BUG:** the `screenshot` tool does not work (user report) — Goal 4's
  "decisive test" is still failing.
- **Race:** `ssh_run` fails with "no SSH listener found" while the guest is
  still booting; it self-heals on retry, but a boot-state probe/backoff inside
  the tool would smooth this out.
- **Save/restore works:** `stop` with save produced a `.vzvmsave`
  (`has_saved_state: true`) after a full Xcode install; future starts of this
  state restore in seconds. Note the save was taken after a plain guest
  shutdown request because SSH wasn't up yet on the restarted guest.
- `nohup … &` over `ssh_run` hangs the SSH channel until the job exits even
  with output redirected — a run-in-background flag on `ssh_run` would help
  for long jobs (Xcode installs, test runs).
- Guest IP: `/var/db/dhcpd_leases` on the host maps the state's MAC to its
  `192.168.64.x` address when the automatic probe fails.
