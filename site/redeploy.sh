#!/usr/bin/env bash
# Build the site and push to production.
# Prerequisites: SSH key loaded, user added to dawnop.com's known_hosts,
# DEPLOY_USER set to the server login name (not committed: public repo).
#
# The wasm half is why this is more than build-then-rsync (#319). site/build.sh
# treats a missing wasm toolchain as a warning, on purpose: CI has none and the
# rest of the site must still build there. The generator then writes
# placeholder text where the three reactors go, and the Demo page's two demos
# and every page's search panel stop working. That is the right trade for a
# build and the wrong one for a deploy, so this script holds the line the build
# does not: the deploying machine defaults to the compiler known to work
# (clang 18 crashes on the exception tag every reactor carries), and nothing is
# rsynced unless all three reactors were rebuilt by this run and are real wasm.
#
# "Rebuilt by this run", not just "present": site/build/ is not cleaned between
# builds, and build.sh only deletes a reactor whose own build failed. With no
# toolchain at all it skips the step and leaves whatever an older build left,
# so a reactor from last month would pass a presence check. The stamp below is
# what tells the two apart.
#
# The Playground origin is the same kind of hole. site/build.sh lets
# DAWN_SITE_PLAY_ORIGIN default to empty, which is right for development (the
# page calls its own /api) and wrong for production, where the pages sit on a
# CDN with no /api at all: a deploy without it ships a Playground that calls
# the CDN and gets 404 (2026-10-08), and play-live-check still passed because
# it never looked at what the page points at. So this script refuses an empty
# value and checks the built pages carry it.
set -euo pipefail

# Site preparation and its JVM oracle require the JAR product explicitly.
export DAWN_SEED_CHAIN=jar
# The repo is resolved from this script's own location, never from $PWD: on
# 2026-10-08 an agent's `cd` into a deleted worktree failed, the script ran
# from the wrong checkout and shipped the wrong commit. So the caller names the
# commit it means to ship (DAWN_DEPLOY_COMMIT, the full sha) and the script
# refuses unless its own checkout is exactly that commit and has no tracked
# changes. This runs before anything is built or sent.
repo="$(cd "$(dirname "$0")/.." && pwd)" || { echo "error: cannot resolve the repo from $0" >&2; exit 1; }
want_commit="${DAWN_DEPLOY_COMMIT:-}"
if ! printf '%s' "$want_commit" | grep -Eq '^[0-9a-f]{40}$'; then
  echo "refusing to deploy: DAWN_DEPLOY_COMMIT must be the full 40-hex commit sha to ship." >&2
  echo "  got: \"$want_commit\"" >&2
  echo "  e.g. DAWN_DEPLOY_COMMIT=\$(git rev-parse HEAD) in the checkout you mean to deploy" >&2
  exit 1
fi
have_commit="$(git -C "$repo" rev-parse HEAD)"
if [ "$have_commit" != "$want_commit" ]; then
  echo "refusing to deploy: this checkout ($repo) is not the requested commit." >&2
  echo "  DAWN_DEPLOY_COMMIT: $want_commit" >&2
  echo "  git rev-parse HEAD: $have_commit" >&2
  exit 1
fi
if [ -n "$(git -C "$repo" status --porcelain --untracked-files=no)" ]; then
  echo "refusing to deploy: the checkout has uncommitted changes to tracked files (HEAD $have_commit)." >&2
  git -C "$repo" status --porcelain --untracked-files=no >&2
  exit 1
fi
cd "$repo"

# The public origin, named once in scripts/repo.env (DAWN_SITE_ORIGIN in the
# environment wins). It is what the CDN purge refreshes and what this prints.
site_origin="${DAWN_SITE_ORIGIN:-$(. scripts/repo.env && printf '%s' "$DAWN_SITE_ORIGIN")}"
[ -n "$site_origin" ] || { echo "error: scripts/repo.env names no DAWN_SITE_ORIGIN" >&2; exit 1; }
site_host="${site_origin#https://}"
site_host="${site_host%%/*}"
play_host="play.${site_host}"
HOST="${DEPLOY_USER:?set DEPLOY_USER to the server login name}@${DEPLOY_HOST:-$play_host}"
export DAWN_WASM_CC="${DAWN_WASM_CC:-clang-20}"

play_origin="${DAWN_SITE_PLAY_ORIGIN:-}"
if [ -z "$play_origin" ]; then
  echo "refusing to deploy: DAWN_SITE_PLAY_ORIGIN is unset or empty." >&2
  echo "  The production pages are served by a CDN that has no /api; without the" >&2
  echo "  Playground's origin the page would call the CDN and get 404." >&2
  echo "  Set it to a bare origin, e.g. DAWN_SITE_PLAY_ORIGIN=https://$play_host" >&2
  exit 1
fi
if ! printf '%s' "$play_origin" | grep -Eq '^https?://[A-Za-z0-9.:-]+$'; then
  echo "refusing to deploy: DAWN_SITE_PLAY_ORIGIN is \"$play_origin\", not an origin." >&2
  echo "  Want http(s)://host[:port] with no path and no trailing slash," >&2
  echo "  e.g. https://$play_host" >&2
  exit 1
fi

