#!/usr/bin/env python3
"""lib/python/vendor_feeds.py — vendor feeds parsing, evaluation and version comparison (v1.5.0)."""

from __future__ import annotations

import datetime
import json
import re
import urllib.parse
import xml.etree.ElementTree as ET

SPARKLE_NS = "http://www.andymatuschak.org/xml-namespaces/sparkle"


def normalize_vendor_version(value: str) -> str:
    """Strip whitespace; drop leading 'v'/'V'; drop cask build suffix after the first ','
    ('2.7032.0,6c46…' -> '2.7032.0'); drop a trailing parenthesised build ('7.2.1 (88329)' -> '7.2.1');
    replace a trailing '.(stable|beta|dev|canary|preview)_<digits>' by '.<digits>'
    ('v0.2026.09.16.08.27.stable_02' -> '0.2026.09.16.08.27.02'). Empty/None -> ''."""
    if not value:
        return ""
    s = str(value).strip()
    if s.startswith(("v", "V")):
        s = s[1:]
    # Drop cask build suffix after the first ','
    s = s.split(",", 1)[0]
    # Drop trailing parenthesised build: '7.2.1 (88329)' -> '7.2.1'
    s = re.sub(r"\s*\([^)]*\)\s*$", "", s)
    # Replace trailing '.(stable|beta|dev|canary|preview)_<digits>' by '.<digits>'
    s = re.sub(r"\.(?:stable|beta|dev|canary|preview)_(\d+)$", r".\1", s)
    return s.strip()


# --- version comparison: the ONE comparator (lib/version.sh calls it, never re-implements it) ---------------
# Rules: numeric parts compare numerically; whitelisted prerelease words sort BEFORE the final release; a build
# number (parenthesised, '+N', '-build.N') is a tie-breaker used only when BOTH sides carry one; architecture and
# platform tags (-arm64, -universal, -x64, -mac ...) are ignored; any other alphabetic suffix is "unknown"
# (version_key -> None, version_compare -> None), which callers treat as "not newer, do not install".
_FINAL_RANK = 9
_PRERELEASE_RANK = {
    "dev": 0, "nightly": 1, "canary": 2, "insider": 2, "alpha": 3, "a": 3,
    "pre": 4, "preview": 4, "beta": 5, "b": 5, "rc": 6,
}
_IGNORED_TAGS = frozenset({
    "arm64", "aarch64", "arm", "x64", "x86", "amd64", "intel", "universal", "universal2", "mac", "macos", "osx",
    "darwin", "apple", "silicon", "stable", "release", "final", "ga", "dmg", "zip", "pkg",
})
_SEGMENT_RE = re.compile(r"^([a-z]+)(\d*)$")


def _parse_suffix(text: str, after_plus: bool = False) -> tuple[int, list[int], list[int]] | None:
    """Parse a version suffix into (prerelease_rank, prerelease_numbers, build_numbers); None when it
    contains an unknown alphabetic token."""
    text = re.sub(r"x86[_-]64", "x64", text.lower())
    rank = _FINAL_RANK
    pre_nums: list[int] = []
    build_nums: list[int] = []
    last = ""  # "pre" | "build" | ""
    for seg in re.split(r"[\s\-._+]+", text):
        if not seg:
            continue
        if seg.isdigit():
            if last == "pre" and not after_plus and len(pre_nums) < 4:
                pre_nums.append(int(seg))
            else:
                build_nums.append(int(seg))
                last = "build"
            continue
        m = _SEGMENT_RE.match(seg)
        if not m:
            return None
        word, digits = m.group(1), m.group(2)
        if seg in _IGNORED_TAGS:
            continue
        if word == "build":
            last = "build"
            if digits:
                build_nums.append(int(digits))
            continue
        if word in _PRERELEASE_RANK and (len(word) > 1 or digits):
            if rank == _FINAL_RANK:
                rank = _PRERELEASE_RANK[word]
            last = "pre"
            if digits:
                pre_nums.append(int(digits))
            continue
        return None
    return rank, pre_nums, build_nums


def parse_version(value: str) -> tuple[tuple, tuple] | None:
    """Return (core_key, build_key) or None when the value has no digits or an unknown alphabetic suffix."""
    s = str(value or "").strip()
    if s.startswith(("v", "V")):
        s = s[1:]
    s = s.split(",", 1)[0]
    s = re.sub(r"\.(?:stable|beta|dev|canary|preview)_(\d+)$", r".\1", s.strip())
    parens = re.findall(r"\(([^)]*)\)", s)
    s = re.sub(r"\([^)]*\)", " ", s)
    match = re.search(r"\d+(?:\.\d+)*", s)
    if not match:
        return None
    numbers = [int(part) for part in match.group(0).split(".")]
    numbers = (numbers + [0] * 12)[:12]
    head, _, plus = s[match.end():].partition("+")
    parsed = _parse_suffix(head)
    if parsed is None:
        return None
    rank, pre_nums, build_nums = parsed
    if plus.strip():
        plus_parsed = _parse_suffix(plus, after_plus=True)
        if plus_parsed is None:
            return None
        build_nums = build_nums + plus_parsed[2]
    for content in parens:
        content = re.sub(r"^[^0-9A-Za-z]+", "", content.strip())
        inner = _parse_suffix(content) if content else None
        if inner is None:
            continue  # hashes and free text in parentheses carry no ordering
        if inner[0] != _FINAL_RANK and rank == _FINAL_RANK:
            rank, pre_nums = inner[0], inner[1]
        build_nums = build_nums + inner[2]
    core = tuple(numbers) + (rank,) + tuple((pre_nums + [0] * 4)[:4])
    build = tuple((build_nums + [0] * 4)[:4]) if build_nums else ()
    return core, build


