#!/usr/bin/env bash
# Build the site and push to production.
# Prerequisites: SSH key loaded; DEPLOY_USER and DEPLOY_HOST set to the server
# login name and the ssh target (neither committed: public repo); the target
# in known_hosts; DAWN_SITE_CDN naming the cache in front of the pages.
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
# CDN that does not run the Playground: a deploy without it ships a Playground
# that calls the CDN and gets 404 (2026-10-08), and play-live-check still
# passed because it never looked at what the page points at. So this script
# refuses an empty value and checks the built pages carry it. Where the origin
# server answers /api on the site's own host, the value is the site origin
# itself: an absolute same-origin endpoint, still not empty.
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

# Three things this script used to derive from one name are separate now:
# where it logs in (DEPLOY_HOST), where the pages are served (site_origin)
# and where the pages send Playground requests (DAWN_SITE_PLAY_ORIGIN). The
# site's own host sits behind a caching proxy that does not carry ssh, and
# the Playground may run on more than one machine, so none of the three is
# guessed from another: the ssh target is named by the caller, and the site's
# own host is refused as one.
SITE_BASE=/var/www/dawnlang
deploy_host="${DEPLOY_HOST:-}"
if [ -z "$deploy_host" ]; then
  echo "refusing to deploy: DEPLOY_HOST is unset or empty." >&2
  echo "  Name the server that holds $SITE_BASE as the ssh target; it is not derived." >&2
  exit 1
fi
if ! printf '%s' "$deploy_host" | grep -Eq '^[A-Za-z0-9][A-Za-z0-9.:-]*$'; then
  echo "refusing to deploy: DEPLOY_HOST is not a host name or address." >&2
  exit 1
fi
if [ "$deploy_host" = "$site_host" ]; then
  echo "refusing to deploy: DEPLOY_HOST is the site's own host ($site_host)." >&2
  echo "  That name resolves to the CDN in front of the pages, which does not carry ssh;" >&2
  echo "  name the origin server instead." >&2
  exit 1
fi
HOST="${DEPLOY_USER:?set DEPLOY_USER to the server login name}@$deploy_host"
export DAWN_WASM_CC="${DAWN_WASM_CC:-clang-20}"

# Which cache sits in front of the pages, chosen every time: the deploy used to
# skip the purge whenever the server lacked the previous CDN's helper, and a
# skipped purge under an HTML cache is a deploy nobody sees. `cloudflare`
# purges from this machine with a zone-scoped token (scripts/site-cdn.py has
# why and how); `qiniu` runs the previous CDN's helper on the server; `none`
# says out loud that nothing caches the pages.
site_cdn="${DAWN_SITE_CDN:-}"
case "$site_cdn" in
  cloudflare)
    if ! python3 -B scripts/site-cdn.py check-cf; then
      echo "refusing to deploy: DAWN_SITE_CDN=cloudflare needs DAWN_CF_ZONE_ID and a private DAWN_CF_TOKEN_FILE." >&2
      exit 1
    fi ;;
  qiniu|none) ;;
  *)
    echo "refusing to deploy: DAWN_SITE_CDN is \"$site_cdn\"; want cloudflare, qiniu or none." >&2
    echo "  It names the cache whose pages this deploy must purge; there is no default." >&2
    exit 1 ;;
esac

play_origin="${DAWN_SITE_PLAY_ORIGIN:-}"
if [ -z "$play_origin" ]; then
  echo "refusing to deploy: DAWN_SITE_PLAY_ORIGIN is unset or empty." >&2
  echo "  The production pages are served by a CDN that does not run the Playground;" >&2
  echo "  without its origin the page would call the CDN and get 404." >&2
  echo "  Set it to a bare origin: the API host, or the site origin when the" >&2
  echo "  origin server answers /api on it (e.g. DAWN_SITE_PLAY_ORIGIN=$site_origin)." >&2
  exit 1
fi
if ! printf '%s' "$play_origin" | grep -Eq '^https?://[A-Za-z0-9.:-]+$'; then
  echo "refusing to deploy: DAWN_SITE_PLAY_ORIGIN is \"$play_origin\", not an origin." >&2
  echo "  Want http(s)://host[:port] with no path and no trailing slash," >&2
  echo "  e.g. $site_origin" >&2
  exit 1
