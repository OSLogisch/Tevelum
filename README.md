<div align="center">
  <img src="https://raw.githubusercontent.com/OSLogisch/Tevelum/4e036133286ab51d18b449e6d9eb5bf09fc727a8/ios/Runner/Assets.xcassets/AppIcon.appiconset/Icon-App-1024x1024@1x.png" width="112" alt="Tevelum app icon">

  <h1>Tevelum</h1>

  <p><strong>Your files. Your vault. Your keys.</strong></p>
  <p>A local-first, encrypted file manager with optional Telegram-backed storage.</p>

  <a href="https://github.com/OSLogisch/Tevelum/tree/build-14"><img alt="Build 14 preview" src="https://img.shields.io/badge/preview-Build%2014-B7F34A?style=flat-square&labelColor=202124"></a>
  <img alt="Flutter" src="https://img.shields.io/badge/Flutter-3.41.6-02569B?style=flat-square&logo=flutter">
  <img alt="Platforms: iOS, iPadOS, Android and Windows" src="https://img.shields.io/badge/platforms-iOS%20%7C%20iPadOS%20%7C%20Android%20%7C%20Windows-555?style=flat-square">
  <a href="https://github.com/OSLogisch/Tevelum/actions/workflows/verify.yaml"><img alt="Verification workflow for Build 14" src="https://github.com/OSLogisch/Tevelum/actions/workflows/verify.yaml/badge.svg?branch=build-14"></a>

  <p><a href="#downloads">Downloads</a> · <a href="#features">Features</a> · <a href="#how-it-works">How it works</a> · <a href="#security--privacy">Security</a> · <a href="#development">Development</a></p>
</div>

---

Tevelum turns a private Telegram forum into a structured file workspace, while keeping the encryption and recovery of your TVL archives independent of your Telegram login. Organize files in folders, browse galleries and access locally cached information even when you are offline.

