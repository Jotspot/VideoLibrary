#!/usr/bin/env python3
"""Builds the AltStore / SideStore source served at repo.mistr.uk.

Usage: scripts/build-repo.py [output folder]   (default: .build/repo)

Reads altstore-repo/repo.json (the source and its apps). For each app it lists
every GitHub release that has the app's IPA attached (newest first): the
download stays on GitHub, and the version, date, size and release notes come
from the release. The newest IPA is downloaded once (cached in
.build/repo-cache) to read its build number and privacy descriptions, since
AltStore refuses an install whose permissions don't match the source.

Writes <output>/altstore.json, an index.html landing page with Add to
AltStore / SideStore buttons, and each app's icon and screenshots
(altstore-repo/apps/<slug>/icon.png and screenshots/*, in name order).
deploy-repo.sh uploads the result to Cloudflare Pages.
"""
import html
import json
import os
import plistlib
import re
import shutil
import sys
import urllib.request
import zipfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
REPO = os.path.join(ROOT, "altstore-repo")
CACHE = os.path.join(ROOT, ".build", "repo-cache")


def github(path):
    request = urllib.request.Request(f"https://api.github.com{path}",
                                     headers={"Accept": "application/vnd.github+json",
                                              "User-Agent": "repo-builder"})
    token = os.environ.get("GITHUB_TOKEN")
    if token:
        request.add_header("Authorization", f"Bearer {token}")
    with urllib.request.urlopen(request, timeout=30) as response:
        return json.load(response)


def notes(body):
    """A release's notes without the install steps, as plain text."""
    body = re.split(r"^#+\s*Install\b", body or "", flags=re.M)[0]
    body = re.sub(r"\*\*(.+?)\*\*", r"\1", body)
    body = re.sub(r"`([^`]+)`", r"\1", body)
    body = re.sub(r"\[([^\]]+)\]\([^)]+\)", r"\1", body)
    body = re.sub(r"^#+\s*", "", body, flags=re.M)
    return body.strip()


def ipa_info(url, size):
    os.makedirs(CACHE, exist_ok=True)
    path = os.path.join(CACHE, f"{size}-{os.path.basename(url)}")
    if not os.path.exists(path):
        print(f"Downloading {url} to read its Info.plist")
        with urllib.request.urlopen(url, timeout=300) as response, open(path + ".part", "wb") as out:
            shutil.copyfileobj(response, out)
        os.replace(path + ".part", path)
    with zipfile.ZipFile(path) as archive:
        name = next(n for n in archive.namelist() if re.fullmatch(r"Payload/[^/]+\.app/Info\.plist", n))
        return plistlib.loads(archive.read(name))