def version_key(value: str) -> tuple | None:
    """Total-order sort key (core + build), None if unparseable/unknown. Use version_compare for equality."""
    parsed = parse_version(value)
    if parsed is None:
        return None
    core, build = parsed
    return core + (build or (0, 0, 0, 0))


def version_compare(a: str, b: str) -> int | None:
    """-1 if a<b, 0 if equal, 1 if a>b, None if either is unparseable or has an unknown suffix. The build
    number only breaks ties when both versions carry one."""
    pa = parse_version(a)
    pb = parse_version(b)
    if pa is None or pb is None:
        return None
    for left, right in ((pa[0], pb[0]), (pa[1], pb[1]) if pa[1] and pb[1] else ((), ())):
        if left < right:
            return -1
        if left > right:
            return 1
    return 0


def parse_sparkle_appcast(
    xml_text: str,
    os_version: str | None = None,
    channels: set[str] | None = None,
) -> dict | None:
    """Parse with xml.etree.ElementTree. For every <item>:
       channel = text of <sparkle:channel> (None if absent). Allowed channels: {None} ∪ (channels or {'stable'}).
       min_os  = <sparkle:minimumSystemVersion> text or enclosure attribute sparkle:minimumSystemVersion;
                 skip the item if os_version is given and version_compare(min_os, os_version) == 1.
       short   = <sparkle:shortVersionString> text or enclosure attr sparkle:shortVersionString.
       build   = <sparkle:version> text or enclosure attr sparkle:version.
       url     = enclosure attr url.
       version = short or build.
     Return the item with the MAXIMUM version_key (never the first one) as
       {'version': version, 'build': build, 'url': url, 'checksum_kind': None, 'checksum': None}.
     Return None on ParseError or when no item qualifies."""
    if not xml_text or not xml_text.strip():
        return None
    try:
        root = ET.fromstring(xml_text)
    except ET.ParseError:
        return None

    allowed_channels = {None, "stable"}
    if channels:
        allowed_channels |= set(channels)

    best_item = None
    best_key = None

    for item in root.iter("item"):
        # Channel check
        channel_el = item.find(f"{{{SPARKLE_NS}}}channel")
        if channel_el is None:
            channel_el = item.find("channel")
        channel = channel_el.text.strip() if (channel_el is not None and channel_el.text) else None
        if channel not in allowed_channels:
            continue

        enclosure = item.find("enclosure")

        # Minimum OS check
        min_os_el = item.find(f"{{{SPARKLE_NS}}}minimumSystemVersion")
        if min_os_el is None:
            min_os_el = item.find("minimumSystemVersion")
        min_os = min_os_el.text.strip() if (min_os_el is not None and min_os_el.text) else None
        if not min_os and enclosure is not None:
            min_os = (
                enclosure.attrib.get(f"{{{SPARKLE_NS}}}minimumSystemVersion")
                or enclosure.attrib.get("sparkle:minimumSystemVersion")
            )
        if min_os:
            min_os = min_os.strip()
            if os_version and version_compare(min_os, os_version) == 1:
                # min_os > os_version: skip
                continue

        # Short version
        short_el = item.find(f"{{{SPARKLE_NS}}}shortVersionString")
        if short_el is None:
            short_el = item.find("shortVersionString")
        short = short_el.text.strip() if (short_el is not None and short_el.text) else None
        if not short and enclosure is not None:
            short = (
                enclosure.attrib.get(f"{{{SPARKLE_NS}}}shortVersionString")
                or enclosure.attrib.get("sparkle:shortVersionString")
            )
        if short:
            short = short.strip()

        # Build version
        build_el = item.find(f"{{{SPARKLE_NS}}}version")
        if build_el is None:
            build_el = item.find("version")
        build = build_el.text.strip() if (build_el is not None and build_el.text) else None
        if not build and enclosure is not None:
            build = (
                enclosure.attrib.get(f"{{{SPARKLE_NS}}}version")
                or enclosure.attrib.get("sparkle:version")
            )
        if build:
            build = build.strip()

        url = enclosure.attrib.get("url") if enclosure is not None else None
        version = short or build
        if not version:
            continue

        k = version_key(version)
        if k is None:
            continue

        if best_key is None or k > best_key:
            best_key = k
            best_item = {
                "version": version,
                "build": build,
                "url": url,
                "checksum_kind": None,
                "checksum": None,
            }

    return best_item


