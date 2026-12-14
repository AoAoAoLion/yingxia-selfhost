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

## Build Yingxia 1.8.51 (90)

Upstream source: `jo32/tvbox-silicon@c358d3e7b1f6a3d9debfe1da57910903b312c424`.
The manual **Self-hosted sync** workflow only builds in a private repository. Set the repository
Actions secrets `SYNC_SERVER` (HTTPS base URL) and `SYNC_TOKEN` (bearer token), then dispatch `all`,
`ios`, or `tvos`. CI uses the standard `xcode-27` runner and follows upstream's current device
runtime and framework recipes. Builds are unsigned and use Debug because official Release builds
require the upstream publisher's private-script vault.

The packaging step checks the version, original app and extension IDs, and embedded runtimes. Only
then does it apply the sync settings to the unsigned packaging copy. **Each IPA contains the bearer
token**: download it from the private run and do not publish the IPA or its `Info.plist`.

For a local unsigned app, use `Scripts/build-self.sh iOS` or `Scripts/build-self.sh tvOS`. To
sign locally with Xcode, use private local `SYNC_SERVER` and `SYNC_TOKEN` target build settings (never
commit them) and keep the existing team and app ID. Device installation is not part of CI.
Empty settings fall back to iCloud; the CI workflow rejects them rather than building a fallback IPA.

On iOS and tvOS, automatic app release checks are disabled. Manual app update checks, bundled
What's New notes, subscription and library refresh, and signing configuration are unchanged.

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
