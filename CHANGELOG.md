# Changelog

## Unreleased

## 1.5.0 - 2026-12-02

- Add a global **Start tunnels on Windows sign-in** setting (`settings.autoStart`,
  enabled by default) in the Settings view and via `proxy-manager.ps1 set-autostart -AutoStart on|off`.
- Control managed Windows Scheduled Task `AtLogOn` triggers in place without
  interrupting active tunnels, altering target `enabled` states, or touching
  unmanaged same-name tasks, with transactional rollback on partial failure.
- Add trigger drift detection (`AUTOSTART_TRIGGER_DRIFT`) in `doctor -Json`,
  automatic drift alignment in `reconcile` / `enable` / `update`, and a one-click
  **Sync triggers** control plus UAC elevation guidance in the Settings panel.
- Refactor core command handlers out of `proxy-manager.ps1` into
  `src/manager/Operations.ps1` to keep the CLI entrypoint lean (203 lines) while
  preserving Windows PowerShell 5.1 and PowerShell 7 compatibility.

## 1.4.0 - 2026-11-30

- Add in-app one-click self-update (`POST /api/update/apply` and `src/ui/SelfUpdate.ps1`)
  with hop-by-hop HTTPS redirect allowlist checks, Clash-proxy-to-direct download
  fallback, dual SHA-256 verification (`.sha256` manifest plus GitHub Release asset
  digest), hardened `ZipArchive` entry extraction, exclusive Win32 `CreateDirectoryW`
  administrator staging under `%ProgramData%\ClashSshProxy\staging`, atomic `VERSION`
  commit ordering, and owner/DACL-verified startup crash recovery.
- Support trusted Git fast-forward updates (`git fetch` + `merge --ff-only`) when
  `git.exe` resides under a protected `Program Files` path, isolating inherited
  `GIT_*` configuration and rejecting local URL rewrites or custom includes while
  gracefully falling back to release links and local drift restart otherwise.
- Detect local version drift between the running tray host and disk `VERSION`, and
  add zero-UAC seamless host restart (`POST /api/update/restart` with `-HandoffWait`
  and one-time session token handoff) without interrupting active SSH tunnels or
  flashing disconnect errors in the UI.
- Add one-click **Sync all target scripts** (`update-all`) in Settings to refresh
  remote Linux `proxy-on` / `proxy-off` runtime scripts across all configured hosts
  directly from the dashboard.

## 1.3.0 - 2026-11-30

- Decouple the local HTTP bridge into `src/ui/Bridge.ps1` with non-blocking
  asynchronous CLI subprocesses, coalesced state refreshes, serialized mutation
  queues, `StateEpoch` stale-snapshot protection, and tray drain-on-exit.
- Harden single-instance IPC (explicit Medium-integrity SDDL DACL/SACL for
  pre-elevation wakeups) and launch browsers at Medium integrity via the
  Explorer shell token instead of an elevated administrator context.
- Enforce trusted Windows executable paths (`System32` / `Program Files` roots
  plus SID-only NTFS DACL verification without domain-controller LSA lookups),
  isolate cross-edition `PSModulePath` inheritance in PowerShell 5.1, and add
  `-F none` SSH config isolation on managed tunnels and probes.
- Run multi-target SSH and proxy probes concurrently in `Get-TargetStatus`,
  guard configuration mutations with a global Named Mutex, preserve unmanaged
  external SSH keys during target removal, and support IPv6 host:port formatting.
- Consolidate the desktop launcher to a single official `Open-ProxyManager.vbs`
  entry point and modularize the React UI into focused components with Escape
  drawer dismissal, Ready-target toggle routing, an inline SVG favicon, and
  RegExp `/v`-compatible HTML pattern validation.
- Harden Linux runtime scripts (`proxy_status` disabled-shell hint, strict
  `NO_PROXY` validation, POSIX `sh` compatibility) and exclude development/test
  sources from packaged release archives via `.gitattributes` `export-ignore`.

## 1.2.0 - 2026-11-27

- Add periodic GitHub Releases update detection (12-hour local cache with automatic
  local Clash proxy fallback) and non-intrusive dismissal controls: **Remind later**
  (24-hour snooze), **Skip version**, and **Don't remind again** (configurable in
  Settings alongside manual **Check now**).
- Add `proxy-manager.ps1 doctor` (with `-Json` support), non-interactive
  `-BootstrapIdentityFile` public-key onboarding for password-disabled Linux
  hosts, a modern Windows system tray with close-to-tray behavior, and repository
  AI agent guides (`AGENTS.md` and `skills/clash-ssh-proxy/SKILL.md`).