def sparkle_appcast_items(xml_text: str) -> list[dict]:
    """Every <item> of a Sparkle appcast with its channel, regardless of channel.

    Returns [{'version','short','build','channel','url'}]; 'channel' is '' when the
    item carries no <sparkle:channel>. Never raises; unparseable input -> [].
    Unlike parse_sparkle_appcast this does NOT filter by channel, because it is only
    used to prove that an installed build was published, never to pick an install
    target."""
    if not xml_text or not xml_text.strip():
        return []
    try:
        root = ET.fromstring(xml_text)
    except ET.ParseError:
        return []

    def _text(item, name):
        el = item.find(f"{{{SPARKLE_NS}}}{name}")
        if el is None:
            el = item.find(name)
        return el.text.strip() if (el is not None and el.text and el.text.strip()) else None

    out = []
    for item in root.iter("item"):
        enclosure = item.find("enclosure")
        short = _text(item, "shortVersionString")
        build = _text(item, "version")
        if enclosure is not None:
            short = short or enclosure.attrib.get(f"{{{SPARKLE_NS}}}shortVersionString")
            build = build or enclosure.attrib.get(f"{{{SPARKLE_NS}}}version")
        short = short.strip() if short else None
        build = build.strip() if build else None
        if not (short or build):
            continue
        out.append({
            "version": short or build,
            "short": short,
            "build": build,
            "channel": _text(item, "channel") or "",
            "url": enclosure.attrib.get("url") if enclosure is not None else None,
        })
    return out


def appcast_url_allowed(url: str, allowed_host: str) -> bool:
    """True only for an https URL whose host equals allowed_host exactly."""
    if not url or not allowed_host or allowed_host == "-":
        return False
    try:
        parts = urllib.parse.urlsplit(url.strip())
    except ValueError:
        return False
    return parts.scheme == "https" and (parts.hostname or "").lower() == allowed_host.strip().lower()


def appcast_publishes_installed(
    xml_text: str,
    installed_short: str,
    installed_build: str | None = None,
) -> str | None:
    """Return the channel ('stable', 'gradual-rollout', or '' for the default channel)
    in which the appcast publishes the installed version, else None.

    Match on the short version (version_compare == 0) or on the exact build string.
    This only PROVES that the installed build is a real vendor release; callers must
    never use a non-stable item as an install target."""
    inst = normalize_vendor_version(installed_short or "")
    build = (installed_build or "").strip()
    best = None
    for it in sparkle_appcast_items(xml_text):
        hit = False
        if inst and it["short"] and version_compare(normalize_vendor_version(it["short"]), inst) == 0:
            hit = True
        elif build and it["build"] and it["build"] == build:
            hit = True
        if hit:
            if it["channel"] in ("", "stable"):
                return it["channel"]
            best = best if best is not None else it["channel"]
    return best


def select_claude_releases(obj: dict) -> dict | None:
    if not isinstance(obj, dict):
        return None
    curr = obj.get("currentRelease")
    if not curr:
        return None
    url = None
    for r in obj.get("releases", []):
        if r.get("version") == curr:
            url = r.get("updateTo", {}).get("url")
            break
    return {
        "version": curr,
        "url": url,
        "checksum_kind": None,
        "checksum": None,
    }


def select_cursor_update(obj: dict) -> dict | None:
    if not isinstance(obj, dict):
        return None
    name = obj.get("name")
    if not name:
        return None
    return {
        "version": name,
        "url": obj.get("url"),
        "checksum_kind": None,
        "checksum": None,
    }


def select_warp_channels(obj: dict) -> dict | None:
    if not isinstance(obj, dict):
        return None
    stable = obj.get("stable", {})
    raw_ver = stable.get("version")
    if not raw_ver:
        return None
    return {
        "version": normalize_vendor_version(raw_ver),
        "url": None,
        "checksum_kind": None,
        "checksum": None,
    }


def select_antigravity_ide(obj: dict) -> dict | None:
    if not isinstance(obj, dict):
        return None
    url = obj.get("url")
    if not url:
        return None
    m = re.search(r"/stable/(\d+(?:\.\d+)+)-", url)
    if not m:
        return None
    return {
        "version": m.group(1),
        "url": url,
        "checksum_kind": "sha256hex",
        "checksum": obj.get("sha256hash"),
    }


def select_tauri_latest(obj: dict, platform: str = "darwin-aarch64") -> dict | None:
    if not isinstance(obj, dict):
        return None
    ver = obj.get("version")
    if not ver:
        return None
    platforms = obj.get("platforms", {})
    url = platforms.get(platform, {}).get("url") if isinstance(platforms, dict) else None
    return {
        "version": ver,
        "url": url,
        "checksum_kind": None,
        "checksum": None,
    }


def select_proton_releases(obj: dict, os_version: str | None = None) -> dict | None:
    if not isinstance(obj, dict):
        return None
    releases = obj.get("Releases", [])
    if not isinstance(releases, list):
        return None

    best_rel = None
    best_key = None

    for r in releases:
        if not isinstance(r, dict) or r.get("CategoryName") != "Stable":
            continue
        minimum_os = r.get("MinimumOsVersion")
        if minimum_os and os_version and version_compare(str(minimum_os), os_version) == 1:
            continue
        v = r.get("Version")
        if not v:
            continue
        k = version_key(v)
        if k is None:
            continue
        if best_key is None or k > best_key:
            best_key = k
            best_rel = r

    if not best_rel:
        return None

    url = None
    checksum = None
    files = best_rel.get("File") or best_rel.get("Files") or []
    if isinstance(files, dict):
        files = [files]
    if isinstance(files, list):
        for f in files:
            if isinstance(f, dict) and (f.get("Identifier") == "Apple Disk Image" or
                                       str(f.get("Url", "")).split("?", 1)[0].endswith(".dmg")):
                url = f.get("Url")
                checksum = f.get("Sha512CheckSum")
                break

    return {
        "version": best_rel.get("Version"),
        # A published release is observable truth, but a staged release is not
        # permission to bypass the vendor's rollout with a direct installer.
        "rollout_hold": "RolloutProportion" in best_rel and best_rel["RolloutProportion"] != 1,
        "url": url,
        "checksum_kind": "sha512hex" if checksum else None,
        "checksum": checksum,
    }


