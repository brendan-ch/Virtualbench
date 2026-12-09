# Handoff — Guest UI driving: AX-based `ui_elements` / `ui_press` / `ui_type`

Date: 2026-12-08. Everything in the "Measured evidence" section was verified
live on the `Test` state (macOS 27.2.1 guest, arm64, SIP off, provisioning
flavor 3). This guide is written so an agent can implement and verify the
three MCP tools from zero, without repeating the dead ends.

Related docs: `docs/HANDOFF-screen-capture.md` (the `VMCPAskpass` embedded-
helper precedent this design reuses), `docs/UI-TESTS-IN-GUEST.md` (guest
quirks: virtiofs remount, `ssh_run` boot race, `nohup` hang).

## Bottom line

- The goal is three MCP tools that let an agent **read and drive the guest's
  GUI over SSH** — no host-side windows, no VNC client, no human clicking:
  `ui_elements` (dump an app's AX tree as JSON), `ui_press` (press a button
  by role+title), `ui_type` (type text into the app).
- The working mechanism is settled and **measured**: a small compiled helper
  binary pushed into the guest over SSH, running as the guest user, using the
  **AX C API** (`AXUIElement…`) as the primary path and
  **`CGEventPostToPid`** as the fallback. Session-tap event posting and
  osascript/System Events UI scripting are proven dead ends — do not retry
  them; the evidence is below.
- No provisioning changes are required: the TCC grants the helper needs are
  exactly what the current steps bake (`tcc-capture` for PostEvent,
  `tcc-automation` for Accessibility). Do **not** bump `flavorVersion` for
  this work.
- Remaining work: build the helper target, wire the three tools into
  `MCPService`, unit-test the command builders, verify live with the
  Calculator flow at the end of this doc, then archive + commit.

## Measured evidence (do not re-litigate)

All on the live `Test` state, 2026-12-08, with flavor-3 provisioning
(all six steps complete) and SIP disabled:

| Channel | Result | Evidence |
| --- | --- | --- |
| osascript → System Events (AppleScript UI scripting) over SSH | **Deadlocks** | osascript blocks in `AESendMessage` awaiting a reply that never comes; System Events shows the event in a `receiveFrom-<pid>` dispatch queue but its main loop never services it (`sample` of both processes). Simple Apple Events to System Events ("return name") succeed, so the deadlock is specific to UI scripting (AX queries against other apps), not to AE delivery. |
| Raw AX C API from a binary in the guest, run as the guest user over SSH | **Works** | `AXUIElementCreateApplication(pid)` → `AXWindows` (error 0) → full button tree with exact positions: installer dialog buttons `'Install'` at pos 1103,416 size 68×26, `'Cancel'` at 1025,416. |
| `CGEventPostToPid(pid, …)` from the same context | **Works** | Pressed the installer's Cancel button at its AX-derived center (1059, 429); the dialog closed (screenshot before/after). |
| `CGEventPost(kCGSessionEventTap, …)` from an SSH process | **Does not reach the console session** | Events *register* in the caller's event-source state (`CGEventSourceSecondsSinceLastEventType` sees them) but the GUI never reacts: a click at (20, 10) — verified menu-bar coordinates via `CGWindowListCopyWindowInfo` (menu bar strip y 0–30) — opened nothing. The session tap of a sessionless process goes nowhere. |
| Same via `launchctl asuser 501 sudo -u agent …` | **Worse: not even registered** | The asuser context has no CG session at all. (Note: `launchctl asuser … open -a <app>` *does* correctly launch GUI apps into `gui/501` — use it for launching, not for posting events.) |
| JXA (`osascript -l JavaScript`) calling CG/AX C functions | CG event functions work; **AX functions cannot be called** | `$.CGEventCreateMouseEvent`/`$.CGEventPost(ToPid)` fine, but `$.AXUIElementCopyAttributeValue` cannot marshal the `CFTypeRef*` out-param: 2-arg form throws `incorrect number of arguments`, 3-arg object form returns `-25201` (IllegalArgument). There is no JXA path to AX values — hence the compiled helper. |
| Visual coordinate estimation from screenshots | **Unreliable** | The installer dialog was estimated at ~(640–1280, 400–800); its true frame was (729, 258) 461×203. Three "failed" click attempts had actually delivered fine — at empty desktop ~300 px below the dialog. Always derive coordinates from AX or `CGWindowList`, never from eyeballing. |
| `tccutil reset …` | **Destroys baked grants** | `tccutil reset All` (run to try creating the user TCC.db) wiped the *system-db* `kTCCServiceScreenCapture` rows `tcc-capture` had baked; capture broke until re-baked. Never use `tccutil` in steps or tools; `tcc-automation` creates the per-user TCC.db itself. |

