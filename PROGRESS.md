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
- In progress: production wiring of indexed sync, snapshots after partial/full .tvli loss, UI operations, direct Telegram documents, cross-device transfer recovery and guarded purge. Some changes are in the worktree ahead of their scoped commits.
- UI baseline: Build 13 had 252 Flutter tests pass and seven official screenshots reproduced pixel-identically. Build 14's first comparison differed only in the folder sync button and the gallery access label. Final rerun pending.
- Linux SDK `/workspace/tevelum-flutter`, `PUB_CACHE=/workspace/tevelum-pub-cache`, `TEVELUM_SQLCIPHER_LIBRARY=/workspace/scratch/tevelum-build14/libsqlcipher.so`. Flutter tests can need escalated localhost to run.
- Final gates: cross-device and recovery integration, full regression, Android/Windows, device/SideStore verification and one final production IPA. Build 14 has not been released.
