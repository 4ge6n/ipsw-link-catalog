# IPSW Browser (iOS / iPadOS)

Reads the same catalog the Mac app does, and saves an image into the Files app.
It does not sync a folder or link anything: iOS has no folder for Finder to
restore from, and no way to keep a nine-gigabyte download running once the app
is put away. Fetching, resuming and checking against Apple's SHA-1 are the Mac
app's own code, compiled straight into this target.

## Building

Both apps are targets of one project, `app/IPSW.xcodeproj`, generated rather
than checked in so it never conflicts:

```bash
brew install xcodegen          # once
cd app && xcodegen generate
open IPSW.xcodeproj
```

Two schemes: **IPSW Browser (iPhone and iPad)** and **IPSW Sync (Mac)**.

Signing is left to you: pick your team under Signing & Capabilities the first
time, and Xcode fills in the rest. Nothing here is tied to a particular account.

`app/project.yml` is the source of truth. Edit that, not the generated project.
The icon is drawn by `DrawIcon.swift` on the first build, so neither it nor the
generated project and Info.plist are checked in.

The Mac app is also built by `app/IPSWSync/build-app.sh` with SwiftPM, which is
what the release workflow runs. The two are the same sources; the project is for
working in Xcode, and the script is for producing the release.

## On iPad

The catalog is a split view: builds on the left, the devices of the one that is
chosen on the right. A phone collapses that to the same list pushing a screen,
which is what a split view does on its own at that width.

## My Devices

A collection, not a list of starred models: each entry is one device in the
drawer, so three of the same iPhone are three entries, each with the build it
runs, a nickname, group, serial, colour, notes and any custom fields. Anything
starred before this was added becomes an entry the first time the app opens.

- **Updates.** An entry with its installed build recorded shows the newest
  release and beta Apple is signing for it, if either is newer.
- **Wishlist.** The same entry with a switch on; it is left out of coverage.
- **OS Coverage.** Every major version of iOS and iPadOS the catalog holds,
  marked covered once some device in the collection has it installed. A
  missing one says which of your devices Apple will still restore to it, or
  which once ran it and no longer can.
- **Export.** As plain text, or as a JSON backup that **Restore from Backup**
  reads back. Restoring adds and replaces by entry; it removes nothing.

The collection lives in Application Support (`collection.json`), not in
Documents, so the Files app never lists it among the saved images.

- **iCloud.** With **Settings → iCloud → Sync My Devices with iCloud** on (the
  default), a compressed copy goes to the iCloud key-value store, and every
  iPhone and iPad signed in to the same account merges it into its own: entry
  by entry, the newer edit wins, and a deletion is remembered (for a year) so
  another device does not hand the entry back. The file on the device stays
  the collection — iCloud is only ever merged in — so turning sync off,
  signing out, or never having an account loses nothing. The store holds a
  megabyte, some thousands of entries; past that, Settings says so and the
  collection stays whole on each device.

  **Open the project in Xcode once** for this, as for push notifications: the
  App ID needs the iCloud capability (key-value storage), which only Xcode can
  register while provisioning. Until then a command-line build for a device is
  refused. A build without it still runs, and keeps the collection on the
  device as if sync were off.

## Where saved images go

The app's own Documents folder, which the Files app shows under IPSW Browser.
A transfer writes into `.incoming` beside it and is only moved into view once it
is whole, so a half-finished image is never mistaken for a saved one — and is
still there to carry on from.

## Transfers

A background URLSession, so a transfer carries on when the app is put away and
finishes even if iOS closes the app in the meantime; the system then starts the
app again to hand it over. What arrives is checked against Apple's SHA-1 before
it is called saved.

The app records catalog, transfer, verification, and notification diagnostics on
the device. Export them from **Settings → Diagnostics**, or read them from a
connected device with `scripts/iphone_diagnostics.py`. See [Diagnostics](DIAGNOSTICS.md).

**This cannot be tested in the Simulator.** The background session's connection
to `nsurlsessiond` is refused there — `failed to create a background
NSURLSessionDownloadTask, as remote session is unavailable` — and every transfer
ends immediately as an unknown error. Run it on a device to see it work.

## Notifications

The headline of the app: a push within minutes of Apple publishing, rather than
finding out the next time the app is opened. The Cloudflare relay already polls
the feeds every five minutes and dispatches to GitHub; the same run now sends to
Apple as well as to the browsers that subscribed through the site. Each phone is
told only about the platforms it asked for, and betas only if it asked for those.

**Two things are needed before this works, and neither can be done from here:**

1. **Open the project in Xcode once.** The App ID needs the Push Notifications
   capability, and Xcode registers it while provisioning. Building from the
   command line cannot: it has no signed-in account to do it with, and fails
   with *"Provisioning profile doesn't include the Push Notifications
   capability"* until Xcode has been through it once.
2. **Create an APNs Auth Key** (developer.apple.com → Keys → Apple Push
   Notifications service), and add three repository secrets:
   `APNS_KEY` (the whole `.p8`, including the BEGIN/END lines), `APNS_KEY_ID`,
   and `APNS_TEAM_ID`. Without `APNS_KEY` the sender skips the phones entirely
   and still delivers to the browsers, so nothing breaks in the meantime.

A build installed from Xcode talks to Apple's sandbox host and one from the App
Store does not; the app says which it is when it registers, and the sender uses
the host that matches.

## What it does not do

There is no daily schedule, and nothing is deleted to make room. A transfer is
refused before it starts if the image will not fit.
