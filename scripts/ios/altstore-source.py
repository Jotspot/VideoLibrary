#!/usr/bin/env python3
"""Writes the AltStore / SideStore source (altstore.json) for a built IPA.

Usage: altstore-source.py <VideoLibrary.ipa> <version> <download URL> <out.json>

The release workflow attaches the result to every release, so the source's
URL never changes:
  https://github.com/Jotspot/VideoLibrary/releases/latest/download/altstore.json

The app's privacy descriptions are read from the IPA itself (AltStore refuses
an install whose permissions don't match the source). Release notes are this
version's CHANGELOG.md section. Screenshots are the files in docs/shots/iphone/
(served from the website), in name order.
"""
import datetime
import json
import os
import plistlib
import re
import sys
import zipfile

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
SITE = "https://video.mistr.uk"


def app_info_plist(ipa):
    with zipfile.ZipFile(ipa) as archive:
        name = next(n for n in archive.namelist()
                    if re.fullmatch(r"Payload/[^/]+\.app/Info\.plist", n))
        return plistlib.loads(archive.read(name))


def release_notes(version):
    path = os.path.join(ROOT, "CHANGELOG.md")
    notes, inside = [], False
    for line in open(path, encoding="utf-8"):
        if line.startswith("## "):
            inside = line.startswith(f"## {version} ") or line.strip() == f"## {version}"
            continue
        if inside:
            notes.append(line.rstrip())
    text = "\n".join(notes).strip()
    # Plain text: AltStore shows Markdown as typed.
    text = re.sub(r"\*\*(.+?)\*\*", r"\1", text)
    text = re.sub(r"^### ", "", text, flags=re.M)
    return text or f"VideoLibrary {version}."


def screenshots():
    folder = os.path.join(ROOT, "docs", "shots", "iphone")
    if not os.path.isdir(folder):
        return []
    names = sorted(n for n in os.listdir(folder) if n.lower().endswith((".png", ".jpg", ".jpeg")))
    return [f"{SITE}/shots/iphone/{n}" for n in names]


def main():
    ipa, version, url, out = sys.argv[1:5]
    info = app_info_plist(ipa)
    privacy = {k: v for k, v in info.items() if k.startswith("NS") and k.endswith("UsageDescription")}
    description = (
        "Download videos from YouTube, Nebula and 1,000+ other sites right on your iPhone, "
        "keep them in your library and watch them offline with word-timed captions, "
        "Picture in Picture and AirPlay.\n\n"
        "• Downloads run on the phone (yt-dlp built in), in the background too\n"
        "• Syncs videos, watch progress and music with VideoLibrary on your Mac, "
        "nearby or over USB\n"
        "• Suggestions from your YouTube feed, Optimize Storage, Shortcuts and the share sheet"
    )
    source = {
        "name": "VideoLibrary",
        "identifier": "uk.mistr.video",
        "subtitle": "Offline video, on your iPhone and Mac.",
        "description": description,
        "iconURL": f"{SITE}/icon.png",
        "website": SITE,
        "tintColor": "#4A6CF7",
        "apps": [{
            "name": "VideoLibrary",
            "bundleIdentifier": info["CFBundleIdentifier"],
            "developerName": "Jotspot",
            "subtitle": "Download and watch video offline.",
            "localizedDescription": description,
            "iconURL": f"{SITE}/icon.png",
            "tintColor": "#4A6CF7",
            "category": "entertainment",
            "screenshots": screenshots(),
            "versions": [{
                "version": version,
                "buildVersion": str(info.get("CFBundleVersion", "1")),
                "date": datetime.date.today().isoformat(),
                "localizedDescription": release_notes(version),
                "downloadURL": url,
                "size": os.path.getsize(ipa),
                "minOSVersion": info.get("MinimumOSVersion", "26.0"),
            }],
            "appPermissions": {"entitlements": [], "privacy": privacy},
        }],
        "news": [],
    }
    with open(out, "w", encoding="utf-8") as f:
        json.dump(source, f, indent=2, ensure_ascii=False)
        f.write("\n")


if __name__ == "__main__":
    main()
