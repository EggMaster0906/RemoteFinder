# RemoteFinder

English | [繁體中文](README.zh-TW.md)

RemoteFinder is a native SFTP file browser for macOS. It reads the host aliases in your `~/.ssh/config`, so you can open remote folders, press Space to preview files, and drag files to and from Finder.

The app interface and the project documentation are currently in Traditional Chinese only.

## Features

- Browse remote folders with sortable columns, a breadcrumb bar, and back/forward history. On Windows hosts, you can also switch drives.
- Pin the hosts you use most to the sidebar, or add shortcuts to remote folders.
- Preview files with Quick Look, or double-click to open a read-only copy in the default app.
- Drag files and folders between Finder and RemoteFinder. The transfer panel shows progress and lets you cancel transfers or retry failed ones.
- Create folders, rename items, delete items after confirming, and copy remote paths. Deletion is permanent.
- Open a terminal session in the current remote folder. RemoteFinder uses Ghostty if it is installed, and the macOS Terminal otherwise.

## Requirements

- macOS 26 or later.
- A remote host with SFTP enabled, and an alias in `~/.ssh/config` that resolves to a reachable address, a user name, and an `IdentityFile`.
- An Ed25519 private key without a passphrase. Password login, passphrase-protected keys, and ssh-agent are not supported.

RemoteFinder checks each host key against `known_hosts` when it connects. If a host key is unknown, compare the fingerprint shown on screen before you trust it. RemoteFinder keeps trusted keys in its own list and never writes to `~/.ssh`.

## Install

1. Download the DMG from the [latest release](https://github.com/EggMaster0906/RemoteFinder/releases/latest).
2. Open the DMG and drag RemoteFinder to Applications.
3. Open RemoteFinder. The app is ad-hoc signed and not notarized by Apple, so macOS blocks it the first time. To allow it, go to System Settings → Privacy & Security and click Open Anyway.

## Build from source

You need Xcode 27.3 (Swift 6.3) and [XcodeGen](https://github.com/yonaskolb/XcodeGen). Generate and open the project from the repository root:

```sh
xcodegen generate
open RemoteFinder.xcodeproj
```

In Xcode, select the `RemoteFinder` scheme and run it.

To build an installer, run `./scripts/make-dmg.sh` from the repository root. Then open `build/RemoteFinder-<version>.dmg` and drag the app to Applications. The app is ad-hoc signed and not notarized.

## Tests

Run the unit tests from the repository root:

```sh
(cd Packages/RemoteKit && swift test)
```

The integration tests need Docker Compose. The test SSH server listens only on `127.0.0.1:2222` and uses test keys that the setup script generates in `docker/keys/`.

```sh
./docker/setup.sh
docker compose -f docker/compose.yaml up -d --build
(cd Packages/RemoteKit && RUN_INTEGRATION=1 swift test)
docker compose -f docker/compose.yaml down
```

For the architecture, feature specifications, progress, and decision records, see the [development plan](docs/DEVELOPMENT_PLAN.md) (in Traditional Chinese).

## License

RemoteFinder is released under the [MIT License](LICENSE). See [THIRD_PARTY_NOTICES.txt](THIRD_PARTY_NOTICES.txt) for the third-party software it uses and their licenses.