- Make `README.md` the English homepage with a top language switcher to
  `README.zh-CN.md`, point download links directly to packaged GitHub Releases,
  and add bilingual light/dark architecture guides (`docs/ARCHITECTURE.*.md` and
  `docs/diagrams/architecture-*.svg`).
- Support local-only removal (`-SkipRemoteUninstall` / UI checkbox) for offline or
  decommissioned Linux targets, suppress overlapping heartbeats while slow
  mutations run, and clarify first-time SSH host-key prompts.
- Keep the local manager available for the Windows session instead of exiting
  after a 90-second heartbeat gap caused by browser suspension or system sleep.
- Refresh the last snapshot when heartbeats recover or the page regains focus,
  becomes visible or the network returns. Prevent overlapping heartbeat requests.
- Replace raw browser connection failures with bilingual recovery guidance and
  explain how to reopen an expired manager session.
- Keep request timeouts active until the JSON response body finishes, so a
  stalled response cannot leave the heartbeat permanently in flight.
- Preserve quoting for all remote scripts and probes in Windows PowerShell 5.1,
  including removal of managed public keys without affecting unrelated entries.
- Keep an existing target's Linux host and account fixed in the UI and CLI.
  Changing either requires removing the target first; SSH and proxy ports remain
  editable so updates cannot silently overwrite another installation.
- Reject invalid static-file paths with HTTP 400 and contain individual request
  failures so the local manager continues serving subsequent requests.
- Force health checks through the configured proxy even when a health endpoint
  appears in `NO_PROXY`. Manager checks also cover older Linux installations.
- Give existing targets a complete SSH repair wizard with console launch, retry,
  verification and readiness feedback, preserving their proxy access setting.
- Persist an explicitly cleared Extra NO_PROXY field as an empty list while
  retaining existing entries when the CLI parameter is omitted.
- Preserve public-key installation script quoting in Windows PowerShell 5.1,
  preventing a key from being split across lines in `authorized_keys`. Retrying
  SSH setup appends the correct key without replacing existing entries.
- Show OpenSSH errors during the final bootstrap verification and identify the
  destination and identity file when verification fails.
- Reject a remote proxy port already assigned to another account on the same
  host before SSH setup or installation, with a message explaining the conflict.
- Highlight remote port conflicts in the add/edit form, name the conflicting
  target, and offer another unassigned port. Block submission until resolved.
- Check for other listeners on the Linux loopback port before a new installation
  or a port change. Return structured errors with bilingual recovery guidance
  and keep update errors visible inside the editing dialog.

## 1.1.0 - 2026-09-09

- Replace the legacy WinForms desktop UI with a bilingual React manager and
  local PowerShell bridge, including updated documentation and screenshots.

- Surface hidden manager startup failures in a visible error dialog, bring an
  existing manager window forward on duplicate launch, and reuse an active SSH
  setup console instead of opening parallel password prompts for one target.
- Add a Playwright regression that runs the live PowerShell bridge in Microsoft
  Edge and verifies initial state, manual refresh, session-token redaction, and
  authenticated reload behavior.
- Update the GitHub runner actions, group compatible weekly npm and Actions
  updates while excluding automatic npm major upgrades, and document the
  browser check used for protected main-branch changes.
- Preserve the redacted React manager session token in per-tab browser state so
  refreshing the UI does not lose API authorization and trigger bridge shutdown.
- Launch SSH public-key setup through an explicitly interactive console, keep
  failures visible until acknowledged, force interactive SSH batch mode off,
  and explain that typed or pasted passwords do not echo. Document right-click
  and Shift+Insert as paste fallbacks when Ctrl+V is unavailable.
- Add frontend tests and a CI build that verifies the committed `web/dist`
  bundle stays synchronized with TypeScript source, with ESLint and React Hooks
  checks in the same required frontend command.
- Isolate React smoke tests from the production single-instance mutex, deliver
  the local session token through a redacted URL fragment, and harden the local
  HTTP bridge with origin checks, request-size limits, and browser security headers.
- Recreate the local HTTP listener when probing a fallback port so opening a
  second isolated instance no longer reuses a listener invalidated by a bind conflict.
- Move manager-state normalization and target-form conversion out of the main
  React component, isolate bridge synchronization in a dedicated hook, and
  cover the extracted pure behavior with unit tests.
- Replace source-shape assertions for tunnel fast paths, status probes,
  enable/disable transactions, reconciliation, and Linux health fallback with
  behavior-oriented tests.
