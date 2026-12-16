#!/usr/bin/env python3
"""Builds the Cydia / Sileo / Zebra repo served at repo.mistr.uk.

Usage: build-cydia.py <output folder> <apps.json>

apps.json lists each app: its IPA on disk plus the package details. For every
app this makes one .deb per jailbreak layout listed in "layouts":
  rootless  -> iphoneos-arm64, app in /var/jb/Applications  (Dopamine, palera1n rootless)
  rootful   -> iphoneos-arm,   app in /Applications          (palera1n rootful, older jailbreaks)

The IPAs from GitHub Actions are unsigned, so each package fakesigns its app on
the device in postinst with the jailbreak's own ldid, then registers it with
uicache. The repo is written to the output root (Release, Packages and its
compressed copies, debs/, depictions/) so the bare https://repo.mistr.uk/ URL
works in Cydia, Sileo and Zebra next to the AltStore source.
"""
import bz2
import gzip
import hashlib
import json
import lzma
import os
import plistlib
import shutil
import subprocess
import sys
import tempfile
import zipfile
from email.utils import formatdate

SITE = "https://repo.mistr.uk"
MACHO = {b"\xcf\xfa\xed\xfe", b"\xca\xfe\xba\xbe", b"\xce\xfa\xed\xfe", b"\xfe\xed\xfa\xcf"}
LAYOUTS = {
    "rootless": {"arch": "iphoneos-arm64", "prefix": "/var/jb"},
    "rootful": {"arch": "iphoneos-arm", "prefix": ""},
}


def entitlements(bundle_id, main):
    ents = {
        "application-identifier": bundle_id,
        "keychain-access-groups": [bundle_id],
        "get-task-allow": False,
    }
    if main:
        # A data container of its own, as it would get from the App Store.
        ents["com.apple.private.security.container-required"] = True
    return plistlib.dumps(ents).decode()


def scripts(app_dir, app_name, bundle_id, machos, extensions):
    """postinst signs every Mach-O (nested ones first) and runs uicache."""
    lines = ["#!/bin/sh", "set -e", f'APP="{app_dir}"', 'ENTS="$(mktemp)"',
             'trap \'rm -f "$ENTS"\' EXIT']
    plain = [m for m in machos if m not in extensions.values() and m != app_name]
    for rel in sorted(plain, key=lambda p: -p.count("/")):
        lines.append(f'ldid -S "$APP/{rel}"')
    for ext_id, rel in extensions.items():
        lines += [f"cat > \"$ENTS\" <<'PLIST'", entitlements(ext_id, False).rstrip(), "PLIST",
                  f'ldid -S"$ENTS" "$APP/{rel}"']
    lines += [f"cat > \"$ENTS\" <<'PLIST'", entitlements(bundle_id, True).rstrip(), "PLIST",
              f'ldid -S"$ENTS" "$APP/{app_name}"',
              'uicache -p "$APP" 2>/dev/null || uicache', "exit 0", ""]
    postinst = "\n".join(lines)
    postrm = "\n".join([
        "#!/bin/sh",
        'if [ "$1" = remove ] || [ "$1" = purge ]; then',
        f'  uicache -u "{app_dir}" 2>/dev/null || uicache || true',
        "fi", "exit 0", ""])
    return postinst, postrm


