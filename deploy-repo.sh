#!/usr/bin/env bash
# Publishes the AltStore / SideStore source (repo.mistr.uk) to Cloudflare Pages.
# Run it after a release that has a new IPA. Needs a Cloudflare login once:
# npx wrangler login. The Pages project is "mistr-repo"; repo.mistr.uk is its
# custom domain (added once in the Cloudflare dashboard).
set -euo pipefail
cd "$(dirname "$0")"

OUT=.build/repo
python3 scripts/build-repo.py "$OUT"

if ! npx -y wrangler@4 pages project list 2>/dev/null | grep -q "mistr-repo"; then
    npx -y wrangler@4 pages project create mistr-repo --production-branch main --force
fi
npx -y wrangler@4 pages deploy "$OUT" --project-name mistr-repo --branch main --commit-dirty=true