- Add a documented contributor check and a tag-driven release workflow that
  validates versions, repeats cross-platform tests, and publishes a Git archive
  with a SHA-256 checksum.

- Delay logon tunnel startup until the Windows network has time to initialize,
  supervise SSH with five-second retries inside the windowless launcher, and
  keep the Task Scheduler fallback restart count within its XML schema range.
- Reconcile enabled targets whose tasks are unexpectedly `Ready` or `Disabled`
  when the manager opens. One hidden process waits up to 30 seconds for Clash,
  then locks and recovers targets sequentially so the UI remains responsive and
  manual actions do not compete with per-target workers. Missing tasks now direct
  the user to Edit / Update instead of attempting an invalid start.
- Remove the unused launcher sidecar status file and custom UI recovery error
  protocol, detach instead of force-killing an active reconciliation, align the
  local startup wait with the five-second supervisor retry, and behavior-test the
  simplified recovery handoff.
- Opt supported Node.js processes into the account-wide Linux proxy through
  `NODE_USE_ENV_PROXY`, and remove the opt-in together with `proxy_off`.

## 1.0.0 - 2026-08-13

- Publish the first stable release of the multi-target Windows desktop manager,
  PowerShell CLI, and account-wide Linux proxy integration.
- Include windowless logon tasks, one-click access control, parallel health and
  closure checks, and automatic SSH public-key setup for new Linux targets.
- Harden task ownership, exact SSH process matching, configuration validation,
  rollback behavior, privacy checks, and symlink-safe Linux installation.
- Keep draining exact managed SSH tunnel processes during task shutdown until
  they remain absent for a short quiet period, preventing a Disable race from
  reporting failure after the task was already disabled.
- Run the full UI smoke suite once and use a lightweight windowless-launcher
  probe for the VBS handoff, removing a duplicate process-tree race from CI.

## 0.2.9 - 2026-08-12

- Migrate renamed scheduled tasks without leaving the old logon trigger behind,
  refuse unrelated task-name collisions, and fail closed after registration,
  verification, or configuration-save failures.
- Match managed SSH processes by the complete executable and argument signature,
  including identity and SSH port, instead of broad destination substrings.
- Read BOM-less configuration explicitly as strict UTF-8 on Windows PowerShell
  5.1 and PowerShell 7, and align runtime validation with the JSON Schema.
- Preserve Bash startup-file symbolic links during Linux install and uninstall;
  preflight malformed managed blocks and reject dangling or non-file targets.
- Add Windows PowerShell 5.1, PowerShell 7, Linux, and repository-privacy CI,
  with failure-injection and symlink regression coverage.
- Prepare a passwordless Ed25519 identity automatically when the selected key
  is missing, and rebuild a stale or missing public-key file from the private key.
- Preflight SSH public-key authentication before opening an interactive console;
  already-authorized targets no longer show a password window.
- Enable automatic SSH login setup by default when a target is added in the
  desktop manager, while never passing or storing the Linux password.
- Move SSH identity/bootstrap responsibilities into a dedicated manager module
  and add Windows PowerShell 5.1 integration and UI routing coverage.
- Bound hidden `ssh-keygen` processes and close their standard input so an
  unexpected prompt cannot leave the desktop manager waiting indefinitely.
- Generate new identities through verified same-directory temporary files so a
  concurrent key cannot be overwritten or removed during failure cleanup.
- Preserve an existing final `authorized_keys` line that lacks a trailing
  newline before appending the managed public key.
- Detect an existing authorized key by key type and material even when its line
  has options or a comment, preserving restrictions instead of adding an
  unrestricted duplicate; disabled comment lines remain disabled.
- Reject target host or user values beginning with `-`, preventing OpenSSH from
  interpreting a destination as an injected command-line option.
- Replace repaired public-key files through a same-directory temporary file,
  avoiding writes through a hard link or reparse-point destination.
- Bound the one-time interactive SSH connection attempt to the same eight-second
  connection timeout used by non-interactive probes.

## 0.2.8 - 2026-08-12

- Run manual Health check per target in parallel hidden processes without
  disabling the rest of the desktop UI; click the same button to cancel.
- Cancel and terminate an older target-scoped check before a newer health or
  access operation starts, preventing stale PowerShell/SSH work from lingering.
- Combine enabled-target SSH reachability and proxy verification into one SSH
  session while preserving distinct SSH and proxy status values.
- Enforce one desktop-manager instance per Windows session.
- Serialize each complete config read/modify/write transaction across processes
  with a path-scoped named mutex and clean temporary files after failed saves.
- Record per-target check duration and completion time in JSON status output and
  show elapsed time in the desktop log.