TCC prerequisites (all already provided by provisioning, verified working
under exactly these conditions): the helper runs via SSH as the guest user,
so macOS attributes it to the sshd identities — `kTCCServiceAccessibility`
(system db, from `tcc-automation`) for AX reads/presses, and
`kTCCServicePostEvent` (system db, from `tcc-capture`) for the
`CGEventPostToPid` fallback. SIP must be off in the state (it is, for the
TCC bakes to land at all). If AX returns `-25204` (`kAXErrorCannotComplete`),
the first suspect is Accessibility missing → answer with the
`provisioning_status` + recovery hint, not with new code.

## Design

### Helper binary: `VMCPAXHelper`

A C CLI target in the app project, embedded exactly the way `VMCPAskpass`
is (that wiring is documented in `docs/HANDOFF-screen-capture.md`: a
`copy` build phase with `"bundle-base-path": "executables-directory"` on the
app target, `"code-sign-on-copy": true`, `SKIP_INSTALL=YES`). The guest does
not need any toolchain — the binary is prebuilt for arm64 and shipped from
the app bundle.

Transfer + execution model (one SSH round trip, no share dependency):

```
[ -x /tmp/vmcp-ax ] || { printf '%s' '<BASE64>' | base64 -d > /tmp/vmcp-ax; chmod 700 /tmp/vmcp-ax; }
P=$(pgrep -f '<process>' | head -1); [ -n "$P" ] || { echo "process not running: <process>"; exit 3; }
/tmp/vmcp-ax <mode> $P <args…>
```

- Run **as the guest user** (`elevated: false`) — the TCC grants are baked
  for the sshd attribution identities, and root would attribute differently
  (untested, unnecessary).
- The base64 blob is ~50–70 KB for a C helper; a single SSH exec string is
  fine (macOS `ARG_MAX` ≈ 1 MB). If the helper ever grows past that, chunk
  the push — don't switch transports.
- `/tmp/vmcp-ax` is per-guest-boot cache; the existence probe costs nothing.
  Do not bother with versioning the cache unless the helper changes shape
  (then bump an embedded `VMCPAX_VERSION` string and include it in the
  probe: `[ -x /tmp/vmcp-ax ] && /tmp/vmcp-ax version | grep -q <ver> || {…}`).

### Helper interface

Modes and output (all output on stdout; exit 0 success, 1 generic failure,
2 usage, 3 process-not-found from the wrapper, 4 element-not-found):

- `version` — prints `VMCPAX 1`. Used by the cache probe.
- `dump PID` — JSON array of elements, depth-limited (6) and count-capped
  (500), breadth-first so interactive elements surface early:
  `{"role":"AXButton","title":"Install","value":"","pos":[1103.0,416.0],
  "size":[68.0,26.0],"actions":["AXPress"]}`. Include `AXValue` and
  `AXDescription` — Calculator's display is a static text whose *value*
  carries the result, which makes verification scriptable (no screenshots
  needed).
- `press PID ROLE TITLE` — find first element with matching role and exact
  title (case-sensitive; the agent reads exact titles from `dump`), try
  `AXUIElementPerformAction(el, kAXPressAction)`; on failure, re-read the
  element's `AXPosition`/`AXSize` and fall back internally to
  `CGEventPostToPid` move+down+up at the center. Print which path ran.
  Exit 4 with the available buttons listed if the element isn't found —
  that listing is what makes the tool self-service for agents.
- `press-click PID ROLE TITLE` — force the `CGEventPostToPid` path (exists
  so the fallback is independently verifiable; `ui_press` exposes it via a
  `mode` argument).
- `type PID TEXT` — focus-independent best-effort keystrokes via
  `CGEventPostToPid` keyboard events (`CGEventCreateKeyboardEvent` + a
  printable-ASCII keycode map; `\t` → keycode 48, `\r` → 36). **Unverified
  live as of this writing** — the walk-through below includes a TextEdit
  step to prove it; do not skip that step.

Starting point: the `clickprobe.c` that produced all the evidence above
(windows/ax dump with exact positions, `CGEventPostToPid` click). It is
reproduced in full at the bottom of this doc — extend it with `version`,
`dump` (JSON), `press` (with internal fallback), `press-click`, `type`.

