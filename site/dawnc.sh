#!/usr/bin/env bash
# Sourced, not run: `site_dawnc` prints the path of the native driver (dawnc)
# that the site's scripts run the generator with, and `site_prog` the path of a
# project built once with it. Run from the repo root.
#
# Where dawnc comes from, and why this one of the three candidates:
#
#   DAWNC_BIN=<path>   an explicit binary wins. It is what site/build.sh has
#                      always honoured for the TEA reactors, and it is the
#                      escape hatch for a machine that already has one built.
#   the prepared tool  otherwise, `site/inputs.py check` resolves the binary
#                      site/prepare.sh already built and independently
#                      verified against the current build closure
#                      (docs/site-prepare-native-design.md). This file no
#                      longer builds anything itself: bootstrap belongs to
#                      prepare alone, never to build.sh or a standalone caller
#                      (section 2.3), so a checkout that has not been prepared
#                      fails here with a pointer to site/prepare.sh rather than
#                      building on demand.
#   a release's        not used. `dawnc-linux-x86_64` of a release is the
#   dawnc binary       compiler of that tag, which is one or more commits
#                      behind HEAD while the generator, the language features it
#                      uses and the runtime it links move with HEAD. A site
#                      build that only works once the next release is out is
#                      the failure the seed protocol (docs/bootstrap.md) exists
#                      to prevent. It would also have to be fetched, and the
#                      deploy machine builds offline.
#
# The two keys below are the only definition of "is this binary still the one
# this tree would build". Both the local cache (compare the key stored beside
# the binary) and CI's actions/cache (site/cache-keys.sh prints them) use these
# functions, so the two cannot drift. In CI a hit restores the binary and its
# stored key, and the local comparison then still runs: a stale restore is
# rebuilt, never used.
#
# Everything this file builds lives in one directory, so CI caches one path and a
# program added to site/native-progs.txt needs no new cache step.

site_native_dir=site/build/native
site_native_progs=site/native-progs.txt

# Messages go to stderr: stdout is the path, for `$(site_dawnc)`.

# site_dawnc_stamp: what the prepared dawnc is keyed on. The same cheap,
# build-free computation site/inputs.py's own freshness check uses
# (site/native_tool.py capture): the native build closure identity from the
# source tree and lock files alone, so no JVM and no ./bin/dawn (D12-3 K5).
# Needs only python3 and git, so CI can compute it before restoring its cache.
# It no longer moves on every change under selfhost/, only on one that reaches
# the native build closure.
site_dawnc_stamp() {
  python3 site/native_tool.py capture |
    python3 -c 'import json, sys; print(json.load(sys.stdin)["compilation_without_toolchain_sha256"])'
}

site_dawnc() {
  if [ -n "${DAWNC_BIN:-}" ]; then
    printf '%s\n' "$DAWNC_BIN"
    return 0
  fi
  # Never builds (docs/site-prepare-native-design.md section 2.3): the prepared
  # tool's own receipt is the only cache this reads, and bootstrap is prepare's
  # job alone.
  python3 site/inputs.py check || {
    echo "  run site/prepare.sh first" >&2
    return 1
  }
}

