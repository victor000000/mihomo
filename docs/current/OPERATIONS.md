# Operations

> Native workspace scope (reviewed 2026-11-07): these canonical interfaces are reconciled with the sanitized toolkit source. This working tree also contains pending implementation and private deployment evidence. Runtime state is unverified here; source CI does not certify this checkout. See the native scope notes in Development and the documentation index.

[Documentation index](../README.md) · [Configuration](CONFIGURATION.md) · [Contracts](CONTRACTS.md)

These are operator procedures for an already reviewed deployment. Examples below are instructions, not actions executed by the documentation audit. Run from the repository root; keep Windows commands headless and capture output. Status can write private snapshots. Health checks and activation contact external services; neither is an offline check.

## Deployment prerequisites

A clone or source archive needs separate provisioning: a compatible `runtime/mihomo.exe`, private `runtime/config.yaml`, its rule/provider/data assets, useful upstream credentials, reviewed hardware identities and addressing, and suitable Windows hotspot/ICS hardware. The public template and dummy credentials do not provide those assets.

Use Windows PowerShell 5.1 for WinRT hotspot code and install PowerShell 7 for supervisor/PAC launchers. Review paths before installation: the supervisor uses its own runtime directory; dispatch startup expects a bundled Windows Python under the user cache; optional WSL telemetry has its own distribution and project paths. Reusing this machine's configuration is not hardware provisioning. See [configuration](CONFIGURATION.md).

Only after that review, register startup as the intended interactive user through `autostart-on.bat`; it requests elevation and registers/starts recovery, hotspot and enabled cloud-tunnel tasks. `start-network.bat` ensures the supervisor, requests the registered hotspot task and enables the user proxy. Capture before/after state and application acceptance in an agreed maintenance window.

## Manual service recovery

Double-click `recover-services.vbs` in the project's root folder. It checks the Codex backend, OpenAI API, Bilibili’s homepage, page script, API and media CDN, YouTube and its image CDN, iCloud Notes and its sign-in script, and Lingoda's website, learner portal, vocabulary section and classroom. To inspect service and disk health from an existing PowerShell session, run `.\recover-services.ps1 -CheckOnly`. Both modes write `state/service-recovery/latest.log`. A launcher startup failure writes `launcher-error.log` in the same folder.

| Exit | Meaning |
|---|---|
| 0 | All fourteen proxy checks passed, the on-disk config and recovery checkpoint validated, and the Windows user proxy is selected. |
| 1 | Some access works. The log identifies the failed probe, proxy setting or cold-start configuration. |
| 2 | Every tested path failed, or recovery encountered a local error. Reconnect an uplink if all adapters are down, then run the launcher again. |
| 3 | Another recovery run holds the lock. Its result appears in the log. |

If the core is down, recovery can start it using local files. A missing or rejected YAML file can be restored from `state/service-recovery/last-good.yaml`. If that copy is damaged, recovery tries the previous verified checkpoint, `previous-good.yaml`. An invalid live file is saved beside the checkpoint. A validation timeout leaves the file in place. A port owned by another process or a controller that rejects both local credentials triggers direct service checks and preserves the proxy setting. A custom proxy or PAC also remains under its owner's control. The per-service checks measure HTTPS transport. An interrupted chat, stream or class may need to reconnect.

<a id="test-loss-of-both-aliyun-servers"></a>

### Test loss of the Los Angeles and Tokyo relays

Run `.\recover-services.ps1 -TestAliyunOutage`. Add `-Adapter 'WLAN'` to test one Windows adapter by name. The drill uses the installed routing policy, isolated loopback listeners, and fresh DNS on each available physical adapter. It excludes both regional endpoints, subscriptions and unbound remote proxies. Each listener runs the same HTTPS checks as manual recovery. An unplugged adapter is recorded as unavailable. The drill needs local Python 3 with PyYAML in Windows or WSL. Everyday recovery uses the provisioned local gateway files.

The drill writes a dated `aliyun-outage-*.json` file in `state/service-recovery`. Exit 0 means all tested adapter scenarios passed. Exit 1 means some service checks succeeded. Exit 2 means no service was confirmed or the drill encountered an error. Each row records the individual HTTP results. For Codex, the expected unauthenticated backend and API responses are 401. For iCloud Notes the check opens the public frontend. Opening a private note requires its Apple Account session.