def build_app(app, out, site):
    slug = app["slug"]
    releases = [r for r in github(f"/repos/{app['github']}/releases?per_page=30")
                if not r.get("draft") and not r.get("prerelease")]
    versions, newest_info = [], None
    for release in releases:
        asset = next((a for a in release.get("assets", []) if a["name"] == app["ipaAsset"]), None)
        if not asset:
            continue
        version = release["tag_name"].lstrip("v")
        entry = {
            "version": version,
            "date": release["published_at"][:10],
            "localizedDescription": notes(release.get("body")) or f"{app['name']} {version}.",
            "downloadURL": asset["browser_download_url"],
            "size": asset["size"],
            "minOSVersion": app.get("minOSVersion", "26.0"),
        }
        if newest_info is None:
            newest_info = ipa_info(asset["browser_download_url"], asset["size"])
            entry["buildVersion"] = str(newest_info.get("CFBundleVersion", "1"))
            entry["minOSVersion"] = newest_info.get("MinimumOSVersion", entry["minOSVersion"])
        versions.append(entry)
    if not versions:
        print(f"warning: no release of {app['github']} has {app['ipaAsset']}; {app['name']} is left out")
        return None

    source_dir = os.path.join(REPO, "apps", slug)
    target_dir = os.path.join(out, "apps", slug)
    os.makedirs(target_dir, exist_ok=True)
    shutil.copy(os.path.join(source_dir, "icon.png"), os.path.join(target_dir, "icon.png"))
    shots = []
    shots_dir = os.path.join(source_dir, "screenshots")
    if os.path.isdir(shots_dir):
        os.makedirs(os.path.join(target_dir, "screenshots"), exist_ok=True)
        for name in sorted(os.listdir(shots_dir)):
            if name.lower().endswith((".png", ".jpg", ".jpeg", ".webp")):
                shutil.copy(os.path.join(shots_dir, name), os.path.join(target_dir, "screenshots", name))
                shots.append(f"{site}/apps/{slug}/screenshots/{name}")

    privacy = {k: v for k, v in newest_info.items() if k.startswith("NS") and k.endswith("UsageDescription")}
    return {
        "name": app["name"],
        "bundleIdentifier": newest_info.get("CFBundleIdentifier", app["bundleIdentifier"]),
        "developerName": app["developerName"],
        "subtitle": app["subtitle"],
        "localizedDescription": app["description"],
        "iconURL": f"{site}/apps/{slug}/icon.png",
        "tintColor": app.get("tintColor"),
        "category": app.get("category", "other"),
        "screenshots": shots,
        "versions": versions,
        "appPermissions": {"entitlements": [], "privacy": privacy},
    }, app


def landing_page(source, apps, site):
    url = f"{site}/altstore.json"
    cards = []
    for entry, app in apps:
        latest = entry["versions"][0]
        shots = "".join(f'<img src="{html.escape(s)}" alt="" loading="lazy">' for s in entry["screenshots"])
        cards.append(f"""
    <article class="app">
      <header>
        <img class="icon" src="{entry['iconURL']}" alt="" width="88" height="88">
        <div>
          <h2>{html.escape(entry['name'])}</h2>
          <p class="sub">{html.escape(entry['subtitle'])}</p>
          <p class="meta">Version {html.escape(latest['version'])} · {latest['date']} · iOS {html.escape(latest['minOSVersion'])} or later · {latest['size'] / 1e6:.0f} MB</p>
        </div>
      </header>
      <p class="desc">{html.escape(entry['localizedDescription']).replace(chr(10), '<br>')}</p>
      <p class="links"><a href="{html.escape(app['website'])}">Website</a> · <a href="{html.escape(latest['downloadURL'])}">Download the IPA</a></p>
      <div class="shots">{shots}</div>
    </article>""")
    return f"""<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>{html.escape(source['name'])} · AltStore source</title>
<meta name="description" content="{html.escape(source['subtitle'])}">
<link rel="icon" href="icon.png">
<style>
  :root {{ color-scheme: dark; --bg: #0b0b0c; --surface: #141416; --border: #26262a; --text: #f2f2f3; --text-2: #a1a1aa; --accent: {source['tintColor']}; }}
  * {{ box-sizing: border-box; }}
  body {{ margin: 0; background: var(--bg); color: var(--text); font: 16px/1.55 -apple-system, BlinkMacSystemFont, "SF Pro Text", system-ui, sans-serif; }}
  main {{ max-width: 860px; margin: 0 auto; padding: 64px 20px 80px; }}
  h1 {{ font-size: 40px; letter-spacing: -0.03em; margin: 0; }}
  .lead {{ color: var(--text-2); font-size: 18px; margin: 12px 0 0; max-width: 60ch; }}
  .add {{ display: flex; flex-wrap: wrap; gap: 10px; margin-top: 28px; }}
  .btn {{ display: inline-flex; align-items: center; height: 42px; padding: 0 18px; border-radius: 10px; font-weight: 600; text-decoration: none; color: #fff; background: var(--accent); border: 0; font-size: 15px; cursor: pointer; }}
  .btn.secondary {{ background: var(--surface); border: 1px solid var(--border); color: var(--text); }}
  .url {{ margin-top: 14px; display: flex; gap: 8px; align-items: center; color: var(--text-2); font-size: 14px; }}
  .url code {{ background: var(--surface); border: 1px solid var(--border); border-radius: 8px; padding: 6px 10px; color: var(--text); overflow-wrap: anywhere; }}
  .app {{ margin-top: 56px; padding: 28px; background: var(--surface); border: 1px solid var(--border); border-radius: 20px; }}
  .app header {{ display: flex; gap: 18px; align-items: center; }}
  .icon {{ border-radius: 20px; flex: none; }}
  h2 {{ margin: 0; font-size: 26px; letter-spacing: -0.02em; }}
  .sub {{ margin: 2px 0 0; color: var(--text-2); }}
  .meta {{ margin: 6px 0 0; color: var(--text-2); font-size: 13px; }}
  .desc {{ margin: 20px 0 0; color: var(--text-2); }}
  .links {{ margin: 14px 0 0; font-size: 14px; }}
  a {{ color: var(--text); }}
  .shots {{ display: flex; gap: 12px; overflow-x: auto; margin-top: 22px; padding-bottom: 6px; }}
  .shots img {{ height: 420px; border-radius: 22px; border: 1px solid var(--border); flex: none; }}
  footer {{ margin-top: 48px; color: var(--text-2); font-size: 13px; }}
</style>
</head>
<body>
<main>
  <h1>{html.escape(source['name'])}</h1>
  <p class="lead">{html.escape(source['description'])}</p>
  <div class="add">
    <a class="btn" href="altstore://source?url={url}">Add to AltStore</a>
    <a class="btn secondary" href="sidestore://source?url={url}">Add to SideStore</a>
  </div>
  <p class="url">Or add this source by hand: <code>{url}</code> <button class="btn secondary" type="button" onclick="navigator.clipboard.writeText('{url}').then(() => this.textContent = 'Copied')">Copy</button></p>
  {''.join(cards)}
  <footer>Apps are signed on your device by AltStore or SideStore with your own Apple ID; with a free Apple ID they're refreshed every 7 days.</footer>
</main>
</body>
</html>
"""


