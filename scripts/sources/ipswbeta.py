"""Public IPSWBeta.dev fallback for current beta/RC Apple CDN links.

This source is used only for OS families not returned by the primary beta
catalog.  It never publishes an IPSWBeta.dev URL: candidates are accepted
later only when their extracted download URL is an allowed Apple CDN HTTPS
IPSW.
"""
from __future__ import annotations

from concurrent.futures import ThreadPoolExecutor
import html, os
import re
from urllib.parse import unquote
from urllib.request import Request, urlopen
from datetime import datetime, timezone
from zoneinfo import ZoneInfo

BASE = "https://ipswbeta.dev"
PATHS = {"ios": "ios", "ipados": "ipados", "macos": "macos", "tvos": "tvos", "visionos": "visionos"}
APPLE_URL = re.compile(r'data-url="(https://(?:updates\.cdn-apple\.com|secure-appldnld\.apple\.com|appldnld\.apple\.com)/[^"?#]+\.ipsw)"')
FILENAME = re.compile(r'_([0-9]+(?:\.[0-9]+)*)_([0-9]+[A-Za-z][A-Za-z0-9]*)_Restore\.ipsw$')

def get_text(url: str, timeout: int) -> str:
    request = Request(url, headers={"User-Agent": "ipsw-link-catalog/1.0"})
    with urlopen(request, timeout=timeout) as response:
        return response.read().decode("utf-8", "replace")

def current_tracks(timeout: int) -> dict[str, str]:
    page = get_text(BASE + "/", timeout)
    found = re.findall(r'href="/(ios|ipados|macos|tvos|visionos)/([0-9]+\.x)/"', page)
    return {key: track for key, track in found}

def tracks_for_os(os_key: str, timeout: int) -> list[str]:
    """Return every public beta era listed for an OS, newest first."""
    path=PATHS[os_key]
    page = get_text(f"{BASE}/{path}/", timeout)
    found=re.findall(rf'href="/{re.escape(path)}/([0-9]+\.x)/"', page)
    # Numeric ordering keeps the request/commit output deterministic.
    return sorted(set(found), key=lambda track: int(track.split(".", 1)[0]), reverse=True)

def devices_for_track(os_key: str, track: str, timeout: int) -> list[str]:
    path = PATHS[os_key]
    page = get_text(f"{BASE}/{path}/{track}/", timeout)
    pattern = rf'href="/{re.escape(path)}/{re.escape(track)}/([^"/?#]+)"'
    return sorted({unquote(identifier) for identifier in re.findall(pattern, page) if re.fullmatch(r"[A-Za-z]+[0-9]+,[0-9]+", unquote(identifier))})

DATE = re.compile(r"\b(January|February|March|April|May|June|July|August|September|October|November|December) (\d{1,2}), (\d{4})\b")
MONTHS = {name: number for number, name in enumerate(
    ["January", "February", "March", "April", "May", "June", "July",
     "August", "September", "October", "November", "December"], start=1)}

def row_date(page: str, at: int) -> str | None:
    """The date printed in the same table row as a download link.

    Each build is one row: label, build, the day Apple released it, the link.
    Betas carry no date anywhere else this pipeline reads — Apple's own feed
    holds only the last few weeks — and without it a beta could be listed
    but never placed on a timeline or counted towards when the next might
    come. Only a date in the link's own row is taken, never a neighbour's.

    The page gives a day in Cupertino, not a time. Apple publishes at about
    ten in the morning Pacific time, so that is what is written — which is
    two or three the next morning in Japan. Writing noon UTC instead put
    every beta a day early for anyone east of the Pacific date line.
    """
    start = page.rfind("<tr", 0, at)
    end = page.find("</tr>", at)
    if start < 0 or end < 0:
        return None
    found = DATE.search(html.unescape(re.sub(r"<[^>]+>", " ", page[start:end])))
    if not found:
        return None
    month, day, year = MONTHS[found.group(1)], int(found.group(2)), int(found.group(3))
    local = datetime(year, month, day, 10, 0, tzinfo=ZoneInfo("America/Los_Angeles"))
    return local.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")

LABEL = re.compile(r'<(?:div|a|span)\b[^>]*class="font-bold\b[^"]*"[^>]*>\s*([^<]+)')

def row_label(page: str, at: int) -> str | None:
    """The name printed for the build whose download link sits at `at`.

    It is read from that link's own table row. Taking the last bold text
    before the link instead broke when the page moved the name from a
    <div class="font-bold"> into an <a class="font-bold …">: every build fell
    back to "<version> beta", RCs and finals included, and the forecast then
    counted twelve betas of 27.2. A row with no name of its own gives None
    rather than borrowing a neighbour's.
    """
    start = page.rfind("<tr", 0, at)
    if start >= 0 and page.rfind("</tr>", start, at) < 0:
        found = LABEL.search(page, start, at)
        if found:
            return html.unescape(found.group(1)).strip()
    # Pages laid out without a table: the nearest name above the link.
    found = LABEL.findall(page[:at])
    return html.unescape(found[-1]).strip() if found else None

def candidates_for_device(item: tuple[str, str, str], timeout: int) -> list[dict]:
    os_key, track, identifier = item
    try:
        page = get_text(f"{BASE}/{PATHS[os_key]}/{track}/{identifier}", timeout)
    except Exception:
        return []
    # The separator is a dash with space around it. Written as a bare [–-] it
    # also cut "iPad Pro 11-inch" down to "iPad Pro 11" and "Wi-Fi" to "Wi",
    # and those truncations were then learned as the devices' names.
    title = re.search(r"<title>\s*(.+?)\s+[–—-]\s+", page, re.S)
    name = html.unescape(title.group(1)).strip() if title else identifier
    # The title became "iPhone Duo IPSW – …"; the word names the page, not the device.
    name = re.sub(r"\s+IPSWs?$", "", name, flags=re.I) or identifier
    candidates=[]
    for match in APPLE_URL.finditer(page):
        url = html.unescape(match.group(1))
        parsed = FILENAME.search(url)
        if not parsed:
            continue
        version, build = parsed.groups()
        label=row_label(page, match.start()) or f"{version} beta"
        released_at=row_date(page, match.start())
        # The source track is authoritative for historical iPad builds: iOS
        # existed before iPadOS, so identifier-based classification alone
        # would incorrectly publish iOS 10–12 iPads under iPadOS.
        candidates.append({"os_key": os_key, "device": identifier, "name": name, "version": version, "label": label, "build": build, "url": url, "signed": None, "channel": "beta", "source": "ipswbeta.dev", "released_at": released_at})
    return candidates

def fetch(timeout: int, os_keys: set[str]) -> list[dict]:
    # Full history is intentionally an opt-in maintenance operation.  Normal
    # feed-triggered updates only need current tracks: merge() retains every
    # historical record already published, while avoiding thousands of old
    # device-page requests on each poll.
    full_history = os.environ.get("BETA_HISTORY", "0") == "1"
    current = current_tracks(timeout) if not full_history else {}
    jobs = []
    for os_key in sorted(os_keys):
        tracks = tracks_for_os(os_key, timeout) if full_history else ([current[os_key]] if os_key in current else [])
        for track in tracks:
            try:
                devices=devices_for_track(os_key, track, timeout)
            except Exception:
                # A missing historical track must not hide every other era.
                continue
            jobs.extend((os_key, track, device) for device in devices)
    with ThreadPoolExecutor(max_workers=12) as pool:
        rows=pool.map(lambda item: candidates_for_device(item, timeout), jobs)
        return [candidate for device_rows in rows for candidate in device_rows]