On this gateway, YouTube can also use the existing Cloudflare WARP profile. WARP listens on loopback port 40000 in proxy mode. The helper on port 38467 resolves YouTube names using HTTPS DNS through that profile and passes the client's encrypted connection to the returned address. The supervisor and manual recovery can restart the enrolled helper. On a newly provisioned machine with the same profile and bundled Windows Python, `.\tools\Start-YoutubeWarp.ps1 -Enroll` enables it. Removing `state/service-recovery/youtube-warp.enabled` disables future automatic starts. The `windows-warp` drill row tests YouTube with WARP as its sole route. With multiple physical adapters up, Windows chooses the tunnel uplink. With exactly one physical adapter up, the drill also includes a healthy enrolled WARP profile in that adapter's scenario.

YouTube pages, thumbnails and streams prefer Tokyo Hysteria2 over WLAN, followed by Los Angeles Hysteria2 over `pisen_2026_03`. Lingoda’s classroom and presentation host use a dedicated group that starts on WLAN and checks its alternatives every 15 seconds. Recovery fetches the startup script advertised by the classroom and opens the public presentation WebSocket without joining a class. For the learner portal, `LINGODA-UPLINK` tests the vocabulary section through four routes every 20 seconds and keeps the current healthy route when another is within 150 ms. The account page, vocabulary pages and their data requests use the same learner hostname. The iCloud website prefers Los Angeles over `pisen_2026_03` and falls back to the existing iCloud routes. Apple’s shared sign-in and recovery scripts on `appleid.cdn-apple.com` use `ICLOUD-ASSETS`. The recovery form on `iforgot.apple.com` and the iCloud service subdomains use `ICLOUD`, which prefers WLAN. Manual recovery records the selected routes in its log.

## Command effects

| Entry point | Effect |
|---|---|
| `start-network.bat --check` | Capture local status; no external HTTPS acceptance probe |
| `start-network.bat` | Start/ensure core helpers, request hotspot task, enable user proxy |
| `repair-network.bat --dry` | Inspect managed adapter/repair state without applying repairs |
| `repair-network.bat` | Targeted names/address reconciliation, supervisor and proxy setup; requests elevation |
| `system-proxy-mode.bat` | Enable user proxy after controller response |
| `autostart-on.bat` / `autostart-off.bat` | Register/start versus disable future launches; see boundaries below |
| `stop-network.bat` | Stop matching toolkit engines/supervisor and disable user proxy |
| `fix-codex.bat --dry` / `fix-codex.bat` | Report / repair the Codex desktop app's private MSIX proxy store |

`start-all.bat` and `stop-all.bat` are aliases. `fixall.bat`, `fix-deepseek.bat` and `reset-network.bat` delegate to targeted repair rather than a global Winsock reset. Standard wrappers accept `--check`, `--dry` and compatibility `--noPause`; the system-proxy wrapper is separate. [Network.ps1](../../tools/Network.ps1) exposes `Start`, `Status`, `Repair`, `Stop`, `AutostartOn`, `AutostartOff` and `-DryRun`; logs go to `state/network-<Action>.log`.

`fix-codex.bat` repairs the Codex desktop app's private, virtualised proxy store, and it decides by mode before touching anything. Under a live managed proxy (loopback port listening and carrying an API response) the app's socket to that port and a store record for it are the expected path, so nothing is cleared; only a recorded proxy that no live path backs is treated as the modified-store trap. The classification is [CodexNetworkMode.ps1](../../tools/CodexNetworkMode.ps1); `--dry` reports and changes nothing, and a store held open by a running app is reported as unknown rather than clean.

Local snapshot examples (write diagnostic files; no repair):

```powershell
powershell.exe -NoProfile -NonInteractive -WindowStyle Hidden -File .\tools\Get-MihomoStatus.ps1
powershell.exe -NoProfile -NonInteractive -WindowStyle Hidden -File .\src\hotspot\Hotspot.ps1 -Action status
```