# site_prog_key <project-dir>: a sha256 over exactly what `dawnc build` reads:
#   - the dawnc stamp (the native build closure identity, which covers std and
#     runtime/c because both are embedded in the dawnc that compiles it; with
#     DAWNC_BIN the binary's own hash stands in for it);
#   - every `*.dawn` and `dawn.toml` under the project directory and under each
#     path dependency, transitively (`[deps]` entries of the form
#     `name = "relative/path"` are followed; these projects have no java-deps
#     or vendored jars, and a dependency of another kind would have to be added
#     here).
#   - the files named by <project>/inputs.txt, when it exists.
# Not in the key, on purpose: data the program reads when it runs (docs/,
# examples/, assets), which the binary reads on every run as `dawnc run` did.
site_prog_key() {
  local proj="$1" stamp
  local seen=" " queue="$proj" dir toml dep files=""
  if [ -n "${DAWNC_BIN:-}" ]; then
    stamp="bin:$(sha256sum "$DAWNC_BIN" | cut -d' ' -f1)"
  else
    stamp="$(site_dawnc_stamp)"
  fi
  while [ -n "$queue" ]; do
    dir="${queue%%$'\n'*}"
    if [ "$queue" = "$dir" ]; then queue=""; else queue="${queue#*$'\n'}"; fi
    case "$seen" in *" $dir "*) continue ;; esac
    seen="$seen$dir "
    toml="$dir/dawn.toml"
    [ -f "$toml" ] || { echo "error: $toml is missing" >&2; return 1; }
    files="$files$(find "$dir" \( -name build -o -name dist -o -name node_modules \) -prune -o \
      -type f \( -name '*.dawn' -o -name dawn.toml \) -print | sort)"$'\n'
    while IFS= read -r dep; do
      [ -n "$dep" ] || continue
      dep="$(cd "$dir/$dep" 2>/dev/null && pwd -P)" || { echo "error: $toml: a dependency path does not exist" >&2; return 1; }
      dep="${dep#"$(pwd -P)"/}"
      queue="${queue:+$queue$'\n'}$dep"
    done < <(awk '/^\[/ { in_deps = ($0 == "[deps]") }
                  in_deps && /=[ ]*"[^"]*"/ { match($0, /"[^"]*"/); print substr($0, RSTART + 1, RLENGTH - 2) }' "$toml")
  done
  # Files outside the project that it is generated from (site/gpu-map/harness):
  # `inputs.txt` beside its dawn.toml lists them, one repo-relative path a line.
  local extra=""
  if [ -f "$proj/inputs.txt" ]; then
    extra="$(grep -v '^[[:space:]]*\(#\|$\)' "$proj/inputs.txt" | sort -u | xargs sha256sum)" || return 1
  fi
  { printf 'stamp\t%s\n' "$stamp"; printf '%s' "$files" | grep -v '^$' | sort -u | xargs sha256sum
    printf '%s\n' "$extra"; } |
    sha256sum | cut -d' ' -f1
}

# site_prog_dir <name>: the project directory site/native-progs.txt gives a name.
site_prog_dir() {
  awk -v n="$1" '$1 == n { print $2; found = 1 } END { exit !found }' "$site_native_progs" ||
    { echo "error: $1 is not listed in $site_native_progs" >&2; return 1; }
}

# site_prog_keys: "<name> <key>" for every program in site/native-progs.txt.
site_prog_keys() {
  local name dir
  while read -r name dir; do
    case "$name" in ''|'#'*) continue ;; esac
    printf '%s %s\n' "$name" "$(site_prog_key "$dir")" || return 1
  done < "$site_native_progs"
}

# site_prog <name>: prints the path of that program (a project listed in
# site/native-progs.txt) built once
# with `dawnc build <project-dir> -o site/build/native/<name>` (the way the Playground
# runner is built), so later runs execute the binary instead of paying the
# emit-and-cc of `dawnc run` every time (22s for the generator, 9s for the
# search probe; the programs themselves run in a fraction of that). Rebuilt when
# site_prog_key differs from the key stored beside the binary, or the binary is
# missing.
site_prog() {
  local name="$1" proj out dawnc key
  proj="$(site_prog_dir "$name")" || return 1
  out="$site_native_dir/$name"
  key="$(site_prog_key "$proj")" || return 1
  if [ ! -x "$out" ] || [ "$(cat "$out.key" 2>/dev/null)" != "$key" ]; then
    dawnc="$(site_dawnc)" || return 1
    echo "  building $proj with dawnc build..." >&2
    "$dawnc" build "$proj" -o "$out" >&2 || return 1
    printf '%s\n' "$key" > "$out.key"
  fi
  printf '%s\n' "$out"
}