def build_deb(app, layout, workdir, debs_dir):
    lay = LAYOUTS[layout]
    with zipfile.ZipFile(app["ipa"]) as z:
        info_name = next(n for n in z.namelist() if n.count("/") == 2 and n.endswith(".app/Info.plist"))
        bundle = info_name.split("/")[1]
        info = plistlib.loads(z.read(info_name))
        root = os.path.join(workdir, f"{app['package']}-{layout}")
        apps_dir = os.path.join(root, lay["prefix"].lstrip("/"), "Applications")
        os.makedirs(apps_dir)
        for member in z.infolist():
            if not member.filename.startswith(f"Payload/{bundle}/"):
                continue
            target = os.path.join(apps_dir, member.filename[len("Payload/"):])
            if member.is_dir():
                os.makedirs(target, exist_ok=True)
                continue
            os.makedirs(os.path.dirname(target), exist_ok=True)
            with z.open(member) as src, open(target, "wb") as dst:
                shutil.copyfileobj(src, dst)
            mode = (member.external_attr >> 16) & 0o777
            os.chmod(target, mode or 0o644)

    app_path = os.path.join(apps_dir, bundle)
    exe = info["CFBundleExecutable"]
    machos, extensions = [], {}
    for dirpath, _, files in os.walk(app_path):
        for f in files:
            full = os.path.join(dirpath, f)
            with open(full, "rb") as fh:
                if fh.read(4) in MACHO:
                    rel = os.path.relpath(full, app_path)
                    machos.append(rel)
                    os.chmod(full, 0o755)
    plugins = os.path.join(app_path, "PlugIns")
    if os.path.isdir(plugins):
        for appex in sorted(os.listdir(plugins)):
            pinfo = plistlib.load(open(os.path.join(plugins, appex, "Info.plist"), "rb"))
            extensions[pinfo["CFBundleIdentifier"]] = f"PlugIns/{appex}/{pinfo['CFBundleExecutable']}"

    version = info["CFBundleShortVersionString"]
    build = str(info.get("CFBundleVersion", "1"))
    deb_version = f"{version}-{build}" if build not in ("", version) else version
    min_os = info.get("MinimumOSVersion", app.get("minOS", "14.0"))

    debian = os.path.join(root, "DEBIAN")
    os.makedirs(debian)
    app_dir = f"{lay['prefix']}/Applications/{bundle}"
    postinst, postrm = scripts(app_dir, exe, info["CFBundleIdentifier"], machos, extensions)
    for name, body in (("postinst", postinst), ("postrm", postrm)):
        with open(os.path.join(debian, name), "w") as f:
            f.write(body)
        os.chmod(os.path.join(debian, name), 0o755)

    size_kb = sum(os.path.getsize(os.path.join(d, f)) for d, _, fs in os.walk(app_path) for f in fs) // 1024
    control = {
        "Package": app["package"],
        "Name": app["name"],
        "Version": deb_version,
        "Architecture": lay["arch"],
        "Description": app["subtitle"],
        "Maintainer": "Jotspot",
        "Author": app.get("author", "Jotspot"),
        "Section": app.get("section", "Applications"),
        "Depends": f"firmware (>= {min_os}), ldid, uikittools",
        "Installed-Size": str(size_kb),
        "Icon": f"{SITE}/apps/{app['slug']}/icon.png",
        "Depiction": f"{SITE}/depiction?p={app['package']}",
        "SileoDepiction": f"{SITE}/depictions/{app['package']}.json",
        "Homepage": app["website"],
    }
    with open(os.path.join(debian, "control"), "w") as f:
        f.write("".join(f"{k}: {v}\n" for k, v in control.items()))

    deb_name = f"{app['package']}_{deb_version}_{lay['arch']}.deb"
    deb_path = os.path.join(debs_dir, deb_name)
    subprocess.run(["dpkg-deb", "--root-owner-group", "-Zxz", "-z9", "-b", root, deb_path],
                   check=True, stdout=subprocess.DEVNULL)
    shutil.rmtree(root)
    return deb_path, control, {"version": version, "build": build, "minOS": min_os}


def packages_entry(control, deb_path, out):
    data = open(deb_path, "rb").read()
    fields = dict(control)
    fields["Filename"] = os.path.relpath(deb_path, out)
    fields["Size"] = str(len(data))
    fields["MD5sum"] = hashlib.md5(data).hexdigest()
    fields["SHA1"] = hashlib.sha1(data).hexdigest()
    fields["SHA256"] = hashlib.sha256(data).hexdigest()
    return "".join(f"{k}: {v}\n" for k, v in fields.items())