`Hotspot.ps1` also accepts `start`, `stop`, `restart`, `ensure`, `diag`, `watch`; `watch` supports `-IntervalSeconds` (default 15) and `-Minutes` (default 0, indefinite). Do not substitute a lifecycle action for observation on an active session.

## Stop and autostart boundaries

Autostart-off disables future task starts and backs up logon launchers; it does not stop already running processes. Stop matches this project's runtime engine path, including the auxiliary core, but does not necessarily stop its watcher. An enabled watcher may recreate its child. Plan coordinated auxiliary shutdown through its policy/task lifecycle before stopping cores when needed. A hostname/IP host-route tunnel is separate from the Windows user proxy.

Do not stop adapters, clear caches, reload all rules or restart trading/data terminals just because an application is slow. Inspect active owners and actual sockets first. Provider applications retain sole control over request allocation, protected keys and terminal recovery; this toolkit's diagnostics are not request permission.

## Health checks

This command contacts external endpoints and writes evidence:

```powershell
powershell.exe -NoProfile -NonInteractive -WindowStyle Hidden -File .\tools\Test-NetworkHealth.ps1 -Quick -Json
```

`-Quick` still sends probes; it skips an extra hotspot-address check. Other options include `-TimeoutSec` (15), `-WarnWindowMin` (15); `-FunctionsOnly` is used by offline tests. Exit codes are 0 healthy, 1 degraded, 2 unhealthy. Read individual checks and timestamps. A 401/403 can establish transport response without authenticated app usability. The curl helper uses `--ssl-no-revoke`, so this is not full certificate-revocation verification.

Recovery markers are accepted only for the same configuration hash, nonfuture time and recorded successful egress/application/sharing evidence. Historical log warnings remain; they are not erased to obtain a healthy verdict. Browser rendering, WebRTC, broker sessions and fresh provider data require their own acceptance.

## Routing changes

First preserve the current private YAML, relevant provider assets, selector state and source policy. Inspect actual ICS ownership and avoid generated provider members that conflict with a reserved shared link. `initialEligible` affects weights, not exclusion. Neither builder validates live throughput or preserves every manual exclusion.

Candidate preparation writes local files only; use an explicit private input and unique output directory:

```powershell
$review = Join-Path .\state ('policy-' + (Get-Date -Format 'yyyyMMdd-HHmmss-fff'))
New-Item -ItemType Directory -Path $review | Out-Null
$candidate = Join-Path (Resolve-Path $review).Path 'candidate.yaml'
python .\tools\Build-MultiWanConfig.py --input .\runtime\config.yaml --output $candidate
python .\tools\Attest-Config.py .\runtime\config.yaml $candidate
powershell.exe -NoProfile -NonInteractive -WindowStyle Hidden -File .\tools\Compare-ConfigPolicy.ps1 -TemplatePath .\runtime\config.yaml -DeployedPath $candidate
```

Review ordered rules, complete group membership, DNS, interface binding, exposure, retained credentials and egress dependency. Offline attestation is value-redacted review metadata; equality of explicit Theta rules is not effective-route proof. The full builder applies the legacy transform then the dispatch overlay. `AdaptiveDispatch.py --input ... --output ...` is the narrower overlay operation. Both require PyYAML; see [development](DEVELOPMENT.md).

Only after authorizing a live change, activation validates with the engine, creates backup/selector sidecar files under `state/jd-handoff/`, starts a 90-second guard and reloads the core:

```powershell
powershell.exe -NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File .\tools\Activate-Mihomo.ps1 -Candidate $candidate
```

The helper sets `LOCAL` to `DISPATCH` and checks Google, Lingoda, YouTube, Bilibili, iCloud Notes, the Codex backend and the OpenAI API. After acceptance it saves the validated candidate as `state/service-recovery/last-good.yaml` and keeps the preceding checkpoint as `previous-good.yaml`. `-PreferWindowsDirect` changes multiple additional groups; it is not a narrow domain edit. Saved selections can outlive member reordering. Reload is intended to retain existing connections but is not a guarantee of session continuity.

## Rollback

Activation error handling restores the prior file and attempts selector restoration. The detached guard restores after timeout only while its generation still owns the configuration and the expected hash matches; it refuses to overwrite a later configuration. Marker existence disarms it. Inspect the specific backup, sidecar and guard log rather than assuming every selector restore succeeded.