### MCP tool surface (`MCPService.swift`)

Follow the existing patterns exactly (see `runScreenshot`,
`screencaptureCommand(relativePath:)` for the pure-builder style and the
screenshot schema for `state_id` + optional `host` argument shape):

1. `ui_elements` — args: `state_id` (uuid), `process` (string), optional
   `host`. Runs the wrapper with `dump`. Returns the helper's JSON as text
   content. `timeoutSeconds: 30`.
2. `ui_press` — args: `state_id`, `process`, `title` (string), optional
   `role` (default `AXButton`), `mode` (`"ax"` default | `"click"`),
   optional `host`. Runs `press` or `press-click`. Returns the helper's
   one-line outcome (path taken, coordinates if clicked).
3. `ui_type` — args: `state_id`, `process`, `text` (string), optional
   `host`. Runs `type`. Shell-quote the text (reuse the
   `GuestSSH.shellQuote` pattern used for the ssh-key step).

Failure surfaces, mirroring `runScreenshot`'s conventions:
unknown/stopped state → tool error via `LibraryError.io`; guest not
reachable → same "no SSH listener found" wording as the screenshot tool;
helper exit 3/4 → `LibraryError.io` with the helper's stderr (which for
exit 4 includes the available buttons). AX `-25204` in stderr → append the
Accessibility/provisioning hint from `GuestProvisioningSteps.hint(for:
"tcc-automation")` so the agent is routed to `provisioning_status`.

Log every press/type to `EventLogService.shared` (component `"MCP"`,
stateID set) — the event log already redacts nothing here, and titles are
user-visible strings.

### What intentionally stays out

- No screenshot-based coordinate math anywhere.
- No System Events, no `osascript` UI scripting, no `kCGSessionEventTap`
  posting — all proven dead ends above.
- No changes to `GuestProvisioningSteps` and **no `flavorVersion` bump**;
  current grants suffice.
- No full VNC input bridge; the app's RFB stack is receive-only today and
  macOS 27.2 rejects legacy VNC auth anyway (see the screen-capture handoff).

## Implementation steps

1. **Add the helper target.** `XcodeNewTarget` with the command-line-tool
   template (`productName: VMCPAXHelper`, language C), then embed it per the
   `VMCPAskpass` precedent (copy phase, executables-directory, code-sign-on-
   copy; the `.xcproj` JSON shape is documented in
   `docs/HANDOFF-screen-capture.md` — reuse it verbatim). Set the target's
   `SKIP_INSTALL=YES` and keep entitlements empty; the helper runs in the
   *guest*, host-side sandbox entitlements are irrelevant.
2. **Write the C source** into the new target (start from `clickprobe.c`
   below, extend per the interface section). Compile warnings-clean.
3. **Pure command builders.** New Swift file
   `VirtualizationMCP/Helpers/GuestAXCommands.swift` (an `enum` namespace,
   repo style) holding:
   - `ensureHelperCommand(base64: String) -> String` (the `[ -x … ] || {…}`
     clause),
   - `uiElementsCommand(process: String) -> String`,
   - `uiPressCommand(process: String, role: String, title: String,
     mode: String) -> String`,
   - `uiTypeCommand(process: String, text: String) -> String`.
   All fully deterministic string builders — unit-testable without a VM.
   Load the base64 at build time is *not* possible in Swift; read the
   embedded binary from `Bundle.main` at runtime
   (`Contents/MacOS/VMCPAXHelper`) and base64 it in-process for the command
   string. Cache the base64 in a static once it's been read.
4. **Wire the tools** into `MCPService`: new `Tool` cases, snake_case names
   (`ui_elements`, `ui_press`, `ui_type`), descriptions written for agents
   (mention: exact titles come from `ui_elements`; verify outcomes with
   `screenshot` or `ui_elements` values; prerequisites =
   provisioning complete, see `provisioning_status`), schemas in the same
   shape as the screenshot tool's, handlers `runUIElements` / `runUIPress` /
   `runUIType` following `runScreenshot` (state lookup → guest resolution →
   `GuestSSH.runElevatedCommand(..., elevated: false, ...)`).