def main():
    out = os.path.abspath(sys.argv[1] if len(sys.argv) > 1 else os.path.join(ROOT, ".build", "repo"))
    shutil.rmtree(out, ignore_errors=True)
    os.makedirs(out)
    config = json.load(open(os.path.join(REPO, "repo.json"), encoding="utf-8"))
    site = config["website"].rstrip("/")
    apps = [built for app in config["apps"] if (built := build_app(app, out, site))]
    shutil.copy(os.path.join(REPO, "icon.png"), os.path.join(out, "icon.png"))
    source = {
        "name": config["name"],
        "identifier": config["identifier"],
        "subtitle": config["subtitle"],
        "description": config["description"],
        "iconURL": f"{site}/icon.png",
        "website": site,
        "tintColor": config["tintColor"],
        "apps": [entry for entry, _ in apps],
        "news": config.get("news", []),
    }
    with open(os.path.join(out, "altstore.json"), "w", encoding="utf-8") as f:
        json.dump(source, f, indent=2, ensure_ascii=False)
        f.write("\n")
    with open(os.path.join(out, "index.html"), "w", encoding="utf-8") as f:
        f.write(landing_page(config, apps, site))
    # Let AltStore and browsers fetch the source from anywhere; don't cache it for long.
    with open(os.path.join(out, "_headers"), "w") as f:
        f.write("/altstore.json\n  Access-Control-Allow-Origin: *\n  Cache-Control: public, max-age=300\n")
    print(f"Built {out}: {', '.join(e['name'] + ' ' + e['versions'][0]['version'] for e, _ in apps) or 'no apps'}")


if __name__ == "__main__":
    main()