For later rollback, review the backup against subsequent changes, then pass that specific absolute backup path to `Activate-Mihomo.ps1 -Candidate` without broad preference flags. It creates another backup and runs acceptance again. Restoring old whole-config snapshots can erase newer application rules. A source/Git bundle excludes private deployment state and cannot serve as a runtime rollback.

## Troubleshooting

| Symptom | Evidence and interpretation |
|---|---|
| Core absent or port occupied | Supervisor log, process executable identity and port 7897 owner. A foreign listener suppresses another core launch. |
| Controller responds, app fails | User proxy settings, app proxy behavior, matched rule and actual connection chain; a listener is insufficient. |
| Provider connection disappears | Java-owned source port joined to controller flow, request receipt and both timestamps. Idle, CLOSE-WAIT or no joined flow alone does not prove a stuck terminal. |
| HTTP 472, 503 or other response | Preserve exact receipt/body hash; distinguish application empty/error from transport failure. Data/date/entitlement semantics belong to provider code. |
| One adapter slow | Completed, comparable transfers with errors and times; link speed and a small health response do not measure sustained capacity. |
| Adapter repair deferred | Guard reason, active TCP/UDP, shared hotspot, identity ambiguity and freshness. Deferral may be intentional. |
| Hotspot has no Internet | 5.1 hotspot status, actual shared uplink, DHCP/private address and logs; prefer evidence before requesting restart. |
| PAC unreachable | Port 8080, client-reachable host address, firewall and main proxy exposure. Advertised target is fixed and may not match your topology. |
| Nothing starts before logon | Boot adapter task differs from user logon supervisor/PAC/hotspot tasks. |
| Dispatcher or telemetry stale | Inspect its timestamp/PID/lock; a running main core does not prove a current observer. |

No guaranteed idle retry or passive operation can force a new upstream connection. Failover, reboot and unplug events may interrupt sessions. Scope live recovery to a known owner and maintenance window.

## Evidence locations

| Private path | Producer / interpretation |
|---|---|
| `state/gateway-status.json`, `state/last-boot-report.json` | Status/boot helpers; check capture time and hash |
| `state/status.json` | Dashboard collector snapshot; valid JSON does not imply freshness |
| `state/reboot-tests/`, `state/gateway-logon-runs/`, `state/gateway-hotspot-runs/` | Per-boot traces and startup/task transcripts, not guaranteed current state |
| `state/pac-server.log` | PAC requests and listener/bind errors |
| `runtime/mihomo.log`, `runtime/mihomo-supervisor.log` | Core routing/errors and lifecycle; may contain private destinations |
| `state/network-diagnostics/` | Passive captures and separate periodic external probe results |
| `state/hotspot.log`, `hotspot-state.json`, `hotspot-status.json` | Hotspot lifecycle/sharing snapshots |
| `state/adapter-recovery/` | Guard, stall and recovery decisions |
| `state/adaptive-dispatch/`, `state/native-theta/` | Allocation and passive telemetry; see [contracts](CONTRACTS.md) |
| `state/codex-cloud-tunnel/` | Auxiliary engine routes/config/status; may be stale |
| `state/jd-handoff/` | Private activation backups, selections and guard results |

Do not paste complete private configs, process arguments, provider URLs or raw logs into public documentation.

## Offline cache migration

`etag-support: false` prevents new ETag writes; historical keys can remain in a cache database. [cache-sanitize](../../tools/cache-sanitize/main.go) operates only on an offline snapshot, backs up credential-bearing keys to a new explicit private JSON file, copies other buckets/sequences into a new output, and refuses a held writer lock. It does not replace its input or stop services.

Example, run from `tools/cache-sanitize` with Go installed; all paths must differ and outputs must be new:

```powershell
go run . -input C:\Private\cache-offline.db -output C:\Private\cache-clean.db -credential-backup C:\Private\subscription-credentials.json
```

The backup is sensitive. Verify privacy and restorability before a separately planned cache replacement. Do not operate against an active cache or delete candidate data as documentation validation. The tool does not rotate credentials or upload files.