5. **Unit tests** (target `VirtualizationMCPTests`, file
   `Services/MCPAXToolTests.swift`, style of `ScreenshotServiceTests`):
   - `testToolsListIncludesUIPressWithSchema` — tool names + schemas.
   - Command-builder assertions: the ensure clause precedes the pgrep
     resolution; `pgrep -f` with `head -1`; the not-found sentinel exits 3;
     `shellQuote` applied to `text` in `uiTypeCommand`; mode `click` selects
     `press-click`, default selects `press`; role default is `AXButton`.
   - `testUIPressDescriptionMentionsProvisioningStatus` — the agent-facing
     description names the failure path.
   - No step/version assertions change — provisioning is untouched.
6. **Run the suite**: `xcodebuild build -project
   VirtualizationMCP.xcodeproj -target VirtualizationMCPTests
   -configuration Debug -sdk macosx -quiet` then `xcrun xctest
   build/Debug/VirtualizationMCPTests.xctest`.
7. **Live verification** (next section), then the repo's finish gates:
   relaunch discipline, archive, commit.

## Live verification results (2026-12-09, `Test` state, all steps passed)

The walkthrough below was executed end to end on 2026-12-09 with the
`VMCPAXHelper` target built from this repo (helper embedded, app
relaunched, provisioning complete at flavor 3). Deviations from the
original expectations, all measured:

| Expectation in the walkthrough | Live result |
| --- | --- |
| Calculator buttons titled `1`, `+`, `=`, `2` | macOS 27.2 Calculator labels its buttons through **`AXDescription`** (`1`, `2`, `Add`, `Equals`); `AXTitle` is empty on every button. The dump includes `description`, and the helper's press matcher now accepts a `AXDescription` match when the title is empty — `ui_press` with `title: "1"`, `"Add"`, `"2"`, `"Equals"` all landed via AXPress and the display `AXStaticText` (description `Edit field`) read `"3"`. Cross-checked with one `screenshot` (Calculator shows `1+2 = 3`). |
| `mode: "click"` proves the CGEventPostToPid fallback | The click posts at the AX-derived center and the tool response reports the path (`pressed AXButton '8' via CGEventPostToPid at 598.0,765.0`), but this SwiftUI Calculator **ignores synthetic mouse events** — also with a combined-session event source and `kCGMouseEventClickState=1` (probed in-guest). Keyboard events via `CGEventPostToPid` *do* land (TextEdit verified below), and the doc's AppKit dialog precedent stands, so treat the click fallback as an AppKit-only path: on SwiftUI targets rely on AXPress. |
| `ui_type` unverified | **Verified**: `ui_type` (`process: TextEdit`, `text: "vmcp"`) typed into the document — the text area's `AXValue` read `"vmcp"` with no screenshots needed. |
| Negative paths | All verified live: unknown `process` → `process not found in the guest: process not running: NoSuchApp`; unknown `title` → exit-4 listing of every titled button (the listing uses `AXDescription` labels); stopped state → the screenshot tool's not-running error. |

The one-shot SSH command shape (helper push + `pgrep -f … | head -1` +
helper invocation) worked as designed; `pgrep` never matched the wrapper
shell itself (the shell's pid is always higher than the long-running
target).



## Live verification walkthrough

Preconditions: the `Test` state running, `provisioning_status` complete at
version 3, SIP off (all true as of this writing on that state).

1. Launch a target app into the GUI session (never plain `open` from SSH —
   use the asuser form, which was measured putting apps into `gui/501`):
   ```
   launchctl asuser $(stat -f %u /dev/console) sudo -u agent open -a Calculator
   ```
2. `ui_elements` with `process: "Calculator"` → expect a JSON array
   containing `AXButton` elements (labels in `description`, e.g. `1`, `2`,
   `Add`, `Equals` — `title` is empty on macOS 27), and a static text
   element whose `value` is `"0"`.
3. `ui_press` (`process: "Calculator"`, `title: "1"`) → then `Add`, `2`,
   `Equals`. Then `ui_elements` again: the display element's
   `value` must be `"3"`. Cross-check with one `screenshot` — the app shows
   the same.
4. Press one button with `mode: "click"` → the tool response says which
   path ran; on SwiftUI targets the synthetic click posts but the app may
   ignore it (see the results table above) — AXPress is the path that
   matters in practice.
5. `ui_type` proof: `launchctl asuser … open -a TextEdit`, then `ui_type`
   with `text: "vmcp"`; `screenshot` to confirm the characters landed, or
   `ui_elements` on TextEdit and read the text area's `AXValue`. If
   keystrokes don't land, try `AXValue`-setting the text area instead
   (`AXUIElementSetAttributeValue` on `AXValue`) and record which worked.