stamp="$(mktemp)"
trap 'rm -f "$stamp"' EXIT

echo "=== building (DAWN_WASM_CC=$DAWN_WASM_CC) ==="
./site/build.sh

# A reactor is wasm when its first four bytes are the wasm magic, "\0asm".
# The generator's placeholder is a line of text and fails this.
is_wasm() {
  [ "$(head -c 4 "$1" | od -An -tx1 | tr -d ' \n')" = "0061736d" ]
}

bad=0
for name in counter todo search; do
  for f in "site/build/tea/$name.wasm" "site/dist/assets/tea-$name.wasm"; do
    if [ ! -f "$f" ]; then
      echo "error: $f is missing" >&2
      bad=1
    elif ! is_wasm "$f"; then
      echo "error: $f is not wasm (the generator's placeholder?)" >&2
      bad=1
    elif [ "${f#site/build/}" != "$f" ] && [ ! "$f" -nt "$stamp" ]; then
      echo "error: $f was not rebuilt by this run (left over from an older build)" >&2
      bad=1
    fi
  done
done
if [ "$bad" != 0 ]; then
  echo "refusing to deploy: the Demo page and the search panel would ship broken." >&2
  echo "  build.sh printed why above; point DAWN_WASM_CC at a clang that builds" >&2
  echo "  wasm32 reactors (Debian/Ubuntu: clang-20 lld wasi-libc libclang-rt-20-dev-wasm32)." >&2
  exit 1
fi

# The built pages must point at that origin, in both languages.
for page in site/dist/playground.html site/dist/zh/playground.html; do
  if ! grep -qF "data-endpoint=\"$play_origin/api/run\"" "$page" 2>/dev/null; then
    echo "refusing to deploy: $page does not carry data-endpoint=\"$play_origin/api/run\"." >&2
    exit 1
  fi
done

# Rollback point, as in playground/deploy/redeploy.sh: the live site tree is
# copied to $BACKUP_DIR/.prev-<live version>-<UTC stamp>-site, newest 3 kept
# (scripts/deploy-backup.sh). The live version is read from the marker this
# script ships in the tree (.dawn-version, written below), so the first deploy
# after the marker was introduced is labelled `unknown`. Fails closed; a rerun
# of a run that stopped before its --done below keeps that run's copy.
# DAWN_DEPLOY_NO_BACKUP=1 skips it. DEPLOY.md, "Rollback", says how to restore.
SITE_BASE=/var/www/dawnlang
BACKUP_DIR="${DAWN_BACKUP_DIR:-/opt/dawn}"
if [ "${DAWN_DEPLOY_NO_BACKUP:-}" = 1 ]; then
  echo "warning: DAWN_DEPLOY_NO_BACKUP=1, deploying without a rollback copy" >&2
else
  echo "=== keeping a rollback copy on $HOST ==="
  # shellcheck disable=SC2029
  if ! ssh "$HOST" bash -s -- "$BACKUP_DIR" "$SITE_BASE" site "file:$SITE_BASE/dist/.dawn-version" \
      "$want_commit" dist <scripts/deploy-backup.sh; then
    echo "error: could not make a rollback copy; nothing was deployed." >&2
    echo "  Free some space, or set DAWN_DEPLOY_NO_BACKUP=1 to deploy without one." >&2
    exit 1
  fi
fi
sed -n 's/^pub const VERSION: String = "\(.*\)"$/\1/p' selfhost/src/version.dawn >site/dist/.dawn-version

echo "=== deploying to ${site_origin#https://} ==="
rsync -avz --delete site/dist/ "$HOST:$SITE_BASE/dist/"
# The tree is live: the next deploy copies it (a failed purge below does not
# change that).
# shellcheck disable=SC2029
if ! ssh "$HOST" bash -s -- --done "$BACKUP_DIR" site <scripts/deploy-backup.sh; then
  echo "warning: could not clear $BACKUP_DIR/.deploy-pending-site; remove it by hand" >&2
fi

# The pages sit behind a CDN that caches HTML for ten minutes
# (docs/site-cdn-design.md), so without a purge a deploy is invisible for up
# to that long. Assets need none: their names carry a content hash. The purge
# runs on the deploy host because the CDN credentials live there and never
# leave it; this side only knows the script's path. A failed purge does not
# fail the deploy: the files are already live at the origin and the cache
# expires on its own, so the worst case is the ten-minute wait we had anyway.
# SITE_CDN_PURGE=0 skips it (e.g. a deploy to an origin not behind the CDN).
if [ "${SITE_CDN_PURGE:-1}" != 0 ]; then
  # shellcheck disable=SC2029  # the URL is this side's; ~ is the host's
  if ssh "$HOST" "test -f ~/qiniu-cdn-domain.py" >/dev/null 2>&1; then
    echo "=== purging the CDN page cache ==="
    if purge_out="$(ssh "$HOST" "python3 ~/qiniu-cdn-domain.py refresh-dirs $site_origin/" 2>&1)"; then
      echo "$purge_out"
    else
      echo "warning: CDN purge failed; pages refresh when the cache expires (ten minutes)" >&2
      [ -n "$purge_out" ] && echo "$purge_out" >&2
    fi
  fi
fi

echo "=== done ==="
echo "$site_origin"
