# Native documentation review — 2026-11-07

Canonical root/index/current guides and the HTML design page were revised to remove stale topology claims, broken publication navigation, mixed live/template listener defaults, duplicate old speed narratives and unclear command effects. New contracts describe the actual snapshot API, fingerprints and passive observer/provider boundary. Original canonical guide prose is preserved privately under state/docs-review-20261107/native-before for review; no deployment assets were changed.

This is the native workspace record, distinct from the sanitized publication audit. All dated task and verification records retain original dates/content; private HANDOFF context is not exported. The source-publication checkout supplies clean-source checks and CI acceptance. This native working tree still has unrelated implementation changes and does not contain the published Test-SourceBundle helper; that example is explicitly source-publication-only here. Pre-existing native template/audit failures are not cleared by documentation work.

Validation covers canonical inline local Markdown links/anchors with explicit --current-only scope, safe CLI help and comparisons, source parameter/default inspection and the documentation HTML surface. The default checker includes dated records; historical missing retired-source links are reported separately rather than rewritten as current operating instructions. It does not fetch external links, execute operations or validate runtime data.

No network probes, controller/terminal status requests, restart, deployment, trade, protected acquisition or data deletion was performed for this audit. Hardware state, private receipts and historical throughput/provider outcomes were not reverified.

Executed review: canonical checker 12 documents/85 references passes; full native root/docs scan also reports zero local link/anchor errors. Published-source 68 Python tests, seven dashboard tests and both-engine repository audits pass. Native pre-existing implementation/secret-audit differences remain separate and were not claimed fixed.

## Final review and task closure

After the user's second review request, the previously uncommitted diagnostic compatibility and recovery-time changes were reconciled byte-for-byte with the approved public source and committed locally as 3cdc5c1. This imports only the three reviewed native prerequisites (diagnostics, recovery health helper and its tests); it does not export private history or change the public tree. Seven focused recovery tests pass in both PowerShell engines; staged secrets and whitespace checks pass. Canonical native docs are committed as c58b20c. No task-made edits remain uncommitted; unrelated pending source/private history remains outside these commits. The earlier release record's uncommitted status describes its earlier checkpoint and is superseded by this closure.