6. Negative paths: unknown `process` → clean tool error; unknown `title` →
   error listing available buttons; stopped state → the screenshot tool's
   stopped-state error.

Known-good dialog driver (if a real install dialog is ever the target):
trigger `xcode-select --install` as the guest user; the dialog's buttons
are `Install` / `Cancel` (measured; frame (729, 258) 461×203 on a 1920×1200
display, but never rely on those numbers — `ui_elements` gives current
truth).

## Ops notes (repo conventions for whoever picks this up)

- Rebuild/relaunch discipline: `stop_vm` over MCP first, then
  `xcode_StopProject`, then `RunProject`, and only then start the VM — two
  app instances silently split the MCP port and the VM.
- The virtiofs share does **not** survive a guest restart; remount with
  `mkdir -p /Volumes/vmex && mount_virtiofs vmex /Volumes/vmex`. The
  helper's `/tmp` transport avoids depending on the share.
- `ssh_run` fails with "no SSH listener found" while the guest is still
  booting — retry, it self-heals.
- `nohup … &` over SSH hangs the channel; keep every helper invocation
  synchronous and short.
- Finish gates: full `xcrun xctest` green, successful
  `xcodebuild archive` (add `-destination 'platform=macOS,arch=arm64'` —
  xcodebuild otherwise picks an iOS destination and fails), commit with the
  `Co-Authored-By: opencode-go/glm-5.3 <noreply@anomaly.co>` trailer.

## Appendix — `clickprobe.c` (the verified starting point)

This exact source produced the AX dumps and the successful Cancel press on
2026-12-08 (compiled in-guest with CLT: `clang -O2 -framework
ApplicationServices -framework CoreFoundation -o /tmp/clickprobe
clickprobe.c`; ship it as `VMCPAXHelper` instead — same frameworks, no CLT
dependency in the guest). It covers `windows`, `ax PID`, `clickpid PID X Y`,
`posttap X Y` (the last one kept only as the negative-control for the
session-tap row in the evidence table).