def _yml_scalar(block: str, key: str, anchor: str = "") -> str | None:
    """Value of 'key:' inside block. Handles the plain form and YAML folded/literal block
    scalars ('key: >-' / '|' with the value on the next line), which electron-builder
    emits for long urls and checksums (DeepSeek Harness feed). anchor='(?m)^' pins a
    top-level key."""
    m = re.search(anchor + re.escape(key) + r":[ \t]*[\"']?([^\"'\s]*)", block)
    if not m:
        return None
    value = m.group(1)
    if re.fullmatch(r"[>|][+-]?", value):
        nxt = re.compile(r"\s*[\"']?([^\"'\s]+)").match(block, m.end())
        return nxt.group(1) if nxt else None
    return value or None


def parse_electron_yml(text: str) -> dict | None:
    """no PyYAML: top-level 'version: X'; under 'files:' pairs '- url: U' + 'sha512: S';
    pick first url ending '.zip' (else first); checksum_kind='sha512b64'"""
    if not text:
        return None
    m_ver = re.search(r"(?m)^version:\s*[\"']?([^\"'\r\n]+)[\"']?", text)
    if not m_ver:
        return None
    version = m_ver.group(1).strip()

    # Look for files block
    files_match = re.search(r"(?ms)^files:\s*\n(.*?)(?:^\S|\Z)", text)
    files_text = files_match.group(1) if files_match else text

    # Parse individual file entries
    file_blocks = re.split(r"(?m)^\s*-\s*", files_text)
    files = []
    for fb in file_blocks:
        if not fb.strip():
            continue
        u_val = _yml_scalar(fb, "url")
        if u_val:
            files.append({
                "url": u_val,
                "sha512": _yml_scalar(fb, "sha512"),
            })

    if not files:
        # Fallback to single top-level url / path / sha512
        url = _yml_scalar(text, "path", "(?m)^")
        sha512 = _yml_scalar(text, "sha512", "(?m)^")
    else:
        # Prefer the Apple Silicon zip: a multi-arch feed (e.g. OpenCode's
        # latest-mac.yml) lists arm64 and x64 archives side by side.
        zips = [f for f in files if f["url"].lower().endswith(".zip")]
        arm = [f for f in zips if re.search(r"arm64|aarch64", f["url"], re.I)]
        not_intel = [f for f in zips if not re.search(r"x64|x86_64|intel", f["url"], re.I)]
        chosen = (arm or not_intel or zips or files)[0]
        url = chosen["url"]
        sha512 = chosen.get("sha512")

    return {
        "version": version,
        "url": url,
        "checksum_kind": "sha512b64" if sha512 else None,
        "checksum": sha512,
    }


def parse_devolutions_productinfo(text: str, prefix: str) -> dict | None:
    """lines '<prefix>.Version=', '<prefix>.Url=', '<prefix>.hash=' ; checksum_kind='sha256hex'"""
    if not text or not prefix:
        return None
    ver_m = re.search(r"(?mi)^" + re.escape(prefix) + r"\.Version=([^\r\n]*)", text)
    url_m = re.search(r"(?mi)^" + re.escape(prefix) + r"\.Url=([^\r\n]*)", text)
    hash_m = re.search(r"(?mi)^" + re.escape(prefix) + r"\.hash=([^\r\n]*)", text)
    if not ver_m:
        return None
    return {
        "version": ver_m.group(1).strip(),
        "url": url_m.group(1).strip() if url_m else None,
        "checksum_kind": "sha256hex" if hash_m else None,
        "checksum": hash_m.group(1).strip() if hash_m else None,
    }


def select_open_design_metadata(obj: dict) -> dict | None:
    """releases.open-design.ai/<channel>/latest/metadata.json (verify only).

    The launcher's native updater installs a checksum-verified payload; the
    toolkit only reads which version the channel publishes. A dry-run or a
    channel whose macOS build is disabled is not a release.
    """
    if not isinstance(obj, dict) or obj.get("dryRun"):
        return None
    mac = (obj.get("platforms") or {}).get("mac")
    if isinstance(mac, dict) and mac.get("enabled") is False:
        return None
    ver = obj.get("releaseVersion") or obj.get("stableVersion")
    if not isinstance(ver, str) or not ver.strip():
        return None
    return {"version": ver.strip(), "url": None, "checksum_kind": None, "checksum": None}


def select_hyperframes_latest(obj: dict) -> dict | None:
    """static.heygen.ai/hyperframes-oss/desktop/latest.json.

    The desktop app's updater names builds "b<N>"; the installed bundle carries
    the same label in HFBuildLabel (lib/python/inventory.py). The install target
    is the Apple Silicon zip only (``arm64.url`` + hex ``arm64.sha256``); the
    top-level ``url`` is a universal archive and the ``x64`` entry is Intel. A
    feed without a well-formed arm64 zip and checksum stays verify-only
    (url None), so nothing is ever installed without a vendor checksum.
    """
    if not isinstance(obj, dict):
        return None
    build = obj.get("build")
    if not isinstance(build, str) or not re.fullmatch(r"b\d+", build.strip()):
        return None
    url = checksum = None
    arm = obj.get("arm64")
    if isinstance(arm, dict):
        u = arm.get("url")
        s = arm.get("sha256")
        if (isinstance(u, str) and u.startswith("https://") and u.lower().endswith(".zip")
                and isinstance(s, str) and re.fullmatch(r"[0-9a-fA-F]{64}", s.strip())):
            url, checksum = u.strip(), s.strip().lower()
    return {
        "version": build.strip(),
        "url": url,
        "checksum_kind": "sha256hex" if checksum else None,
        "checksum": checksum,
    }