def sileo_depiction(app, meta):
    tint = app.get("tint", "#FF5A1F")
    details = [
        {"class": "DepictionScreenshotsView", "itemCornerRadius": 18,
         "itemSize": "{160, 346}" if not app.get("landscape") else "{346, 160}",
         "screenshots": [{"url": f"{SITE}{s}", "accessibilityText": "Screenshot"} for s in app["screenshots"]]},
        {"class": "DepictionMarkdownView", "markdown": app["description"], "useSpacing": True},
        {"class": "DepictionSeparatorView"},
        {"class": "DepictionTableTextView", "title": "Version", "text": f"{meta['version']} ({meta['build']})"},
        {"class": "DepictionTableTextView", "title": "Needs", "text": f"iOS {meta['minOS']} or later"},
        {"class": "DepictionTableTextView", "title": "Developer", "text": app.get("author", "Jotspot")},
        {"class": "DepictionTableButtonView", "title": "Website", "action": app["website"]},
        {"class": "DepictionTableButtonView", "title": "Source code", "action": app["source"]},
    ]
    changes = [{"class": "DepictionSubheaderView", "title": meta["version"], "useBoldText": True},
               {"class": "DepictionMarkdownView", "markdown": app.get("changes", "Packaged for jailbroken devices."), "useSpacing": True}]
    return {
        "minVersion": "0.1", "class": "DepictionTabView", "tintColor": tint,
        "headerImage": f"{SITE}/apps/{app['slug']}/screenshots/{os.path.basename(app['screenshots'][0])}" if app.get("landscape") else None,
        "tabs": [
            {"tabname": "Details", "class": "DepictionStackView", "views": details},
            {"tabname": "Changelog", "class": "DepictionStackView", "views": changes},
        ],
    }


def main():
    out, config_path = sys.argv[1], sys.argv[2]
    config = json.load(open(config_path))
    debs_dir = os.path.join(out, "debs")
    dep_dir = os.path.join(out, "depictions")
    os.makedirs(debs_dir, exist_ok=True)
    os.makedirs(dep_dir, exist_ok=True)
    entries = []
    with tempfile.TemporaryDirectory() as work:
        for app in config["apps"]:
            meta = None
            for layout in app["layouts"]:
                deb, control, meta = build_deb(app, layout, work, debs_dir)
                entries.append(packages_entry(control, deb, out))
                print(f"built {os.path.basename(deb)} ({os.path.getsize(deb) / 1e6:.1f} MB)")
            dep = sileo_depiction(app, meta)
            if dep["headerImage"] is None:
                del dep["headerImage"]
            json.dump(dep, open(os.path.join(dep_dir, f"{app['package']}.json"), "w"), indent=2)

    packages = "\n".join(entries).encode()
    files = {"Packages": packages,
             "Packages.gz": gzip.compress(packages, 9, mtime=0),
             "Packages.bz2": bz2.compress(packages, 9),
             "Packages.xz": lzma.compress(packages),
             "Packages.lzma": lzma.compress(packages, format=lzma.FORMAT_ALONE),
             "Packages.zst": subprocess.run(["zstd", "-19", "-q", "-c"], input=packages,
                                            check=True, capture_output=True).stdout}
    for name, data in files.items():
        open(os.path.join(out, name), "wb").write(data)
    release = [
        "Origin: mistruk",
        "Label: mistruk repo",
        "Suite: stable",
        "Version: 1.0",
        "Codename: ios",
        f"Date: {formatdate(usegmt=True)}",
        "Architectures: iphoneos-arm iphoneos-arm64",
        "Components: main",
        "Description: The home to all my iOS and watchOS shenanigans.",
    ]
    for algo, label in (("md5", "MD5Sum"), ("sha1", "SHA1"), ("sha256", "SHA256")):
        release.append(f"{label}:")
        for name, data in files.items():
            release.append(f" {hashlib.new(algo, data).hexdigest()} {len(data):>8} {name}")
    open(os.path.join(out, "Release"), "w").write("\n".join(release) + "\n")
    print(f"wrote {out}")


if __name__ == "__main__":
    main()