```c
#include <ApplicationServices/ApplicationServices.h>
#include <CoreFoundation/CoreFoundation.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static void cfstr(CFStringRef s, char *buf, size_t n) {
    if (!s) { buf[0] = 0; return; }
    CFStringGetCString(s, buf, (CFIndex)n, kCFStringEncodingUTF8);
}

static void dumpWindows(void) {
    CFArrayRef list = CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly, kCGNullWindowID);
    if (!list) { printf("no window list\n"); return; }
    CFIndex n = CFArrayGetCount(list);
    for (CFIndex i = 0; i < n; i++) {
        CFDictionaryRef w = CFArrayGetValueAtIndex(list, i);
        CFStringRef owner = CFDictionaryGetValue(w, kCGWindowOwnerName);
        CFNumberRef layerNum = CFDictionaryGetValue(w, kCGWindowLayer);
        CFDictionaryRef bounds = CFDictionaryGetValue(w, kCGWindowBounds);
        char ownerBuf[256]; cfstr(owner, ownerBuf, sizeof ownerBuf);
        int layer = -1;
        if (layerNum) CFNumberGetValue(layerNum, kCFNumberIntType, &layer);
        CGRect r = CGRectNull;
        if (bounds) CGRectMakeWithDictionaryRepresentation(bounds, &r);
        printf("%s | layer %d | frame %.1f %.1f %.1f %.1f\n",
               ownerBuf, layer, r.origin.x, r.origin.y, r.size.width, r.size.height);
    }
    CFRelease(list);
}

static void printElement(AXUIElementRef el, int depth) {
    CFTypeRef role = NULL, title = NULL, subrole = NULL;
    AXUIElementCopyAttributeValue(el, kAXRoleAttribute, &role);
    AXUIElementCopyAttributeValue(el, kAXTitleAttribute, &title);
    AXUIElementCopyAttributeValue(el, kAXSubroleAttribute, &subrole);
    char roleBuf[128] = "", titleBuf[256] = "", subBuf[128] = "";
    cfstr(role, roleBuf, sizeof roleBuf);
    cfstr(title, titleBuf, sizeof titleBuf);
    cfstr(subrole, subBuf, sizeof subBuf);
    int isButton = strcmp(roleBuf, "AXButton") == 0;
    if (isButton) {
        CFTypeRef pos = NULL, size = NULL;
        CGPoint p = {0, 0}; CGSize s = {0, 0};
        AXUIElementCopyAttributeValue(el, kAXPositionAttribute, &pos);
        AXUIElementCopyAttributeValue(el, kAXSizeAttribute, &size);
        if (pos && CFGetTypeID(pos) == AXValueGetTypeID())
            AXValueGetValue((AXValueRef)pos, kAXValueCGPointType, &p);
        if (size && CFGetTypeID(size) == AXValueGetTypeID())
            AXValueGetValue((AXValueRef)size, kAXValueCGSizeType, &s);
        printf("%*sbutton '%s' | pos %.1f,%.1f | size %.1fx%.1f | center %.1f,%.1f\n",
               depth * 2, "", titleBuf, p.x, p.y, s.width, s.height,
               p.x + s.width / 2, p.y + s.height / 2);
        if (pos) CFRelease(pos);
        if (size) CFRelease(size);
    }
    if (role) CFRelease(role);
    if (title) CFRelease(title);
    if (subrole) CFRelease(subrole);
    if (!isButton && depth < 3) {
        CFTypeRef children = NULL;
        AXError e = AXUIElementCopyAttributeValue(el, kAXChildrenAttribute, &children);
        if (e == kAXErrorSuccess && children) {
            CFIndex n = CFArrayGetCount(children);
            for (CFIndex i = 0; i < n; i++)
                printElement(CFArrayGetValueAtIndex(children, i), depth + 1);
            CFRelease(children);
        }
    }
}

static void dumpAX(pid_t pid) {
    AXUIElementRef app = AXUIElementCreateApplication(pid);
    CFTypeRef windows = NULL;
    AXError e = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute, &windows);
    printf("AXWindows error = %d\n", e);
    if (e == kAXErrorSuccess && windows) {
        CFIndex n = CFArrayGetCount(windows);
        printf("%zd window(s)\n", (ssize_t)n);
        for (CFIndex i = 0; i < n; i++)
            printElement(CFArrayGetValueAtIndex(windows, i), 0);
        CFRelease(windows);
    }
    CFRelease(app);
}

static void clickTo(pid_t pid, double x, double y) {
    CGPoint pt = {x, y};
    CGEventRef m = CGEventCreateMouseEvent(NULL, kCGEventMouseMoved, pt, 0);
    CGEventRef d = CGEventCreateMouseEvent(NULL, kCGEventLeftMouseDown, pt, 0);
    CGEventRef u = CGEventCreateMouseEvent(NULL, kCGEventLeftMouseUp, pt, 0);
    CGEventPostToPid(pid, m);
    usleep(120000);
    CGEventPostToPid(pid, d);
    usleep(80000);
    CGEventPostToPid(pid, u);
    printf("posted move+click to pid %d at %.1f,%.1f\n", pid, x, y);
}

static void postTap(double x, double y) {
    CGPoint pt = {x, y};
    CGEventRef m = CGEventCreateMouseEvent(NULL, kCGEventMouseMoved, pt, 0);
    CGEventRef d = CGEventCreateMouseEvent(NULL, kCGEventLeftMouseDown, pt, 0);
    CGEventRef u = CGEventCreateMouseEvent(NULL, kCGEventLeftMouseUp, pt, 0);
    CGEventPost(kCGSessionEventTap, m);
    usleep(120000);
    CGEventPost(kCGSessionEventTap, d);
    usleep(80000);
    CGEventPost(kCGSessionEventTap, u);
    printf("posted move+click to session tap at %.1f,%.1f\n", x, y);
}

int main(int argc, char **argv) {
    if (argc < 2) {
        fprintf(stderr, "usage: %s windows | ax PID | clickpid PID X Y | posttap X Y\n", argv[0]);
        return 2;
    }
    if (strcmp(argv[1], "windows") == 0) { dumpWindows(); return 0; }
    if (strcmp(argv[1], "ax") == 0) {
        if (argc < 3) return 2;
        dumpAX((pid_t)atoi(argv[2]));
        return 0;
    }
    if (strcmp(argv[1], "clickpid") == 0) {
        if (argc < 5) return 2;
        clickTo((pid_t)atoi(argv[2]), atof(argv[3]), atof(argv[4]));
        return 0;
    }
    if (strcmp(argv[1], "posttap") == 0) {
        if (argc < 4) return 2;
        postTap(atof(argv[2]), atof(argv[3]));
        return 0;
    }
    fprintf(stderr, "unknown mode %s\n", argv[1]);
    return 2;
}
```
