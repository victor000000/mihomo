# Development and CI

[Documentation index](../README.md) · [Contributing](../../CONTRIBUTING.md)

## Source map and platform requirements

Root wrappers preserve operator entry points. `src/NetStack/` owns shared policy/state/recovery helpers; `src/hotspot/` owns WinRT/ICS operations; `src/dashboard/` and `web/` own the local collector/server/UI. `tools/` contains generation, activation, diagnostics and scheduling helpers. `runtime/mihomo-supervisor.ps1` is source; other runtime assets are private deployment inputs.

CI uses Windows PowerShell 5.1 and PowerShell 7, Python 3.12 on Windows/Linux, Node 22, and Go selected from `tools/cache-sanitize/go.mod` (minimum 1.23). PyYAML is pinned in [requirements.txt](../../tests/requirements.txt); Pester is pinned to 5.5.0 in [Dependencies.psd1](../../tests/Dependencies.psd1). Native Windows is required for Pester/WinRT behavior; Linux alone cannot certify it. Passive observer tests depend on Linux `fcntl` and are explicitly skipped on native Windows.

## Dependency bootstrap

From the repository root in Windows PowerShell, install the pinned dependencies. The first run needs access to PowerShell Gallery and the Python package index. Set up Git for Windows when building from a Git checkout, and put Node 22 on `PATH` for dashboard and archive checks.

```powershell
powershell.exe -NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File .\tools\Initialize-TestEnvironment.ps1
python -m venv .tools/python
$env:Path = (Resolve-Path .\.tools\python\Scripts).Path + ';' + $env:Path
python -m pip install -r tests/requirements.txt
```

Keep this PowerShell session for validation, or put the same virtual environment first on `PATH` in the next session. The archive validator invokes `python` and `node` by name. Both PowerShell engines use Pester 5.5.0 from `.tools/Modules`. For the Go job, populate the module cache once with `go -C tools/cache-sanitize mod download` before disconnecting.

## Checks and tests

All commands below are offline with dependencies present; tests use fixtures/mocks and temporary files. Run from the root:

```powershell
python tools/Check-Docs.py
powershell.exe -NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File .\tools\Invoke-RepoChecks.ps1 -Quiet
pwsh -NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File .\tools\Invoke-RepoChecks.ps1 -Quiet
powershell.exe -NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File .\tests\Run-Tests.ps1 -CI
pwsh -NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File .\tests\Run-Tests.ps1 -CI
python -m unittest discover -s tests/gateway -p "test_*.py"
node --test tests/web/dashboard.test.cjs
```

From the repository root, run `go -C tools/cache-sanitize test ./...` to exercise synthetic databases. `go -C tools/cache-sanitize run . -h` prints the CLI options.

Pester excludes `Machine` by default. `-IncludeMachine` explicitly opts into machine-dependent operations and is not part of source CI. Use `-Path` for focused files/directories, `-Verbosity Detailed` for diagnosis and `-ResultsPath` for unique artifacts. The runner rejects missing dependencies, empty discovery, container/setup errors and missing XML. Per-engine results go under `artifacts/test-results/`; do not race two runs targeting the same result path.

Repository audits cover PowerShell syntax, secrets, HTML structure and control characters. Inspect skipped checks and exit status; no gate should be waived just to turn CI green. The [Markdown checker](../../tools/Check-Docs.py) validates inline local links/anchors in root Markdown and `docs/`, excluding fenced examples. It neither fetches external URLs nor checks reference-style links or HTML; review those manually. Its fixture tests are included by Python discovery. `--current-only` explicitly narrows review to root/index/current guides when assessing a native workspace with historical records; it does not replace the all-document default in publication CI.

## Safe configuration examples

The public template supports a read-only comparison. The multi-WAN and dispatch fixtures exercise generation with synthetic inputs, including the missing-transport error path. These commands also work from a fresh clone with the Python dependencies installed.

```powershell
python tools/Attest-Config.py config/mihomo-config.template.yaml config/mihomo-config.template.yaml
python -m unittest discover -s tests/gateway -p "test_multiwan.py"
python -m unittest discover -s tests/gateway -p "test_adaptive_dispatch.py"
python tools/Attest-Config.py --help
python tools/Build-MultiWanConfig.py --help
python tools/AdaptiveDispatch.py --help
```

Do not run `AdaptiveDispatch.py --once` as an offline smoke test: it queries the local controller and can change selectors. Candidate generation writes output files; activation, health checks, startup and repairs belong to [operations](OPERATIONS.md), not documentation checks.

## Packaging and CI

```powershell
pwsh -NoProfile -NonInteractive -WindowStyle Hidden -File .\tools\Build-SourceBundle.ps1
pwsh -NoProfile -NonInteractive -WindowStyle Hidden -File .\tools\Test-SourceBundle.ps1
```

The builder writes `artifacts/mihomo-toolkit.zip` by default. Use `-OutputPath` for another destination and `-Force` to replace an existing file. From a Git checkout, it packages tracked source paths using their working-tree contents. Stage new source files before building and check the diff before packaging for publication. From an extracted source tree, the builder uses the maintained source inventory.

The archive includes `VERSION` and `source-manifest.json` with a SHA-256 hash for each payload file. The validator reads `artifacts/mihomo-toolkit.zip` under `-RepositoryRoot`, verifies the version, exact file list, hashes and required policies, then runs repository audits, Pester, Python and dashboard checks in a temporary extraction. It copies the pinned Pester installation from that repository root and writes `artifacts/test-results/source-export-7.xml` there. Use the default ZIP path in a disposable release checkout to validate the file you intend to publish.

[CI](../../.github/workflows/ci.yml) runs both PowerShell engines, Python and Go on Windows/Linux, and dashboard tests; the PowerShell 7 job validates the source archive. It explicitly bootstraps dependencies, uploads result XML and publishes a sanitized source artifact. Repository permissions are read-only. There is no automated deployment/CD target and no live application acceptance test.

## Release handoff

1. Prepare an isolated checkout. Match [VERSION](../../VERSION), the README and the [toolkit release notes](RELEASE-0.0.4.md). Stage the intended new source files. Review both `git diff --cached` and `git diff` because packaging reads the working copy of tracked files. Keep private runtime configuration, health reports and local receipts outside the release.
2. Run the checks above and build and validate the source ZIP from that checkout. For a repeat build in the same checkout, pass `-Force` to `Build-SourceBundle.ps1` to replace the previous archive, then rerun the validator. Its XML and the per-engine XML are written under `artifacts/test-results/`.
3. Give the release owner the reviewed revision and validation summary. CI uploads the source ZIP as `mihomo-toolkit-source`. Publishing a GitHub release or deploying to a gateway is a separate owner action. A previous validated ZIP restores toolkit source. Use the [operations recovery steps](OPERATIONS.md#rollback) for private gateway state.
