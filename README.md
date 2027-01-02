# mtp-mount

Mount any device that exposes its storage over **MTP over USB** (Android
phones, GPS units, cameras, music players, e-readers) as a browsable macOS
volume, using Apple's **File Provider** API. No kernel extension, no reboot:
the device appears in Finder's sidebar under Locations and under
`~/Library/CloudStorage/`, and works from the Terminal (`ls`, `cp`, `rsync`).
Device I/O is a self-contained PTP/MTP implementation over Apple's
**IOUSBHost**, with no libmtp and no third-party dependencies.

Requires an Apple Silicon Mac on macOS 14 Sonoma or later.

## Install

```sh
brew install --cask henrik242/brew/mtp-mount
```
<sub>([cask](https://github.com/henrik242/homebrew-brew/blob/main/Casks/mtp-mount.rb))</sub>

Or download `MtpMount-x.y.z.dmg` from [Releases](../../releases/latest) and
drag **MtpMount** to **Applications** (it must run from there).

1. Open MtpMount. It installs a small helper, lives in the menu bar and
   shows its window until setup is done.
2. Connect the device with a USB data cable and unlock it. On an Android
   phone, tap the USB notification and choose **File transfer**.
3. Allow MtpMount in Finder. macOS asks once before an app can add a
   location to Finder, as with Dropbox or Google Drive. When you connect your
   first device, MtpMount brings up its window with a button for the next step.
   - **macOS 15 and later**: the button opens **System Settings → General →
     Login Items & Extensions**. There, under **Extensions**, click ⓘ next to
     MtpMount (if it's not there, look under **File Providers**) and turn on
     **File Provider**.
   - **macOS 14**: the button opens the location in Finder. Click **Enable**
     at the top of the window.

   The device then opens in Finder and appears in the sidebar under its own
   name (e.g. "Galaxy S25"). macOS can show it as "MtpMount" instead; an app
   can't change that.

## Usage

Copy files on and off the device, and create, rename, move and delete files
and folders. Changes made on the device while it's connected show up in Finder
within a few seconds.

- If a device reports several storage areas, Finder shows them side by side
  as **Phone** (internal storage) and **Phone - SD Card**, for example.
  Open either location in Finder or choose **Show in Finder** beside it in
  MtpMount. Both stay connected, so you can copy files between them.
- Dragging files to a device moves them off your Mac. Hold **⌥ Option** while
  you drag to copy them instead.
- When you copy files to a device, Finder shows them at once, but they are sent
  in the background. Keep the device connected until the cloud icon in Finder
  is gone. MtpMount shows a small window with the progress. You can turn it off
  in Settings.
- You can connect several devices at once. Unplugging a device removes its
  locations until you reconnect it. MtpMount keeps files that were not sent yet
  in a folder on your Mac, and shows you where.
- Cameras are left to Photos and Image Capture: a device whose storage is all
  camera file system (DCF) is released right away.
- MtpMount sends the date of each file smaller than 4 GB, but some phones give
  copied files the current date instead (a Galaxy S25, for example).
- No in-place edits (MTP has no partial writes): copy the file to your Mac,
  edit it, copy it back.

### Troubleshooting

- **"Device is in use by another app"**: quit Android File Transfer, OpenMTP
  and any maker's sync app. If Image Capture or Photos opens when you plug the
  device in, open Image Capture, select the device and set "Connecting this
  device opens" to **No application**. Then reconnect.
- **"Unlock the device"**: unlock it, and on a phone choose **File transfer** in
  the USB notification.
- **"The macOS camera service is using a device"**: the macOS camera service
  (`ptpcamerad`) can claim a phone before MtpMount does. Click **Release
  Device** in MtpMount. This stops the service and opens the device. It also
  stops imports in Photos and Image Capture. macOS starts the service again
  by itself, and it usually leaves the device alone after that. If the device
  is still held, disconnect it and connect it again. MtpMount releases a device by
  itself when the service takes it while the helper restarts (after an update
  or a Reset), or when MtpMount has opened that device before. To import
  photos from a phone, choose "Photos" (PTP) on the phone: MtpMount leaves it
  alone then. To see which process holds a device, run
  `ioreg -r -c IOUSBHostInterface -l -w0 | grep UsbExclusiveOwner`.
- **"No device connected"** although it's plugged in: use a data cable (not
  charge-only), unlock the device, choose **File transfer** on a phone, and
  try another port or cable.
- **The device doesn't appear in Finder**: check MtpMount is allowed in Finder
  (Install step 3),
  open MtpMount with the device attached, then try **Settings → Reset Locations**.
- **"Couldn't show the device in Finder"**: MtpMount opened the device, but
  macOS refused to add its location. Check that MtpMount is in Applications
  and allowed under System Settings > General > Login Items & Extensions,
  then try **Settings → Reset Locations**.
- **Reporting a problem**: run `scripts/diagnose.sh` from a clone of this
  repository. It writes a text file to your Desktop with versions, the
  helper's state, USB owners and recent log lines. Check it, then attach it
  to the issue.
- **"The MtpMount helper isn't running"**: click **Reinstall Helper**.
- **Finder shows stale contents**: **Settings → Refresh Finder**.
- **A folder shows as an app and won't open**: macOS treats a folder whose
  name ends in `.app` as an application (common in `Android/data`), and hides
  the `.app`. Right-click it and choose **Show Package Contents**.

### Uninstall

If you installed with Homebrew, run `brew uninstall --zap --cask mtp-mount`.
Otherwise open MtpMount and choose **Settings → Uninstall…**. Either
way MtpMount removes its helper, Finder locations, extension data and
settings, and unregisters itself so it no longer shows under Login Items &
Extensions. **Uninstall…** also moves the app to the Trash. If some files were
not on a device yet, MtpMount shows the folder that has them.

## Architecture

```
MtpMount.app                        container app (NOT sandboxed): registers the
  │                                 File Provider domain and installs the helper
  ├─ Contents/PlugIns/
  │    MtpMountFileProvider.appex    sandboxed replicated File Provider extension;
  │                                  all device I/O goes over XPC to the helper
  └─ Contents/MacOS/
       mtpmount-agent               non-sandboxed helper owning the IOUSBHost
                                    USB session; vends a launchd mach XPC service
```

The app installs the helper as a per-user LaunchAgent and `launchctl
bootstrap`s it; launchd starts it on demand when the extension looks up its
mach service. (We drive launchd directly because BTM won't let `SMAppService`
register a non-sandboxed helper.)

The helper reads MTP folders on demand (`GetObjectHandles` + `GetObjectInfo`,
uncached, except for the names it checks before it creates a file). Downloads stream the object (`GetObject`/`GetPartialObject`) into a
file descriptor the extension passes over XPC; uploads do the reverse with
`SendObject`. Progress and cancellation travel as `NSProgress`.

Each storage area gets a File Provider domain. The area with the lowest MTP
storage ID (internal storage on Android) keeps the device name and USB serial
key, whether or not a card is in. Each other area adds its storage label to the
name and its MTP storage ID to the key.
All areas on a device share one USB session, with requests processed in order.
The helper watches USB hotplug via IOKit and storage changes via MTP. It adds
and removes domains as needed, launching the app in the background with
`--sync-domains` if the system won't let the helper do it.

MTP object handles are only valid within one USB session, so a domain's sync
anchor is the device serial, a session id, and a position in a journal of the
device's MTP events (object added/removed), polled once a second. Changes are
reported to Finder item by item; a new session means a full re-enumeration.
Operations on an existing item first check it still matches the version Finder
based the change on.

## Build

Requires the latest Xcode,
[XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`) and
an Apple Developer account signed into Xcode. The Xcode project is generated
from `project.yml` and is git-ignored.

```sh
xcodegen generate
xcodebuild -project MtpMount.xcodeproj -scheme MtpMount -configuration Debug \
  -derivedDataPath build build
cp -R build/Build/Products/Debug/MtpMount.app /Applications/
open /Applications/MtpMount.app
```

Then allow MtpMount in Finder as in [Install](#install).

Every build registers its Finder extension with macOS, and a stray copy (in
`build/`, a scratch folder or a mounted DMG) can stop Finder from using the
installed one. After local builds and test runs, run
`scripts/unregister-dev-builds.sh`.

## Packaging & notarization

The packaging scripts under `scripts/` are configured by environment variables and
auto-detect the Developer ID identity.

- `scripts/bundle-and-sign.sh <app> [--timestamp]` ships the license and
  re-signs everything inside-out with Developer ID and the hardened runtime.
  Config: `SIGN_IDENTITY`, `AGENT_NAME`.
- `scripts/make-dmg.sh <app> [out.dmg] [--notarize]` builds a compressed DMG
  with an `/Applications` drag target, signs it, and optionally notarizes and
  staples it. With `--notarize` it first notarizes and staples the app on its
  own: Homebrew copies the app out of the DMG, and without its own ticket the
  first launch depends on an online lookup. Config: `SIGN_IDENTITY`, `VOLNAME`, and either `NOTARY_PROFILE`
  (a `notarytool store-credentials` profile) or `NOTARY_KEY` + `NOTARY_KEY_ID`
  + `NOTARY_ISSUER` (an ASC API key).

```sh
xcodebuild -project MtpMount.xcodeproj -scheme MtpMount -configuration Release \
  -derivedDataPath build-release build
APP=build-release/Build/Products/Release/MtpMount.app

scripts/bundle-and-sign.sh "$APP" --timestamp

export NOTARY_KEY=/path/to/AuthKey_XXXX.p8 NOTARY_KEY_ID=XXXX NOTARY_ISSUER=<uuid>
scripts/make-dmg.sh "$APP" dist/MtpMount-x.y.z.dmg --notarize
```

The result passes `spctl -a -t open --context context:primary-signature`.

## Continuous integration

`.github/workflows/ci.yml` builds on the hosted `xcode-27` runner, and fails
if its Xcode isn't 27:

- **build**: on every push/PR, an unsigned compile check (no secrets) that
  also checks every binary's minimum macOS against `project.yml`.
- **smoke**: launches that build on `macos-26`, an older OS, and fails if it
  crashes. Its artifact, `MtpMount-unsigned-smoke`, is ad-hoc signed and can't
  reach its helper or load its Finder extension: don't install it.
- **release**: builds Release, runs both scripts, checks that the app and
  the extension share the document group (`scripts/check-entitlements.sh`),
  and makes a signed, notarized, stapled DMG. On a `v*` tag it attaches the
  DMG and its `.sha256` to the GitHub Release; the tag must match
  `MARKETING_VERSION`. A rerun never replaces a DMG that a release already
  has, because the Homebrew cask pins its hash. On a push to `main` it keeps the DMG as an artifact,
  `MtpMount-<version>-<commit>`, for 14 days, so you can test a build without
  a release. It runs only when the signing secrets are present and imports
  them into a temporary keychain that is deleted afterward. A smoke job that
  never got a runner doesn't block it; a failed one does.
- **shellcheck**: runs shellcheck on `scripts/` and actionlint on the
  workflows.

To release:

1. Set `MARKETING_VERSION` in `project.yml` and commit.
2. Push, and test the signed `main` artifact on a real device
   (see `docs/HARDWARE-TESTS.md`).
3. Tag `v<version>` and push the tag.
4. When the release is out, run
   `scripts/bump-cask.sh <version> <path to the homebrew-brew clone>`, and
   commit and push the cask.

| Secret | What |
| --- | --- |
| `DEVELOPER_ID_CERT_P12_BASE64` | base64 of the Developer ID Application cert + key (`.p12`) |
| `DEVELOPER_ID_CERT_PASSWORD` | the `.p12` export password |
| `PROVISIONING_PROFILE_APP_BASE64` | base64 of the app's `.provisionprofile` |
| `PROVISIONING_PROFILE_EXT_BASE64` | base64 of the extension's `.provisionprofile` |
| `NOTARY_KEY_P8_BASE64` | base64 of the ASC API key (`.p8`) |
| `NOTARY_KEY_ID` / `NOTARY_ISSUER` | ASC API key id and issuer UUID |

Base64 a file with `base64 -i file -o -`.

## Signing notes

Developer ID manual signing (team `358L7UXVJ4`) against provisioning profiles
created via the App Store Connect API. A File Provider extension **requires**
a provisioning profile (for `com.apple.application-identifier`); bare
Developer ID signing fails. Only the extension is sandboxed; the container app
isn't, so it can install the helper LaunchAgent. Another team must change the
team id and `no.synth.mtpmount*` bundle ids in `project.yml`, the
`*.entitlements` files, and `Shared/*.swift` (`MtpAgentConfig.teamID`).

The helper only accepts XPC connections from the app and extension signed by
this team, and the extension only talks to a helper signed by it, so unsigned
or differently signed local builds can't talk to each other.

## License

GNU General Public License, version 2 or (at your option) any later version.
See [`LICENSE`](LICENSE). The license text ships inside the app
(`Contents/Resources/Licenses`).

## Support

<a href="https://buymeacoffee.com/henrik242"><img src="https://cdn.buymeacoffee.com/buttons/v2/default-yellow.png" alt="Buy Me A Coffee" width="170"></a>
