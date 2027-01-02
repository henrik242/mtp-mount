# Manual hardware test checklist

Run on a signed build installed in /Applications with the extension enabled,
against real MTP devices: at least an Android phone and one non-phone device
(GPS, camera, player), and two at once where noted. Watch the
logs with:

```sh
log stream --predicate 'subsystem == "no.synth.mtpmount"' --level debug
```

## Release gate

Before tagging, on the `MtpMount-<version>-<commit>` DMG that the `main` push
uploads:

- [ ] Install it over the previous release in /Applications, with a phone connected: the phone's location stays in Finder (or comes back within a few seconds) without a click
- [ ] Unplug and replug the phone: its location appears in Finder
- [ ] `scripts/unregister-dev-builds.sh` reports nothing outside /Applications, or was run

## Connect / disconnect
- [ ] Plug in with the app closed: the location appears in Finder within a few seconds
- [ ] App window shows "Connected: <device name>"
- [ ] Unplug while idle: app shows "No device connected" and the device's location disappears from Finder
- [ ] Replug: the location reappears and shows current contents without restarting anything
- [ ] Phone locked / USB mode "Charging only": app explains to unlock and choose "File transfer"; switching mode connects without replugging
- [ ] Open Image Capture / Android File Transfer / a vendor sync app first, then plug in: app shows "in use by another app" with the hint and the app's name; quitting that app and replugging recovers
- [ ] `ptpcamerad` holds the phone (`ioreg -r -c IOUSBHostInterface -l -w0 | grep UsbExclusiveOwner`): app shows "The macOS camera service is using a device"; Release Device opens the phone, a second mounted device keeps working meanwhile, and `ptpcamerad` comes back without taking it
- [ ] With `ptpcamerad` running, switch a connected phone from Charging to File transfer: MtpMount opens it (the new MTP interface is noticed without a replug)
- [ ] Unplug and replug a phone MtpMount has opened before: if `ptpcamerad` claims it, MtpMount releases it by itself (log: "the camera service took ...; releasing it")
- [ ] Plug in a phone MtpMount has never opened while `ptpcamerad` claims it: the app offers Release Device, and nothing is released without a click
- [ ] Release Device that fails (the device stays held): the error shows under the button, in the window and in the menu bar
- [ ] Reset Locations or Reinstall Helper with the phone connected: `ptpcamerad` may take it while the helper restarts; MtpMount releases it by itself and the location comes back
- [ ] Only the parent device node is held, not the interface: note whether the app offers Release Device, and whether it works
- [ ] Connect the phone locked, then unlock it: the location appears without a replug
- [ ] Lock a connected phone: its locations stay in Finder (no storage for a moment is not an unplug)
- [ ] With the phone held by another app, its Finder location stays (greyed), and comes back to life when the device opens
- [ ] macOS refuses to add the location (for example, turn the extension off): the app shows "Couldn't show … in Finder" in red, with a button, and the row says "Couldn't add to Finder"
- [ ] Sleep the Mac with the device attached, wake: first browse works (or recovers on the next try)

## Changes made on the device
- [ ] Phone connected and a folder open in Finder: take a photo → it appears in `DCIM/Camera` within a few seconds, without replugging
- [ ] Delete a file on the phone → it disappears from Finder
- [ ] Insert or remove an SD card while connected. Check that the card's location appears or disappears and internal storage remains accessible
- [ ] Upgrade from 0.2.x or 0.3.0 with downloaded files: internal storage keeps its location and offline copies, with no duplicate "<Phone>" location
- [ ] A device whose first storage is a card (or a card with a lower storage ID than internal storage): note which area gets the bare device name
- [ ] Devices that send no MTP events: still work; changes show after a reconnect (log says "device events unavailable")