def dmg_package_revision(release: dict, product: str, version: str, arch: str) -> dict | None:
    """Newest package revision of one release's macOS DMG.

    Vendors rebuild a release without changing its version: KeePassXC shipped
    KeePassXC-2.8.0-1-arm64.dmg (Qt 6.11.2) two days after 2.8.0, whose Qt 6.11.1
    crashed on macOS 27.2 when unlocking a database. The bundle still says 2.8.0,
    so the version alone can never show the rebuild. Returns
    {"name", "revision", "updated_epoch"} for the highest "<product>-<version>[-N]-<arch>.dmg"
    asset, or None.
    """
    if not isinstance(release, dict):
        return None
    pattern = re.compile(
        rf"^{re.escape(product)}-{re.escape(version)}(?:-(\d+))?-{re.escape(arch)}\.dmg$"
    )
    best = None
    for asset in release.get("assets") or []:
        if not isinstance(asset, dict):
            continue
        m = pattern.match(str(asset.get("name") or ""))
        if not m:
            continue
        revision = int(m.group(1) or 0)
        stamp = asset.get("updated_at") or asset.get("created_at") or ""
        try:
            epoch = int(datetime.datetime.strptime(stamp, "%Y-%m-%dT%H:%M:%SZ")
                        .replace(tzinfo=datetime.timezone.utc).timestamp())
        except (TypeError, ValueError):
            epoch = 0
        if best is None or revision > best["revision"]:
            best = {"name": asset["name"], "revision": revision, "updated_epoch": epoch}
    return best


def digest_for(digest_text: str, filename: str) -> str | None:
    """sha256 for filename from a "<hex>  <name>" digest file (KeePassXC .DIGEST)."""
    for line in (digest_text or "").splitlines():
        parts = line.strip().split()
        if len(parts) >= 2 and parts[-1].lstrip("*") == filename and re.fullmatch(r"[0-9a-fA-F]{64}", parts[0]):
            return parts[0].lower()
    return None


def select_docker_appcast(obj: dict, os_version: str | None = None) -> dict | None:
    """desktop.docker.com/mac/main/arm64/appcast.json (Docker Desktop 4.100+).

    Picks the highest AppVersion compatible with os_version. Requires a 64-hex
    SHA-256 Checksum on the DMG artifact (otherwise verify-only, url None) and
    marks Visibility < 100 as rollout_hold.
    """
    if not isinstance(obj, dict):
        return None
    items = obj.get("Items")
    if not isinstance(items, list):
        return None
    best = None
    best_key = None
    for item in items:
        if not isinstance(item, dict):
            continue
        min_os = item.get("MinOSVersion")
        if min_os and os_version and version_compare(str(min_os), os_version) == 1:
            continue
        ver = item.get("AppVersion")
        if not isinstance(ver, str) or not ver.strip():
            continue
        k = version_key(ver.strip())
        if k is None:
            continue
        if best_key is None or k > best_key:
            best_key = k
            best = item
    if not best:
        return None
    url = checksum = None
    for art in best.get("Artifacts") or []:
        if not isinstance(art, dict):
            continue
        u = art.get("URL")
        c = art.get("Checksum")
        t = str(art.get("Type") or "").lower()
        if (isinstance(u, str) and u.startswith("https://")
                and (t == "dmg" or u.split("?", 1)[0].lower().endswith(".dmg"))
                and isinstance(c, str) and re.fullmatch(r"[0-9a-fA-F]{64}", c.strip())):
            url, checksum = u.strip(), c.strip().lower()
            break
    rollout_hold = False
    vis = best.get("Visibility")
    if vis is not None:
        try:
            rollout_hold = float(vis) < 100.0
        except (TypeError, ValueError):
            rollout_hold = True
    return {
        "version": str(best["AppVersion"]).strip(),
        "build": str(best.get("BuildNumber") or "").strip() or None,
        "rollout_hold": rollout_hold,
        "url": url,
        "checksum_kind": "sha256hex" if checksum else None,
        "checksum": checksum,
    }


def select_obsidian_releases(obj: dict) -> dict | None:
    """obsidianmd/obsidian-releases desktop-releases.json."""
    if not isinstance(obj, dict):
        return None
    ver = obj.get("latestVersion")
    if not isinstance(ver, str) or not re.fullmatch(r"\d+(?:\.\d+)+", ver.strip()):
        return None
    v = ver.strip()
    return {
        "version": v,
        "url": f"https://github.com/obsidianmd/obsidian-releases/releases/download/v{v}/Obsidian-{v}.dmg",
        "checksum_kind": None,
        "checksum": None,
    }