fi

play_origins="${DAWN_SITE_PLAY_ORIGINS:-}"
want_play_endpoints=""
if [ -n "$play_origins" ]; then
  # Parse comma-separated bare origins without dropping trailing empty items.
  play_origin_count=0
  seen_play_origins=" "
  rest_origins="${play_origins},"
  while [ -n "$rest_origins" ]; do
    item="${rest_origins%%,*}"
    rest_origins="${rest_origins#*,}"
    item="${item#"${item%%[![:space:]]*}"}"
    item="${item%"${item##*[![:space:]]}"}"
    if [ -z "$item" ]; then
      echo "refusing to deploy: DAWN_SITE_PLAY_ORIGINS contains an empty item." >&2
      exit 1
    fi
    if ! printf '%s' "$item" | grep -Eq '^https?://[A-Za-z0-9.:-]+$'; then
      echo "refusing to deploy: DAWN_SITE_PLAY_ORIGINS item \"$item\" is not an origin." >&2
      echo "  Want comma-separated http(s)://host[:port] with no path and no trailing slash." >&2
      exit 1
    fi
    case "$seen_play_origins" in
      *" $item "*)
        echo "refusing to deploy: DAWN_SITE_PLAY_ORIGINS contains duplicate origin \"$item\"." >&2
        exit 1 ;;
    esac
    seen_play_origins="${seen_play_origins}${item} "
    play_origin_count=$((play_origin_count + 1))
    want_play_endpoints="${want_play_endpoints:+${want_play_endpoints} }${item}/api/run"
  done
  if [ "$play_origin_count" -lt 2 ] || [ "$play_origin_count" -gt 4 ]; then
    echo "refusing to deploy: DAWN_SITE_PLAY_ORIGINS must name 2 to 4 origins (got $play_origin_count)." >&2
    exit 1
  fi
fi

# The qiniu helper lives on the server; check it is there before building
# rather than after the files are live.
if [ "$site_cdn" = qiniu ]; then
  # shellcheck disable=SC2029  # ~ is the host's
  if ! ssh "$HOST" "test -f ~/qiniu-cdn-domain.py"; then
    echo "refusing to deploy: DAWN_SITE_CDN=qiniu but $deploy_host has no ~/qiniu-cdn-domain.py." >&2
    exit 1
  fi
fi

stamp="$(mktemp)"
plan_dir="$(mktemp -d)"
trap 'rm -rf "$stamp" "$plan_dir"' EXIT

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
if [ -n "$play_origins" ]; then
  want_play_version="$(sed -n 's/^pub const VERSION: String = "\(.*\)"$/\1/p' selfhost/src/version.dawn)"
  for page in site/dist/playground.html site/dist/zh/playground.html; do
    if ! grep -qF "data-endpoints=\"$want_play_endpoints\"" "$page" 2>/dev/null; then
      echo "refusing to deploy: $page does not carry data-endpoints=\"$want_play_endpoints\"." >&2
      exit 1
    fi
    if [ -n "$want_play_version" ] && ! grep -qF "data-version=\"$want_play_version\"" "$page" 2>/dev/null; then
      echo "refusing to deploy: $page does not carry data-version=\"$want_play_version\"." >&2
      exit 1
    fi
  done
fi

# Rollback point, as in playground/deploy/redeploy.sh: the live site tree is
# copied to $BACKUP_DIR/.prev-<live version>-<UTC stamp>-site, newest 3 kept
# (scripts/deploy-backup.sh). The live version is read from the marker this
# script ships in the tree (.dawn-version, written below), so the first deploy
# after the marker was introduced is labelled `unknown`. Fails closed; a rerun
# of a run that stopped before its --done below keeps that run's copy.
# DAWN_DEPLOY_NO_BACKUP=1 skips it. DEPLOY.md, "Rollback", says how to restore.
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

