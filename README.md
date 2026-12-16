# mistruk Cydia / Sileo repo

This branch is the jailbreak repo served at https://repo.mistr.uk/ (add that URL in Sileo, Zebra or Cydia).
repo.mistr.uk redirects `/Release`, `/Packages*`, `/depictions/*` and `/debs/*` here, so updating
the repo is just a push to this branch. Horizon's debs live on the `cydia` branch of Jotspot/horizon-ios.

To rebuild: `python3 tools/build-cydia.py out tools/apps.json` (point `ipa` in apps.json at the IPAs),
then copy `out/Release`, `out/Packages*` and `out/depictions/` here and the debs to their branches.
`tools/pages/` holds the two files that live on the Cloudflare Pages site itself (depiction.html, 404.html).

## Redeploying repo.mistr.uk

The site has no separate source: each deploy copies the live deployment's file list (the Pages API
returns it) and adds or changes files. The API does not return `_redirects` or `_headers`, so every
deploy must send `tools/pages/_redirects` and `tools/pages/_headers` again, or the Cydia repo breaks.
Keep `/404.html`, `/depiction.html` and `/CydiaIcon.png` (same asset as `/icon.png`) in the manifest.
