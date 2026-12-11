# Build 14 progress

## Baseline

- Build 13 `d21759b9c939bf6efdf8e47ac57037fad4e13cca` fetched and checked out in `/workspace/Tevelum-build14` on `build-14`. Reference `9e1e6d9` in `/workspace/Tevelum`.
- Preserve the production `CloudWorkspace → CloudFiles/CloudGalleryPane → CloudVaultSession → CloudSync → CloudTree` entry points. Requirements in [BUILD14.md](BUILD14.md).
- Build 13 recovery checks the selected topic independently, inspects missing metadata documents and rebuilds from surviving authenticated history/manifests. Require the same proofs with the persistent catalog. Do not infer deletions from query omissions.

## Work and verification

- `aa2fefd` SQLCipher packaging/migration. 37 targeted suites passed, plus Linux ABI and 23 iOS packaging checks. Actual native builds are pending.
- `b932dd2` persistent SQL catalog and indexed paging. Seven targeted tests passed, including 100,005 entries, restart, wrong key and rollback.
- `a9cab15` encrypted queue and `7ca59a6` integration tests. 17 targeted offline, restart, recovery and conflict checks passed before the latest recovery integration.
- `4b35b34` authenticated persistent thumbnail cache. Two cache tests passed.
- `1b410fd` streaming snapshots, independent recovery-chain verification and exact-digest metadata compaction. Three snapshot tests passed.
- `85681f8` durable authenticated transfers, bounded streaming, encrypted file cache and ownership-checked payload reclamation. Opt-in simulated upload and restore above 4 GiB passed on Linux.
- `ce2e1a4` production file and gallery actions, multi-selection, trash and queue UI. `1fe0eb4`, `4a89882`, `c3ff859` integrate catalog sync, direct documents and conversion consent, offline replay and snapshot recovery across index loss and device replacement.
- Build 13 comparison reproduced five of seven captures exactly. The two differences are the permanent folder sync control (483 pixels) and the gallery access label (1,007 pixels).
- Local verification includes 47 TVL core, 13 reference format and 23 IPA packaging tests. The combined Flutter regression includes synthetic 100,005-entry paging, the opt-in >4 GiB transfer, original retention/consent, migration and offline/recovery fixtures.
- Android and Windows workflow runs at the platform-equivalent ancestor `1fe0eb4`: [Android](https://github.com/OSLogisch/Tevelum/actions/runs/48707730936), [Windows](https://github.com/OSLogisch/Tevelum/actions/runs/48707730527).
- Linux SDK `/workspace/tevelum-flutter`, `PUB_CACHE=/workspace/tevelum-pub-cache`, `TEVELUM_SQLCIPHER_LIBRARY=/workspace/scratch/tevelum-build14/libsqlcipher.so`. Flutter tests can need escalated localhost. Logs in `/workspace/scratch/build14-*.log`.
- Release gates pending: final regression and native workflow outcomes; actual SideStore installation, production Telegram/account use and destructive cross-device checks need dedicated devices and disposable accounts. Managed payload revocation also requires an authenticated ownership receipt; historic or externally shared payloads without provenance are retained.
