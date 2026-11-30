# Self-hosted sync

This fork syncs the library — favorites, Continue Watching, followed shows and titles, subscriptions,
the sources you pinned, hid or ordered — through a private HTTPS key-value server instead of iCloud.

`CloudSync` and its ledger are untouched: the only change is which `CloudValueStore` the app hands it.
`Sources/TVCore/ServerSyncStore.swift` implements that protocol over HTTP; `App/Store.swift` picks it
once, in `ServerSyncStore.preferred()`.

## What the server is

`yingxia-sync`: one blob per key, one ETag per blob, four endpoints. It never interprets the bytes — the
app's ledger already decides which copy of an item is newer, so the server only has to be a correct
read-modify-write store.

| Request | Answer |
| --- | --- |
| `GET /v1/keys` | every key with its current ETag |
| `GET /v1/kv/<key>` | the blob and its `ETag`, or 404 |
| `PUT /v1/kv/<key>` with `If-Match: <etag>` (or `If-None-Match: *`) | 204 and the new `ETag`; 412 when another device got there first; 428 without a precondition |
| `GET /v1/health` | `{"ok":true}`, no token needed |

Every request but health carries `Authorization: Bearer <token>`.

A 412 is not an error the user sees: the app reads the copy that won, merges it, and writes again.

## Build

The two build settings carry the server into the app (`project.yml` → Info.plist keys
`YingxiaSyncServer`, `YingxiaSyncToken`). Empty settings mean iCloud, exactly as upstream, so a build
made without them behaves like an ordinary Yingxia build.

The shortest path is one command, which checks the toolchain first (Xcode, XcodeGen, Maven, JDK 19, disk
space), builds the runtimes and frameworks, then compiles unsigned with the server baked in:

```sh
git clone https://github.com/AoAoAoLion/tvbox-silicon.git && cd tvbox-silicon
git checkout selfhost-sync

SYNC_SERVER=https://mydom547.mooo.com/yx-sync \
SYNC_TOKEN=<token from the password manager> \
Scripts/build-self.sh tvOS        # or iOS, or macOS
```

It ends by naming the built `.app`. Then open `TVBox.xcodeproj`, add `SYNC_SERVER` / `SYNC_TOKEN` as
User-Defined settings, pick your team and Run to the device — the unsigned build exists to prove the
tree compiles before signing.

By hand instead:

```sh
git clone https://github.com/AoAoAoLion/tvbox-silicon.git
cd tvbox-silicon
git checkout selfhost-sync

export JAVA_HOME="$(/usr/libexec/java_home -v 19)"
Scripts/build-java-host.sh
Scripts/build-script-host.sh
Scripts/build-python-host.sh
Scripts/build-apple-ffmpeg.sh
Scripts/build-apple-libass.sh
xcodegen generate

# Apple TV, installed straight from Xcode:
xcodebuild -project TVBox.xcodeproj -scheme TVBox-tvOS \
  -destination 'platform=tvOS,id=<TV UDID>' \
  SYNC_SERVER=https://mydom547.mooo.com/yx-sync \
  SYNC_TOKEN=<token from the password manager> \
  -derivedDataPath build/DerivedData-tv build install
```

In Xcode itself, add `SYNC_SERVER` and `SYNC_TOKEN` as User-Defined settings on the target instead of
passing them on the command line. `-qaSyncServer` / `-qaSyncToken` in UserDefaults override both, which
is the quickest way to point a Mac build at a test server.

The build needs **no iCloud entitlement**, so a free Apple account signs it. Signature life is unchanged:
7 days free, up to a year with a paid Apple Developer Program membership.

## Toolchain (measured, 2026-11-29)

The tree needs a current SDK, not just any Swift 6 compiler:

| Xcode | Swift | Result |
| --- | --- | --- |
| 16.4 on macOS 15 | 6.1.2 | builds TVCore, tests pass |
| 16.2 (Sonoma's maximum) | 6.0.3 | ~1,200 errors in upstream files |
| 16.0 | 6.0 | same |

The failures are in upstream code (`BilibiliCast.swift`, `Agent/AgentCore.swift`, the WebKit delegate
signatures and `@Observable` macro expansion), not in the sync change. So: **macOS 15.3 or later plus
Xcode 16.4 or later**. Sonoma caps at Xcode 16.2 and therefore cannot build this project at all.

## Check that it works

On the server, list what the devices have stored:

```sh
YX_TOKEN=$(cat /etc/yingxia-sync/token) yxctl.sh keys
YX_TOKEN=$(cat /etc/yingxia-sync/token) yxctl.sh get sync.history > /tmp/history.bin
```

Inside the app, Settings › iCloud Sync still says "iCloud Sync" (it is the same switch, and renaming it
would touch every localisation); with sync on, the keys appear within a few seconds of a change, and a
second device picks them up on its next poll — 90 seconds in the background of the app, immediately
when it comes back to the front.

## Limits worth knowing

- The server cannot push: devices poll every 90 seconds while the app is open, and when it returns to
  the front.
- One token, one library. Two households would need two tokens and two stores.
- A device keeps its own copy and its own ledger, so losing the server loses no progress: the next
  device to sync pushes what it holds.
- Upstream moves fast. `git fetch upstream && git rebase upstream/main` then rebuild; the change is three
  files (`ServerSyncStore.swift`, one line in `Store.swift`, six lines in `project.yml`), so conflicts
  should stay rare.