def select_lmstudio_releases(obj: dict) -> dict | None:
    """versions-prod.lmstudio.ai/update/darwin/arm64/0.0.0."""
    if not isinstance(obj, dict):
        return None
    ver = obj.get("version")
    build = obj.get("build")
    if not isinstance(ver, str) or not re.fullmatch(r"\d+(?:\.\d+)+", ver.strip()):
        return None
    v = ver.strip()
    b = str(build).strip() if build is not None else ""
    if b and re.fullmatch(r"\d+", b):
        full_ver = f"{v}+{b}"
        slug = f"{v}-{b}"
    else:
        full_ver = v
        slug = v
    return {
        "version": full_ver,
        "url": f"https://installers.lmstudio.ai/darwin/arm64/{slug}/LM-Studio-{slug}-arm64.dmg",
        "checksum_kind": None,
        "checksum": None,
    }


def select_zoom_download(obj: dict) -> dict | None:
    """zoom.us/rest/download?os=mac (verify-only; ZoomAutoUpdater/ZoomDaemon installs)."""
    if not isinstance(obj, dict):
        return None
    zoom = ((obj.get("result") or {}).get("downloadVO") or {}).get("zoom")
    if not isinstance(zoom, dict):
        return None
    ver = zoom.get("version")
    if not isinstance(ver, str) or not re.fullmatch(r"\d+(?:\.\d+)+", ver.strip()):
        return None
    return {
        "version": ver.strip(),
        "url": None,
        "checksum_kind": None,
        "checksum": None,
    }


JSON_SELECTORS = {
    "open_design_metadata": select_open_design_metadata,
    "hyperframes_latest": select_hyperframes_latest,
    "claude_releases": select_claude_releases,
    "cursor_update": select_cursor_update,
    "warp_channels": select_warp_channels,
    "antigravity_ide": select_antigravity_ide,
    "tauri_latest": select_tauri_latest,
    "proton_releases": select_proton_releases,
    "docker_appcast": select_docker_appcast,
    "obsidian_releases": select_obsidian_releases,
    "lmstudio_releases": select_lmstudio_releases,
    "zoom_download": select_zoom_download,
}


def evaluate_feed(
    kind: str, body: str, arg: str, os_version: str | None = None, base_url: str | None = None
) -> dict | None:
    """kind: 'sparkle' (arg = comma channels or '-'), 'json' (arg = selector name), 'yml' (arg '-'),
    'kv' (arg = productinfo prefix). Never raises: any exception -> None.
    Post-process: result['version'] = normalize_vendor_version(result['version']);
    result['url'] spaces -> '%20'; a relative url (electron-builder yml) is resolved
    against base_url, the configured feed URL."""
    try:
        if not body:
            return None
        res = None
        if kind == "sparkle":
            ch = None
            if arg and arg != "-":
                ch = {c.strip() for c in arg.split(",") if c.strip()}
            res = parse_sparkle_appcast(body, os_version=os_version, channels=ch)
        elif kind == "json":
            selector = JSON_SELECTORS.get(arg)
            if not selector:
                return None
            if arg == "docker_appcast" and body.lstrip().startswith("<"):
                res = parse_sparkle_appcast(body, os_version=os_version)
            else:
                data = json.loads(body)
                res = selector(data, os_version=os_version) if arg in ("proton_releases", "docker_appcast") else selector(data)
        elif kind == "yml":
            res = parse_electron_yml(body)
        elif kind == "kv":
            res = parse_devolutions_productinfo(body, arg)
        else:
            return None

        if not res or not res.get("version"):
            return None

        norm_ver = normalize_vendor_version(res["version"])
        if not norm_ver or version_key(norm_ver) is None:
            return None

        res["version"] = norm_ver
        if res.get("url"):
            url = res["url"]
            if base_url and not urllib.parse.urlparse(url).scheme:
                url = urllib.parse.urljoin(base_url, url)
            res["url"] = url.replace(" ", "%20")

        return res
    except Exception:
        return None


def omaha_last_status(log_text: str, appid: str) -> str | None:
    r"""Return the LAST updatecheck status for appid in Omaha RESPONSES found in a Chromium-updater log.
    Regex per line (no DOTALL): r'"appid":"' + re.escape(appid) + r'".{0,600}?"updatecheck":\{"status":"([a-z]+)"'
    Request lines contain "updatecheck":{} and must never match. Values: 'noupdate', 'ok', 'error-…' or None."""
    if not log_text or not appid:
        return None
    pattern = re.compile(
        r'"appid":"' + re.escape(appid) + r'".{0,600}?"updatecheck":\{"status":"([a-z]+)"', re.IGNORECASE
    )
    last_status = None
    for line in log_text.splitlines():
        # Skip request lines which have "updatecheck":{}
        if '"updatecheck":{}' in line and '"updatecheck":{"status"' not in line:
            continue
        m = pattern.search(line)
        if m:
            last_status = m.group(1)
    return last_status


_SKIP_RE = re.compile(r"Skipping UpdateAll: last update was (\d+) minutes? ago\. check_delay == (\d+)")


def omaha_skip_info(log_text: str) -> tuple[int, int] | None:
    """(minutes since the last UpdateAll, check_delay minutes) from the LAST
    "Skipping UpdateAll" line of a Chromium-updater log, or None. While the
    updater is inside its own check interval a --wake-all produces no Omaha
    response at all, so there is nothing to wait for."""
    last = None
    for m in _SKIP_RE.finditer(log_text or ""):
        last = (int(m.group(1)), int(m.group(2)))
    return last


