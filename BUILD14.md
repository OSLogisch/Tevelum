# Tevelum Build 14

Base `d21759b9c939bf6efdf8e47ac57037fad4e13cca`. Branch `build-14`. Use the production CloudWorkspace and Build 13 visual baseline. Keep Main untouched. Reuse suitable components from `9e1e6d9` selectively.

| Step | Acceptance criteria |
| --- | --- |
| 1 | Retain native Telegram topics as main folders and virtual subfolders. |
| 2 | Per-vault encrypted persistent catalog. Show the last sync immediately after unlock, also offline. Durable incremental sync shared by automatic sync, the permanent button and pull-to-refresh. Process new, changed and independently confirmed deletions. Fetch media on demand. Incomplete queries preserve the last verified state. |
| 3 | Multi-select files and folders. Copy or move complete trees and batches. Prefer metadata operations inside a topic. Verify cross-topic transfers before unlinking sources. Synchronized trash, restore, purge and empty trash. Protect shared/referenced payloads and foreign Telegram documents. |
| 4 | Display, identify and import direct Telegram documents. Distinguish plain, externally encrypted and unreadable files. Encrypt in place logically, remove originals only after verification and explicit consent. Persistent cross-device journal with resumable, idempotent transfers. Retain TVL format and integrate with catalog, gallery, previews and trash. Avoid duplicate payloads and orphans. |
| 5 | Encrypted snapshots include entries and folders, direct documents, profile, sync state, tombstones and transfer state. Restore snapshot plus delta and retain two valid recovery chains. Encrypted persistent offline actions and prepared uploads resume after unlock/reconnect. Stable IDs and conflict resolution preserve data through retries and restarts. Preserve Build 13 partial and complete .tvli recovery. |
| 6/6.1 | SQLCipher and validated migration. Indexed search, sorting, lazy keyset paging at 100,000 files. Persistent encrypted file and thumbnail caches. Bounded parallel resumable uploads/downloads and bounded-memory streaming above 4 GiB. Prune metadata only after verified recoverable snapshots. Minimize network, memory and local copies. |

Keep existing navigation, gallery, transfers, settings, vault/auth/recovery and backup flows, keys, Telegram sessions and file formats. Extend Build 13 UI only where necessary. Run synthetic functional, regression, offline, restart, recovery, conflict, migration, security and scale tests. Compare UI with Build 13 and verify Android and Windows. Build a single final production IPA for iPhone and iPad compatible with SideStore and regular Telegram servers. Deliver download, exact commit, SHA-256, tests and remaining verification limits. Never test destructive actions against user data.
