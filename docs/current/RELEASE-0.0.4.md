# Toolkit 0.0.4

- Source bundles built from a Git checkout include tracked source paths. Validation requires each payload file to have exactly one manifest entry and verifies every SHA-256 checksum.
- Network health history uses atomic writes and serializes report retention across concurrent checks. Each report records the UTC interval, elapsed time, probe options and exit status alongside the check results. It keeps up to 60 reports and leaves unrelated files in the history directory in place.
- The continuous diagnostics summary prints the captured HTTP status and timing fields alongside the curl exit status and any timeout error.
- The PAC server reads the active rules file relative to its checkout so it also works from other installation paths. The generated copy is recorded under `state/`.
- The published development guide documents extraction validation and staging new files before packaging. The operations guide documents headless health checks and local diagnostic reports.

See the [development guide](DEVELOPMENT.md#packaging-and-ci) for offline release checks and the [operations guide](OPERATIONS.md#health-checks) for live network verification.