def updater_minutes_since_check(prefs_text: str, now: float | None = None) -> int | None:
    """Minutes since GoogleUpdater's prefs.json "last_checked" (Windows-epoch
    microseconds), or None when absent/unreadable."""
    try:
        raw = int(str(json.loads(prefs_text).get("last_checked")))
    except Exception:
        return None
    if now is None:
        now = datetime.datetime.now().timestamp()
    age = (now - (raw / 1_000_000 - _WIN_EPOCH_OFFSET_S)) / 60.0
    return int(age) if age >= 0 else None


def omaha_recent_status(
    log_text: str,
    appid: str,
    max_age_h: float = 6.0,
    now: datetime.datetime | None = None,
) -> tuple[str, str] | None:
    """Find the latest response status for appid from Omaha log lines.
    Lines start with prefix like [pid:tid:MMDD/HHMMSS.usec:LEVEL:file:line] {"response":...}
    Returns (status, time_str) if found and within max_age_h, where time_str is 'HH:MM'.
    If the status is older than max_age_h or not found, returns None.
    """
    if not log_text or not appid:
        return None

    if now is None:
        now = datetime.datetime.now()

    prefix_re = re.compile(r'\[\d+:\d+:(\d{2})(\d{2})/(\d{2})(\d{2})(\d{2})')
    app_re = re.compile(
        r'"appid":"' + re.escape(appid) + r'".{0,600}?"updatecheck":\{"status":"([a-z]+)"', re.IGNORECASE
    )

    last_match = None
    # GoogleUpdater 156+ logs "Omaha response received: )]}'" on a prefixed
    # line and the JSON body on the NEXT, unprefixed line. The body inherits
    # the timestamp of the closest preceding prefixed line.
    last_prefix = None
    for line in log_text.splitlines():
        m_line_pre = prefix_re.search(line)
        if m_line_pre and line.startswith("["):
            last_prefix = m_line_pre
        if '"updatecheck":{}' in line and '"updatecheck":{"status"' not in line:
            continue
        m_app = app_re.search(line)
        if not m_app:
            continue
        m_pre = prefix_re.search(line) or last_prefix
        if not m_pre:
            continue
        month, day, hour, minute, second = map(int, m_pre.groups())
        status = m_app.group(1)
        last_match = (month, day, hour, minute, second, status)

    if not last_match:
        return None

    month, day, hour, minute, second, status = last_match
    try:
        log_dt = datetime.datetime(now.year, month, day, hour, minute, second)
        if log_dt > now + datetime.timedelta(days=1):
            log_dt = log_dt.replace(year=now.year - 1)
        age_hours = (now - log_dt).total_seconds() / 3600.0
        if 0 <= age_hours <= max_age_h:
            time_str = f"{hour:02d}:{minute:02d}"
            return (status, time_str)
    except Exception:
        pass
    return None


_WIN_EPOCH_OFFSET_S = 11644473600


def omaha_history_explain(
    history_text: str,
    appid: str,
    installed_versions: list[str],
    max_age_h: float = 6.0,
    now: float | None = None,
) -> dict:
    """Decide whether updater_history.jsonl proves appid current, and say why not.

    UPDATE START events carry the appId, UPDATE END events carry the outcome
    (last updateStates entry) and nextVersion; both share processToken+eventId.
    The process START event carries the timestamp (Windows-epoch microseconds).

    Returns a dict with "proof" (("noupdate"|"updated", "HH:MM", version) or None)
    and "reason": "ok", "no_history", "no_event_for_app", "too_old", "future_timestamp",
    "outcome_not_proof" or "version_mismatch". When an event exists it also carries
    "state", "version" and "age_h", so a refused proof can be logged precisely.
    A NO_UPDATE recorded for a different build is never proof.
    """
    out: dict = {"proof": None, "reason": "no_history"}
    if not history_text or not appid:
        return out
    if now is None:
        now = datetime.datetime.now().timestamp()

    proc_ts: dict[str, int] = {}
    starts: dict[tuple[str, str], str] = {}
    ends: list[dict] = []
    for line in history_text.splitlines():
        line = line.strip()
        if not line.startswith("{"):
            continue
        try:
            ev = json.loads(line)
        except Exception:
            continue
        if not isinstance(ev, dict):
            continue
        etype, bound, tok = ev.get("eventType"), ev.get("bound"), ev.get("processToken")
        if etype == "UPDATER_PROCESS" and bound == "START" and tok:
            try:
                proc_ts[tok] = int(str(ev.get("timestamp", "")))
            except ValueError:
                pass
        elif etype == "UPDATE" and bound == "START" and tok:
            starts[(tok, str(ev.get("eventId")))] = str(ev.get("appId", ""))
        elif etype == "UPDATE" and bound == "END" and tok:
            ends.append(ev)

    best: tuple[int, str, str, int | None, int | None] | None = None
    for ev in ends:
        tok = ev.get("processToken")
        if starts.get((tok, str(ev.get("eventId"))), "").lower() != appid.lower():
            continue
        ts = proc_ts.get(tok)
        if ts is None:
            continue
        states = ev.get("updateStates") or []
        final = states[-1].get("state") if states and isinstance(states[-1], dict) else ""
        errs = ev.get("errors") or []
        err_code = errs[0].get("code") if errs and isinstance(errs[0], dict) else None
        err_cat = errs[0].get("category") if errs and isinstance(errs[0], dict) else None
        if best is None or ts >= best[0]:
            best = (
                ts,
                str(final),
                str(ev.get("nextVersion", "")),
                int(err_code) if isinstance(err_code, int) and not isinstance(err_code, bool) else None,
                int(err_cat) if isinstance(err_cat, int) and not isinstance(err_cat, bool) else None,
            )

    if best is None:
        out["reason"] = "no_event_for_app"
        return out
    ts, final, version, err_code, err_cat = best
    unix_ts = ts / 1_000_000 - _WIN_EPOCH_OFFSET_S
    age_h = (now - unix_ts) / 3600.0
    out.update({
        "state": final,
        "version": version,
        "age_h": round(age_h, 2),
        "event_epoch": round(unix_ts, 3),
        "error_code": err_code,
        "error_category": err_cat,
    })
    if age_h < 0:
        out["reason"] = "future_timestamp"
        return out
    if age_h > max_age_h:
        out["reason"] = "too_old"
        return out
    status = {"NO_UPDATE": "noupdate", "UPDATED": "updated"}.get(final)
    if status is None:
        out["reason"] = "outcome_not_proof"
        return out
    vkey = version_key(version)
    if vkey is None or not any(version_compare(version, v) == 0 for v in installed_versions if v):
        out["reason"] = "version_mismatch"
        return out
    hhmm = datetime.datetime.fromtimestamp(unix_ts).strftime("%H:%M")
    out["proof"] = (status, hhmm, version)
    out["reason"] = "ok"
    return out


