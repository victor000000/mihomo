# Mihomo native networking toolkit

Toolkit **0.0.4** manages Windows proxy startup, adapter recovery, Mobile Hotspot/ICS, policy generation and local diagnostics. The Mihomo engine is a separate dependency with its own version. The toolkit uses native Windows networking. The hotspot can retain the `HypoMux` SSID from earlier deployments.

A fresh clone or source ZIP can run the documentation check offline. From the repository root with Python 3.12 installed, run `python tools/Check-Docs.py`. For the full test suite, follow the [development setup](docs/current/DEVELOPMENT.md#dependency-bootstrap). To run the gateway, first supply the engine, private configuration and rule assets described in [deployment prerequisites](docs/current/OPERATIONS.md#deployment-prerequisites). Keep the existing deployment configuration separate from the public template.

## Choose a workflow

| Goal | Canonical guide |
|---|---|
| Understand traffic paths, ownership and failure boundaries | [Architecture](docs/current/ARCHITECTURE.md) |
| Review policy files, defaults and exposure | [Configuration](docs/current/CONFIGURATION.md) |
| Start, inspect, repair or recover a provisioned machine | [Operations](docs/current/OPERATIONS.md) |
| Understand allocation and health hysteresis | [Dispatch](docs/current/DISPATCH.md) |
| Interpret dashboard/API, logs and configuration fingerprints | [Contracts and provenance](docs/current/CONTRACTS.md) |
| Install test dependencies, run CI-equivalent checks or package source | [Development](docs/current/DEVELOPMENT.md) |
| Review release changes | [0.0.4 release notes](docs/current/RELEASE-0.0.4.md) |

On a provisioned machine, run `.\start-network.bat --check` from the repository root in Windows PowerShell to capture local status. `.\start-network.bat` starts helpers, requests the enabled `MihomoHotspot` task and enables the signed-in user’s system proxy after controller readiness. See [startup and recovery](docs/current/OPERATIONS.md#stop-and-autostart-boundaries) before using it after disabling autostart.

Proxy-aware applications enter the mixed proxy on port 7897. The published template binds it to loopback. Native applications that bypass the proxy continue to follow Windows routing. ICS clients use one shared uplink unless their applications explicitly use a reachable proxy/PAC. A separate optional cloud-only tunnel installs destination host routes. See the architecture guide before treating a healthy browser request as evidence for every application.

Failover helps new connections after detection. It does not preserve a TCP session whose path disappeared, bond one connection across adapters, or establish authenticated application success. Unit tests and CI validate source behavior with fixtures; deployment and hardware acceptance are separate work.

[Documentation inventory](docs/README.md) · [Contributing](CONTRIBUTING.md)