> [!IMPORTANT]
> Tevelum is in active development, not a stable backup product yet. The feature overview below describes the **Build 14 preview** on the [`build-14` branch](https://github.com/OSLogisch/Tevelum/tree/build-14). The default `main` branch is an older baseline with Telegram live access disabled. Keep independent backups of important files.

## Downloads

**Build 14 · v0.1.0+14 — development preview**

| Platform | Package | Installation |
| :--- | :--- | :--- |
| iPhone & iPad | [Unsigned IPA artifact](https://github.com/OSLogisch/Tevelum/actions/runs/48708960858/artifacts/16486261745) | [SideStore guide](https://github.com/OSLogisch/Tevelum/blob/build-14/docs/INSTALLATION.md#mit-sidestore-installieren) |
| Android | [Unsigned APK artifacts](https://github.com/OSLogisch/Tevelum/actions/runs/48712822220/artifacts/16489310869) | [Android guide](https://github.com/OSLogisch/Tevelum/blob/build-14/docs/INSTALLATION.md#android) |
| Windows x64 | [Portable ZIP artifact](https://github.com/OSLogisch/Tevelum/actions/runs/48707730527/artifacts/16486199812) | [Windows guide](https://github.com/OSLogisch/Tevelum/blob/build-14/docs/INSTALLATION.md#windows-x64) |

GitHub Actions artifacts require a GitHub login and expire. There is no published GitHub Release yet. Check the supplied checksums and build metadata before installation.

The Android and [Verify](https://github.com/OSLogisch/Tevelum/actions/runs/48708877920) workflows succeeded at Build 14 commit [`4e03613`](https://github.com/OSLogisch/Tevelum/commit/4e036133286ab51d18b449e6d9eb5bf09fc727a8). The iOS artifact is available, but its [workflow](https://github.com/OSLogisch/Tevelum/actions/runs/48708960858) was cancelled; a complete successful run is not confirmed. The Windows package is from the earlier Build 14 commit [`1fe0eb4`](https://github.com/OSLogisch/Tevelum/commit/1fe0eb4d0782450057f92aa77335aeea57e6debd). Physical-device and live-account acceptance remain open.

[All builds and CI runs](https://github.com/OSLogisch/Tevelum/actions) · [Releases](https://github.com/OSLogisch/Tevelum/releases) · [Build 14 progress](https://github.com/OSLogisch/Tevelum/blob/build-14/PROGRESS.md)

## Features

| | |
| :--- | :--- |
| **Encrypted vaults** | Separate recovery codes, encrypted TVL archives and local encrypted catalogs. |
| **Cloud file management** | Private Telegram forums, native topics as top-level folders and virtual subfolders. |
| **File organization** | Multi-selection, copy, move, trash and restore, including cross-topic operations with verification. |
| **Gallery** | Browse images and videos with on-demand media loading and an encrypted thumbnail cache. |
| **Offline-first workflow** | Last synchronized catalog, incremental sync and persistent offline actions. |
| **Resumable transfers** | Fragmented uploads and downloads, authenticated transfer state and bounded-memory streaming. |
| **Direct documents** | Recognize existing Telegram documents and offer conversion to encrypted storage with explicit consent. |
| **Backup & recovery** | Encrypted snapshots, portable TVL archives and recovery paths independent of the original device. |

These capabilities are under development; see the [Build 14 acceptance criteria](https://github.com/OSLogisch/Tevelum/blob/build-14/BUILD14.md) and [verification progress](https://github.com/OSLogisch/Tevelum/blob/build-14/PROGRESS.md) for limitations.

## Interface

A responsive Flutter workspace for phones, tablets and desktop, with file browsing, galleries, transfers and vault management.

[View the Build 14 UI test run](https://github.com/OSLogisch/Tevelum/actions/runs/48708877920) · [Download the actual UI screenshots (ZIP)](https://github.com/OSLogisch/Tevelum/actions/runs/48708877920/artifacts/16485168170)

## How it works

```mermaid
flowchart LR
    A[Your files] --> B[Tevelum vault]
    B --> C[Encrypted TVL archives]
    C --> D[Private Telegram forum]
    B --> E[Encrypted local catalog]
    C --> F[Offline recovery]
    G[Recovery code] --> F
```

1. Create a vault and store its recovery code safely.
2. Add files locally or connect a private Telegram forum in a supported preview build.
3. Organize files in topics and folders; Tevelum encrypts files archived in its TVL format.
4. Restore a complete TVL archive using its manifest, fragments and recovery code, even without a Telegram session if the archive is available locally.

## Security & privacy

- TVL uses client-side authenticated encryption with libsodium; Zstandard is used for compression where appropriate.
- Telegram is a transport and storage layer, not the holder of your vault recovery key.
- Existing direct Telegram documents are **not automatically encrypted** merely because they appear in Tevelum.
- File contents archived in TVL and transport metadata are different: Telegram can still observe account and message metadata.
- Build 14 introduces SQLCipher-backed catalogs and encrypted persistent caches. The [test and acceptance record](https://github.com/OSLogisch/Tevelum/blob/build-14/PROGRESS.md) describes what has and has not been verified.
- Keep recovery codes and complete TVL archive sets separately. Do not use Tevelum as the only copy of irreplaceable data.

Tevelum is an independent project and is not affiliated with Telegram. No independent security audit is claimed.

[Recovery guide](docs/RECOVERY.md) · [Technical specification](MASTERPLAN.md)

## Development

Tevelum uses **Flutter / Dart**, **TDLib**, **libsodium**, **Zstandard** and, in Build 14, **SQLCipher**.

To explore the Build 14 source:

```bash
git clone --branch build-14 https://github.com/OSLogisch/Tevelum.git
cd Tevelum
flutter pub get --enforce-lockfile
flutter analyze
flutter test
```

Use Flutter 3.41.6 / Dart 3.11.4. Native builds and some tests require additional platform libraries and setup; follow the [installation and build documentation](https://github.com/OSLogisch/Tevelum/blob/build-14/docs/INSTALLATION.md).

| Directory | Purpose |
| :--- | :--- |
| `lib/` | Flutter application and workspace |
| `packages/tvl_core/` | Portable TVL archive implementation |
| `native/` | Native libraries and platform build recipes |
| `test/`, `integration_test/` | Unit, widget and integration tests |
| `docs/` | Installation, recovery and technical documentation |

## Documentation

| Guide | Description |
| :--- | :--- |
| [Installation](docs/INSTALLATION.md) | Platform setup and native build instructions for main |
| [Recovery](docs/RECOVERY.md) | Restore TVL files and manage recovery codes |
| [Transfer journal](docs/TRANSFER-JOURNAL.md) | Resumable Telegram transfers and integrity checks |
| [Benchmarks](docs/BENCHMARKS.md) | Performance and test methodology |
| [Build 14 plan](https://github.com/OSLogisch/Tevelum/blob/build-14/BUILD14.md) | Current preview scope and acceptance criteria |
| [Build 14 progress](https://github.com/OSLogisch/Tevelum/blob/build-14/PROGRESS.md) | Implementation, tests and remaining release gates |

Most detailed documentation is currently in German.

## Feedback

Found a bug or have an idea? [Open an issue](https://github.com/OSLogisch/Tevelum/issues/new). Include the platform, build or commit, steps to reproduce and expected behavior. Never attach recovery codes, credentials, private Telegram data or unredacted logs.

## License

The repository does not currently declare a project-wide license. Third-party dependencies have their own terms; see the respective native build documentation. Do not assume the source is licensed for redistribution.

---

<div align="center">
  <sub>Tevelum · Local-first file management, built around portable encrypted archives.</sub>
</div>
