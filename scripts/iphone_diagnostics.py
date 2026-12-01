#!/usr/bin/env python3
"""Read IPSW Browser diagnostics from a connected iPhone or an exported file."""

import argparse
import json
import subprocess
import tempfile
from collections import Counter
from datetime import datetime
from pathlib import Path

BUNDLE = "com.github.4ge6n.ipsw-link-catalog.IPSWBrowser"
SOURCE = "Library/Application Support/Diagnostics/ipsw-browser.jsonl"


def device_identifier(name):
    """Resolve a name to its connected physical device when a simulator shares it."""
    result = subprocess.run(["xcrun", "devicectl", "list", "devices", "--json-output", "-"],
                            text=True, capture_output=True)
    if result.returncode:
        return name
    try:
        devices = json.loads(result.stdout)["result"]["devices"]
        matches = [item for item in devices
                   if item.get("properties", {}).get("state", {}).get("name") == name
                   and item.get("properties", {}).get("hardware", {}).get("reality") == "physical"
                   and item.get("properties", {}).get("connection", {}).get("state") == "connected"]
        if len(matches) == 1:
            return matches[0]["properties"]["hardware"]["udid"]
    except (KeyError, ValueError, TypeError):
        pass
    return name


def read(path):
    with path.open(encoding="utf-8") as stream:
        for number, line in enumerate(stream, 1):
            try:
                item = json.loads(line)
                item["time"] = datetime.fromisoformat(item["at"].replace("Z", "+00:00"))
                yield item
            except (ValueError, KeyError, TypeError) as error:
                print(f"Skipped line {number}: {error}")


def show(path, args):
    sessions = []
    by_id = {}
    for item in read(path):
        key = item.get("sessionID", "legacy")
        if key not in by_id:
            by_id[key] = []
            sessions.append(key)
        by_id[key].append(item)
    for key in sessions[-max(1, args.last):]:
        events = [item for item in by_id[key]
                  if (not args.platform or item.get("platform") in (None, args.platform))
                  and (not args.transfer or item.get("transferID") == args.transfer)]
        if not events:
            continue
        levels = Counter(item.get("level") for item in events)
        print(f"\nSession {key}  {events[0]['time'].isoformat()} → {events[-1]['time'].isoformat()}")
        print(f"  events={len(events)} warnings={levels['warning']} errors={levels['error']}")
        for item in events:
            if args.details or item.get("level") in ("warning", "error", "success") or item.get("event") == "launch":
                context = item.get("transferID") or item.get("platform") or item.get("area", "?")
                print(f"  {item['time'].strftime('%H:%M:%S')} [{item.get('level', '?')}/{context}] "
                      f"{item.get('event', '?')}: {item.get('message', '')}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("file", nargs="?", type=Path, help="Exported JSONL file; omit to read the connected iPhone")
    parser.add_argument("--device", default="iPhone Air", help="Connected device name or UDID")
    parser.add_argument("--last", type=int, default=2, help="Recent app sessions to show")
    parser.add_argument("--platform", choices=["ios", "ipados", "ipod", "macos"])
    parser.add_argument("--transfer", help="Show one transfer ID")
    parser.add_argument("--details", action="store_true", help="Show all events, including progress")
    args = parser.parse_args()
    if args.file:
        show(args.file, args)
        return
    with tempfile.TemporaryDirectory(prefix="ipsw-browser-diagnostics-") as directory:
        target = Path(directory) / "ipsw-browser.jsonl"
        command = ["xcrun", "devicectl", "device", "copy", "from",
                   "--device", device_identifier(args.device), "--domain-type", "appDataContainer",
                   "--domain-identifier", BUNDLE, "--source", SOURCE,
                   "--destination", str(target)]
        result = subprocess.run(command, text=True, capture_output=True)
        if result.returncode:
            parser.error(f"Could not read the device journal. Export it from Settings → Diagnostics and pass the saved file.\n{result.stderr.strip()}")
        show(target, args)


if __name__ == "__main__":
    main()