- Split the CLI and desktop implementation into shared, manager, and UI modules
  while keeping the public entry scripts and commands compatible.

## 0.2.7 - 2026-08-12

- Return from Disable after the scheduled task is disabled and managed SSH
  processes are closed locally; verify the remote port in a hidden background
  status check.
- Stop scheduled tasks through the Task Scheduler COM service and use bounded,
  PID-scoped process waits to avoid repeated slow module and CIM queries.
- Add `Open-ProxyManager.vbs` as the truly windowless desktop entry point and
  keep `Open-ProxyManager.cmd` as an immediate compatibility shim.
- Keep the elevated UI PowerShell host hidden. Open a separate visible console
  only for explicit, interactive SSH public-key installation.

## 0.2.6 - 2026-08-12

- Use the local Task Scheduler COM service for sub-second task lookup and start,
  avoiding multi-second PowerShell scheduled-task cmdlet initialization.
- Return from Enable after bounded local task and managed SSH process startup
  checks, while the desktop UI verifies the selected proxy end to end in a
  hidden background process.
- Add target-scoped JSON status checks so background verification does not wait
  for unrelated Linux hosts.
- Update existing grid rows in place and enable double buffering, preventing the
  selected target and checkbox from briefly disappearing during refresh.
- Display `CHECKING` while background verification is in progress and preserve
  explicit manual Health check behavior.

## 0.2.5 - 2026-08-12

- Verify proxy health against Gstatic, Cloudflare, and Google with fallback,
  preventing one blocked or unstable site from disabling an otherwise healthy
  SSH proxy tunnel.
- Keep each endpoint probe short so failed enable operations remain bounded.
- Make the Linux `proxy_status` helper use the same end-to-end health check as
  the Windows manager.

## 0.2.4 - 2026-08-12

- Make the Enabled checkbox directly toggle proxy access without confirmation or
  success dialogs; failures still display an error.
- Avoid the redundant full health check after enable and disable while keeping
  the backend end-to-end verification.
- Combine disabled-port and SSH reachability probes to reduce disable latency.
- Start scheduled tunnels through a WScript launcher with window style 0, avoiding
  the console flash caused by interactive powershell.exe startup.
- Store launchers in an Administrators/SYSTEM-only ProgramData directory to keep
  elevated scheduled-task execution tamper-resistant.

## 0.2.3 - 2026-08-12

- Replace separate Allow/Deny controls with one state-aware Enable/Disable button.
- Remove Start/Stop from the desktop UI and public CLI to eliminate conflicting states.
- Keep internal task start/stop functions solely as implementation details of enable,
  disable, update, and removal workflows.
- Move SSH-key installation, local refresh, and target removal into an Advanced menu.
- Preserve the selected target and update the primary action after every refresh.

## 0.2.2 - 2026-08-11

- Force UTF-8 for Windows PowerShell and native SSH/SCP output.
- Strip ANSI terminal control sequences before rendering UI log messages.
- Use a Chinese-capable font for the UI log pane.
- Rename Allow/Deny buttons to make their proxy-only scope explicit.
- Run an end-to-end health check automatically after Deny and show `BLOCKED`.
- Add native UTF-8 and ANSI-cleanup coverage to the UI smoke test.
- Prevent Windows PowerShell 5.1 from treating expected SSH probe stderr as a
  failed Deny operation.

## 0.2.1 - 2026-08-11

- Run scheduled SSH tunnels through a hidden PowerShell wrapper to prevent console popups.
- Stop matching residual SSH tunnel processes during stop, deny, update, and removal.
- Verify an online Linux target's reverse-tunnel port is closed after deny.
- Report denied targets as `BLOCKED`, `LEAK`, or `UNKNOWN` during health checks.
- Add button tooltips, a built-in Help dialog, and a detailed Chinese UI guide.
- Correct the repository version marker to match the released manager series.

## 0.2.0 - 2026-08-11

- Add a Windows desktop manager with per-target controls and health status.
- Add persistent `enable` and `disable` machine access controls.
- Add one-time `start` and `stop` tunnel controls.
- Add backward-compatible optional `enabled` target configuration.
- Add a machine-readable JSON status interface for the UI.
- Add legacy-config, JSON status, and headless UI tests.

## 0.1.0 - 2026-08-11

- Add one-command Windows orchestration for remote Linux installation.
- Support multiple independent Linux targets.
- Add SSH public-key bootstrap without password storage.
- Add idempotent Bash startup integration and safe uninstall.
- Add Windows scheduled-task management and end-to-end proxy checks.