def omaha_history_status(
    history_text: str,
    appid: str,
    installed_versions: list[str],
    max_age_h: float = 6.0,
    now: float | None = None,
) -> tuple[str, str, str] | None:
    """Latest Omaha outcome for appid from a Chromium updater's updater_history.jsonl.

    Returns ("noupdate"|"updated", "HH:MM" local, version) only when the latest
    event is within max_age_h AND its version equals one of installed_versions
    (a NO_UPDATE for a different build proves nothing). Otherwise None.
    See omaha_history_explain for the refusal reason.
    """
    return omaha_history_explain(history_text, appid, installed_versions, max_age_h, now)["proof"]


def version_history_public(obj: dict | str) -> str | None:
    """Google VersionHistory response: max 'version' among releases whose float(fraction) >= 1.0;
    if none, max overall; None if empty."""
    if isinstance(obj, str):
        try:
            obj = json.loads(obj)
        except Exception:
            return None
    if not isinstance(obj, dict):
        return None
    releases = obj.get("releases", [])
    if not isinstance(releases, list) or not releases:
        return None

    full_rollout = []
    all_releases = []
    for r in releases:
        if not isinstance(r, dict):
            continue
        ver = r.get("version")
        if not ver:
            continue
        all_releases.append(ver)
        try:
            frac = float(r.get("fraction", 0))
            if frac >= 1.0:
                full_rollout.append(ver)
        except (ValueError, TypeError):
            pass

    pool = full_rollout if full_rollout else all_releases
    if not pool:
        return None

    best = None
    best_k = None
    for v in pool:
        k = version_key(v)
        if k is not None and (best_k is None or k > best_k):
            best_k = k
            best = v
    return best


def parse_config_line(line: str) -> dict | None:
    """config/vendor_feeds.txt row -> {'app','kind','url','arg','artifact','host'}; comments/blank -> None;
    requires exactly 6 '|' fields and url starting 'https://'."""
    if not line:
        return None
    s = line.strip()
    if not s or s.startswith("#"):
        return None
    parts = [p.strip() for p in s.split("|")]
    if len(parts) != 6:
        return None
    app, kind, url, arg, artifact, host = parts
    if not url.startswith("https://"):
        return None
    return {
        "app": app,
        "kind": kind,
        "url": url,
        "arg": arg,
        "artifact": artifact,
        "host": host,
    }
def repeated_grok_wait(path, installed, target, now=None):
    try:
        import datetime
        import json
        from pathlib import Path
        source = Path(path)
        data = json.loads(source.read_text(encoding='utf-8'))
        if data.get('run_status') == 'started':
            candidates = sorted(source.parent.glob('run_summary_20*.json'), reverse=True)
            if not candidates:
                return False
            current_id = data.get('run_id')
            if not current_id:
                return False
            first = json.loads(candidates[0].read_text(encoding='utf-8'))
            if first.get('run_id') == current_id:
                if len(candidates) < 2:
                    return False
                data = json.loads(candidates[1].read_text(encoding='utf-8'))
            else:
                data = first
        if data.get('run_status') != 'completed' or data.get('flags', {}).get('dry_run'):
            return False
        completed = datetime.datetime.fromisoformat(data['completed_at'].replace('Z', '+00:00'))
        current = now or datetime.datetime.now(datetime.timezone.utc)
        age = (current - completed).total_seconds()
        if not 0 <= age <= 48 * 3600:
            return False
        matches = [i for i in data['items'] if i.get('category') == 'internet' and i.get('name') == 'Grok Bot']
        if any(i.get('status') == 'updated' for i in matches):
            return False
        return any(i.get('old_version') == installed and i.get('new_version') == target
                   and i.get('status') == 'pending' and i.get('reason') == 'vendor_update_pending'
                   and isinstance(i.get('duration_seconds'), (int, float))
                   and i['duration_seconds'] >= 90 for i in matches)
    except (OSError, ValueError, TypeError, KeyError, AttributeError):
        return False