## Transfers
- [ ] Copy a file off the device: the copy is byte-for-byte intact (same size, opens/plays, and a second copy of the same file matches `shasum`)
- [ ] Copy a >100 MB file to and from the device: Finder shows a progress bar
- [ ] Cancel a large copy in Finder: the transfer stops and no partial file is left on the device
- [ ] Unplug during a download: Finder reports an error, the agent reopens after replug
- [ ] Copy a folder of 2,000+ small files to the device: the rate stays even, and MtpMount shows "Copying to the device: n of m files" until the cloud icon is gone
- [ ] Unplug during that copy: MtpMount says some files weren't copied, and Show in Finder selects a folder with all the files that aren't on the device. With the app closed, it opens and says so
- [ ] Reset Locations, and Uninstall, during that copy: the files that aren't on the device are kept and shown
- [ ] During that copy, a small progress window opens, doesn't take the focus, and closes when all is sent. **Hide** hides it until the next copy
- [ ] Copy a file with an old date to the device: note whether the device keeps the date (a Galaxy S25 gives it the current one)
- [ ] Delete a large file in Finder while it is sent: macOS sends all of it first, then it is deleted from the device
- [ ] Cancel one large file during that copy: the location stays in Finder and the other files are still sent, into the right folders
- [ ] Take photos on the phone, and delete the target folder on the phone, during that copy
- [ ] Unplug during that copy and replug at once, with the app closed: the location comes back
- [ ] Unplug with nothing left to send: no such notice, and no folder is left behind. Also right after the last file is sent
- [ ] Unplug during an upload: no truncated object remains after replug
- [ ] Upload to a full device: Finder reports insufficient space

## Names
- [ ] Unicode and emoji names; names typed in Finder (NFD) round-trip
- [ ] Very long names; names containing `:`
- [ ] Copy a file whose name already exists (different case too): Finder reports a collision instead of creating a duplicate

## Edits
- [ ] Create, rename and delete a folder; delete a non-empty folder
- [ ] Move a file between folders (on a device without MoveObject: a clear "unsupported" error and the session keeps working)
- [ ] Try to edit a file in place (e.g. TextEdit): refused with the "copy it to your Mac" message
- [ ] Rename/delete a file after it was changed on the device in another tool: the change is refused/re-synced, not applied to the wrong object

## Devices
- [ ] Connect with internal storage and an SD card. Open both locations with **Show in Finder** and confirm their contents match the device
- [ ] Create a folder with the same name on both areas. Copy a file between them, then rename and delete one copy. Confirm the other copy stays intact
- [ ] Add and remove files on the device in each area. Check that only the matching location changes, then unplug and confirm both locations disappear
- [ ] Two MTP devices attached (e.g. phone + GPS): each appears as its own Finder location, named after the device, and both work at the same time
- [ ] Unplug one of them: its location disappears, the other keeps working; replug brings it back with current contents
- [ ] A device unplugged while the app is closed leaves no stale location behind on the next launch
- [ ] With the app closed, attach a never-seen device: its location appears (added by the helper, or by the app launched in the background)

- [ ] An MTP camera (or a phone switched to PTP/"Transfer photos" mode with only DCIM): not opened, listed as "Left to Image Capture", and Image Capture/Photos can import from it
- [ ] Switch that phone back to "File transfer": it's opened and gets its location

## Install / uninstall
- [ ] Fresh install (`defaults delete no.synth.mtpmount extensionEnabledOnce`, File Provider off): the window opens on launch and says you'll be asked to allow MtpMount in Finder
- [ ] Opening the app again while it runs (Finder or Spotlight) brings the window forward
- [ ] File Provider off, app running, window closed, Finder in front: attach a device; about 6-11 s later the window comes forward with the "Allow MtpMount in Finder" notice
- [ ] Turn on File Provider: within a few seconds the device opens in Finder at its own root, not `~/Library/CloudStorage`
- [ ] Two devices attached while off: turning it on opens both; a device attached later in the same run doesn't bring the window forward again
- [ ] File Provider off, app quit: attach a device; the app starts, its menu bar icon appears and the window comes forward
- [ ] File Provider already on: attaching a device opens neither the window nor Finder, and the app launched in the background quits
- [ ] Upgrading from a build with the old "Garmin Edge" / "MTP Device" location: it is removed and per-device locations appear
- [ ] Fresh install from the DMG; run from the DMG first: the app warns to move it to Applications
- [ ] Move the app after installing: reopening it rewrites and reloads the helper
- [ ] Settings → Uninstall… removes `~/Library/LaunchAgents/no.synth.mtpmount.helper.plist` and the Finder location
- [ ] Relaunching the app does not discard downloaded copies or restart a running transfer
