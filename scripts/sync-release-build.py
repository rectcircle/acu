#!/usr/bin/env python3
"""Sync the published build number without overwriting another source version."""

import argparse
import plistlib
import re
import tarfile
from pathlib import Path


def sync_build(archive, source, version):
    with tarfile.open(archive, "r:gz") as bundle:
        members = [m for m in bundle.getmembers()
                   if m.name.removeprefix("./") == "ACU.app/Contents/Info.plist"]
        if len(members) != 1 or not members[0].isfile():
            raise ValueError("Expected one regular app Info.plist in release archive")
        with bundle.extractfile(members[0]) as stream:
            published = plistlib.load(stream)
    if published.get("CFBundleShortVersionString") != version:
        raise ValueError("Release archive version does not match tag")
    build = published.get("CFBundleVersion", "")
    if not isinstance(build, str) or not re.fullmatch(r"[0-9]+(?:\.[0-9]+){0,2}", build):
        raise ValueError("Invalid release build number")
    content = source.read_text()
    current = plistlib.loads(content.encode())
    if current.get("CFBundleShortVersionString") != version:
        print("Skipping build sync: source is on another version")
        return
    def components(value):
        parts = tuple(int(part) for part in value.split("."))
        return parts + (0,) * (3 - len(parts))
    if components(build) < components(current["CFBundleVersion"]):
        print("Skipping build number downgrade")
        return
    updated, count = re.subn(
        r"(<key>CFBundleVersion</key>\s*<string>)[^<]*(</string>)",
        lambda match: match[1] + build + match[2], content,
    )
    if count != 1:
        raise ValueError("Expected one source build number")
    source.write_text(updated)
    print(f"Synced {version} build {build}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("archive", type=Path)
    parser.add_argument("version")
    parser.add_argument("--plist", type=Path,
                        default=Path(__file__).resolve().parent.parent / "resources/Info.plist")
    args = parser.parse_args()
    sync_build(args.archive, args.plist, args.version.removeprefix("v"))
