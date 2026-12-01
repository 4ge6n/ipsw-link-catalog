# IPSW Browser fixes

This is the iOS app installed on physical devices, including iPhone Air. For catalog, download, notification, or background transfer problems, inspect its retained journal before editing when available: `python3 scripts/iphone_diagnostics.py --device 'iPhone Air' --last 2 --details`. If the device is unavailable, ask for the file exported from Settings → Diagnostics. Correlate `sessionID` and `transferID` across launches. If there is no relevant log, state that and reproduce the issue. See `app/Mobile/DIAGNOSTICS.md`. Do not commit exported device logs.
