# IPSW Browser diagnostics

The iPhone app writes a JSONL journal in `Library/Application Support/Diagnostics/ipsw-browser.jsonl`. Its background URLSession delegate writes directly to this file, even if iOS relaunches the app without showing a window. Events include app and iOS versions, device model identifier, catalog requests and counts, download size and capacity checks, transfer progress at coarse milestones, HTTP response, checksum result, errors with domain and code, and notification registration status. APNs tokens and full download URLs are not logged.

The file stays on the device. It is limited to 10 MiB and retains about 6 MiB of whole lines after rotation. In **Settings → Diagnostics**, **Export Diagnostic Log** opens the iOS share sheet; sharing only happens when the user chooses a destination.

For the next fix, connect the device and run from the repository root:

```bash
python3 scripts/iphone_diagnostics.py --device 'iPhone Air' --last 2
python3 scripts/iphone_diagnostics.py --device 'iPhone Air' --last 2 --details
python3 scripts/iphone_diagnostics.py /path/to/exported/ipsw-browser.jsonl --details
```

Use `sessionID` to follow one app launch and `transferID` to follow one image across background relaunches. Add `--transfer ID` or `--platform ios` to filter. First check the installed build, catalog result, HEAD result, available space, HTTP response, and checksum before changing the transfer logic. If the device journal is unavailable, say so and reproduce the problem. The file may include downloaded filenames and device choices; review before sharing.