# The upload, in an order no visitor sees half of (scripts/site-cdn.py has the
# reasons). It used to be one `rsync --delete`, which removed the previous
# release's fingerprinted assets while pages naming them were still open in
# browsers and still held at the edge. Now: read what the server holds and the
# manifest the previous deploy left there; upload the new fingerprinted
# assets; then the pages and every other file, each replaced by rename; then
# delete what this release no longer ships, except the fingerprinted files the
# release just replaced, which stay until the next deploy. Nothing is deleted
# before the pages that stop naming it are live.
echo "=== reading what $deploy_host holds now ==="
# shellcheck disable=SC2029
if ! ssh "$HOST" "if [ -d '$SITE_BASE/dist' ]; then cd '$SITE_BASE/dist' && find . -type f -printf '%P\\0'; fi" \
    >"$plan_dir/remote.list0" ||
  ! ssh "$HOST" "cat '$SITE_BASE/dist/.dawn-manifest' 2>/dev/null || true" >"$plan_dir/prev.manifest"; then
  echo "error: could not read $SITE_BASE/dist on $deploy_host; nothing was deployed." >&2
  exit 1
fi
python3 -B scripts/site-cdn.py plan --dist site/dist --remote-list "$plan_dir/remote.list0" \
  --prev-manifest "$plan_dir/prev.manifest" --origin "$site_origin" --out "$plan_dir"

echo "=== deploying to ${site_origin#https://}: new fingerprinted assets ==="
rsync -avz --from0 --files-from="$plan_dir/hashed.list0" site/dist/ "$HOST:$SITE_BASE/dist/"
echo "=== deploying to ${site_origin#https://}: pages and the other files ==="
if ! rsync -avz --from0 --files-from="$plan_dir/rest.list0" site/dist/ "$HOST:$SITE_BASE/dist/"; then
  echo "error: the pages were only partly replaced; every page still finds its assets." >&2
  echo "  Rerun this deploy, or restore the rollback copy (playground/deploy/DEPLOY.md, \"Rollback copies\")." >&2
  exit 1
fi
echo "=== removing what this release no longer ships ==="
# shellcheck disable=SC2029
if ! ssh "$HOST" "cd '$SITE_BASE/dist' && xargs -0 -r rm -f -- && find . -mindepth 1 -type d -empty -delete" \
    <"$plan_dir/delete.list0"; then
  echo "warning: could not remove the files this release dropped; the next deploy retries." >&2
fi
# The tree is live: the next deploy copies it (a failed purge below does not
# change that).
# shellcheck disable=SC2029
if ! ssh "$HOST" bash -s -- --done "$BACKUP_DIR" site <scripts/deploy-backup.sh; then
  echo "warning: could not clear $BACKUP_DIR/.deploy-pending-site; remove it by hand" >&2
fi

# The pages sit behind a cache that holds HTML (docs/site-cdn-design.md), so
# a deploy is not seen until the old pages are purged, and it is not done
# until the public origin is read back and serves this build. Either failing
# exits non-zero: the files are live at the origin, so this is not "nothing
# happened", but it is not a finished release either, and printing "done"
# over it is how a deploy went unseen before.
not_accepted() {
  echo "error: $1" >&2
  echo "  The new files ARE live at the origin, but the release is NOT accepted:" >&2
  echo "  rerun the purge (playground/deploy/DEPLOY.md, \"Purging the site cache\") or this deploy." >&2
  exit 1
}
case "$site_cdn" in
  cloudflare)
    echo "=== purging the Cloudflare cache ($(wc -l <"$plan_dir/purge.urls") URLs) ==="
    python3 -B scripts/site-cdn.py purge --urls "$plan_dir/purge.urls" ||
      not_accepted "the Cloudflare purge did not succeed." ;;
  qiniu)
    echo "=== purging the qiniu page cache ==="
    # shellcheck disable=SC2029  # the URL is this side's; ~ is the host's
    ssh "$HOST" "python3 ~/qiniu-cdn-domain.py refresh-dirs $site_origin/" ||
      not_accepted "the qiniu purge did not succeed." ;;
  none)
    echo "=== DAWN_SITE_CDN=none: no cache to purge ===" ;;
esac
echo "=== reading the public pages back ==="
python3 -B scripts/site-cdn.py verify --dist site/dist --origin "$site_origin" --play-origin "$play_origin" ||
  not_accepted "$site_origin does not serve this build yet."

echo "=== done ==="
echo "$site_origin"
