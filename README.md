# mistruk Cydia / Sileo repo

This branch is the jailbreak repo served at https://repo.mistr.uk/ (add that URL in Sileo, Zebra or Cydia).
repo.mistr.uk redirects `/Release`, `/Packages*`, `/depictions/*` and `/debs/*` here, so updating
the repo is just a push to this branch. Horizon's debs live on the `cydia` branch of Jotspot/horizon-ios.

To rebuild: `python3 tools/build-cydia.py out tools/apps.json` (point `ipa` in apps.json at the IPAs),
then copy `out/Release`, `out/Packages*` and `out/depictions/` here and the debs to their branches.
`tools/pages/` holds the two files that live on the Cloudflare Pages site itself (depiction.html, 404.html).
