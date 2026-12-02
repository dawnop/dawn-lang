#!/usr/bin/env bash
# The two guards standing in front of the bootstrap, driven against the cases
# they exist to refuse.
#
#   ./scripts/bootstrap-guards/run.sh
#
# Neither guard is observable from a green build. `bin/dawn` decides whether to
# rebuild by hashing what it believes the compiler is a function of, and an
# input it forgot looks exactly like an input that did not change: the jar is
# stale, everything works, and nothing says a word. `scripts/seedjar.sh`
# decides whether the seed may be used at all, and a seed that passes and a
# seed that was never checked produce the same output too.
#
# So this moves one thing at a time and requires the answer to move with it.
# The control cases matter as much as the positive ones -- a stamp that changes
# for any edit anywhere proves nothing, and a resolver that refuses everything
# is not a resolver. The bin/dawn half lives in launcher-contract.sh, invoked
# below; the seed and release halves are driven here directly.
#
# No JVM, no network, no seed download: everything runs against temporary
# roots built out of copies and fake compiler roles.
set -uo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

work="$(mktemp -d "${TMPDIR:-/tmp}/bootstrap-guards.XXXXXX")"
trap 'rm -rf "$work"' EXIT

fail=0
ok() { echo "PASS  $1"; }
bad() {
  echo "FAIL: $1" >&2
  fail=1
}

file_sha256() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | awk '{print $1}'
  else
    return 1
  fi
}

# ---------------------------------------------------------------------------
# TOOL-14: the selfhost cache generation contract.
#
# bin/dawn's input coverage, fail-closed manifest consumer, framed digests,
# staging, promotion order and execution pairing live in their own offline
# contract, driven end to end through fake compiler roles and one compiling
# launcher mutant per assertion family (launcher-contract.sh +
# mutate-launcher.py). It prints its own PASS lines; this wrapper only folds
# its verdict into the gate.
# ---------------------------------------------------------------------------
if bash "$root/scripts/bootstrap-guards/launcher-contract.sh"; then
  ok "the selfhost cache generation contract holds"
else
  bad "the selfhost cache generation contract is broken"
fi

# replay-bootstrap is too expensive for CI, but its seed/std selection is a
# command-shape contract. Drive that shape through fake compiler roles and keep
# the real fixed-point replay as a release-time check.
if bash "$root/scripts/bootstrap-guards/replay-contract.sh"; then
  ok "the replay bootstrap pairs stage 1 with the seed's own std"
else
  bad "the replay bootstrap can mix a seed with the checkout std"
fi

# The collector each process shape starts with: compiles keep SerialGC, `dawn
# lsp` runs ParallelGC, and the three copies of the compile options plus the
# LSP bench's copy of the server's agree. A server back on SerialGC answers the
# same, only later, so nothing else here would notice. The self-test turns one
# regression per assertion red.
if python3 "$root/scripts/check-launcher-jvm-opts.py" &&
    python3 "$root/scripts/check-launcher-jvm-opts.py" --selftest > "$work/jvm-opts-selftest.out"; then
  ok "the launcher starts the language server and compiles with their own collectors"
else
  bad "the launcher's JVM options or their copies drifted"
fi

# ---------------------------------------------------------------------------
# TOOL-16: the seed resolver is fail-closed.
#
# Its preconditions -- a recorded digest for the pinned tag, a hasher on PATH
# -- used to warn and return 0 when absent, so the one occurrence that mattered
# (bump seed-release.txt, forget to add the digest) turned the gate off for
# every build and every CI job while looking like a release omission.
#
# Driven through a root of its own with a pre-filled cache, so nothing here
# downloads anything.
# ---------------------------------------------------------------------------
sroot="$work/seedroot"
mkdir -p "$sroot/scripts" "$sroot/.dawn/seeds/v9.9.9"
cp "$root/scripts/seedjar.sh" "$sroot/scripts/"
printf 'v9.9.9\n' > "$sroot/scripts/seed-release.txt"
printf 'this is the seed jar\n' > "$sroot/.dawn/seeds/v9.9.9/seed.jar"
if ! want=$(file_sha256 "$sroot/.dawn/seeds/v9.9.9/seed.jar"); then
  echo "FAIL: no usable SHA-256 tool for the seed fixture" >&2
  exit 1
fi

# resolve the seed in a subshell so an `exit 1` inside it stops there
try_seed() { # -> exit code, output in $work/seed.txt
  (
    ROOT="$sroot"
    export ROOT
    # shellcheck disable=SC1091
    . "$sroot/scripts/seedjar.sh"
    seed_jar
  ) > "$work/seed.txt" 2>&1
}

printf '%s  v9.9.9\n' "$want" > "$sroot/scripts/seed-checksums.txt"
if try_seed && [ "$(cat "$work/seed.txt")" = "$sroot/.dawn/seeds/v9.9.9/seed.jar" ]; then
  ok "a cached seed with a matching digest resolves"
else
  bad "the resolver refused a seed that matches its recorded digest"
  sed 's/^/  | /' "$work/seed.txt" >&2
fi

printf '%064d  v9.9.9\n' 0 > "$sroot/scripts/seed-checksums.txt"
if try_seed; then
  bad "a seed whose digest does not match was used anyway"
else
  ok "a seed whose digest does not match is refused"
fi

: > "$sroot/scripts/seed-checksums.txt"
if try_seed; then
  bad "a seed with no recorded digest was used anyway (fail-open)"
  sed 's/^/  | /' "$work/seed.txt" >&2
else
  ok "a seed with no recorded digest is refused"
fi

if DAWN_SEED_ALLOW_UNVERIFIED=1 try_seed; then
  ok "DAWN_SEED_ALLOW_UNVERIFIED re-opens the unrecorded case"
else
  bad "the opt-out does not opt out"
  sed 's/^/  | /' "$work/seed.txt" >&2
fi

# No hasher: the other precondition, and the other thing that used to warn and
# continue. seed_sha_of is redefined rather than PATH emptied -- an empty PATH
# also breaks the awk that reads the table, which would make this pass for the
# wrong reason.
printf '%s  v9.9.9\n' "$want" > "$sroot/scripts/seed-checksums.txt"
if (
  ROOT="$sroot"
  export ROOT
  # shellcheck disable=SC1091
  . "$sroot/scripts/seedjar.sh"
  # shellcheck disable=SC2317 # seed_jar invokes this override indirectly
  seed_sha_of() { echo ""; }
  seed_jar
) > "$work/seed.txt" 2>&1; then
  bad "a seed was used on a machine with no way to hash it"
else
  ok "no way to hash the seed is refused rather than warned about"
fi

# ---------------------------------------------------------------------------
# TOOL-15: the seed's std is verified on the same terms as its jar.
#
# It used to be verified on no terms at all: `modules.txt` exists, use it. Both
# are stage-1 inputs and the cache is a writable directory, so half the
# bootstrap could be swapped with the jar checksum still green.
# ---------------------------------------------------------------------------
mkdir -p "$sroot/.dawn/seeds/std-v9.9.9"
printf 'str\n' > "$sroot/.dawn/seeds/std-v9.9.9/modules.txt"
printf 'pub fn f() -> Int = 1\n' > "$sroot/.dawn/seeds/std-v9.9.9/str.dawn"
std_want=$(
  ROOT="$sroot"
  export ROOT
  # shellcheck disable=SC1091
  . "$sroot/scripts/seedjar.sh"
  seed_tree_sha "$sroot/.dawn/seeds/std-v9.9.9"
)

try_std() { # -> exit code, output in $work/std.txt
  (
    ROOT="$sroot"
    export ROOT
    # shellcheck disable=SC1091
    . "$sroot/scripts/seedjar.sh"
    seed_std_dir
  ) > "$work/std.txt" 2>&1
}

printf '%s  v9.9.9\n' "$std_want" > "$sroot/scripts/seed-std-checksums.txt"
if try_std && [ "$(cat "$work/std.txt")" = "$sroot/.dawn/seeds/std-v9.9.9" ]; then
  ok "a cached seed std with a matching tree hash resolves"
else
  bad "the resolver refused a seed std that matches its recorded hash"
  sed 's/^/  | /' "$work/std.txt" >&2
fi

# The whole point: a writable cache directory. Edit one byte of it.
printf 'pub fn f() -> Int = 2\n' > "$sroot/.dawn/seeds/std-v9.9.9/str.dawn"
if try_std; then
  bad "an edited seed std was used anyway"
  sed 's/^/  | /' "$work/std.txt" >&2
else
  ok "an edited seed std is refused"
fi
printf 'pub fn f() -> Int = 1\n' > "$sroot/.dawn/seeds/std-v9.9.9/str.dawn"

# A file *added* to the tree, which a per-file check would miss and a tree
# hash cannot.
printf 'extra\n' > "$sroot/.dawn/seeds/std-v9.9.9/extra.dawn"
if try_std; then
  bad "a file added to the seed std went unnoticed"
else
  ok "a file added to the seed std is refused"
fi
rm -f "$sroot/.dawn/seeds/std-v9.9.9/extra.dawn"

: > "$sroot/scripts/seed-std-checksums.txt"
if try_std; then
  bad "a seed std with no recorded hash was used anyway (fail-open)"
  sed 's/^/  | /' "$work/std.txt" >&2
else
  ok "a seed std with no recorded hash is refused"
fi

# ---------------------------------------------------------------------------
# Cold-cache concurrency: N launchers on a fresh checkout fill the seed cache
# once, not N times over each other.
#
# A fresh worktree has no .dawn/seeds, and the first thing a script that fans
# out `bin/dawn` does is start several at once. With a fixed seed.jar.tmp one
# reads while another writes ("SHA-256 input is not a regular non-symbolic-link
# file", "cannot resolve bootstrap seed"; four parallel `dawn doc` runs, three
# of them left an empty JSON). No JVM and no network here: curl is a PATH shim
# that writes the jar slowly, which is what widens the race window, and the
# std comes from a throwaway git repo.
# ---------------------------------------------------------------------------
croot="$work/coldroot"
mkdir -p "$croot/scripts" "$croot/std" "$work/shim"
cp "$root/scripts/seedjar.sh" "$croot/scripts/"
printf 'v9.9.9\n' > "$croot/scripts/seed-release.txt"
printf 'str\n' > "$croot/std/modules.txt"
printf 'pub fn f() -> Int = 1\n' > "$croot/std/str.dawn"
printf 'the cold seed jar\n' > "$work/cold-seed.jar"
cold_want=$(file_sha256 "$work/cold-seed.jar")
printf '%s  v9.9.9\n' "$cold_want" > "$croot/scripts/seed-checksums.txt"
cold_std_want=$(
  ROOT="$croot"
  export ROOT
  # shellcheck disable=SC1091
  . "$croot/scripts/seedjar.sh"
  seed_tree_sha "$croot/std"
)
printf '%s  v9.9.9\n' "$cold_std_want" > "$croot/scripts/seed-std-checksums.txt"
(
  cd "$croot" &&
    git init -q . &&
    git add . &&
    git -c user.name=t -c user.email=t@example.invalid commit -qm fixture &&
    git tag v9.9.9
) > /dev/null 2>&1
cat > "$work/shim/curl" <<SHIM
#!/bin/sh
# slow, counted stand-in for the release download
out=
while [ \$# -gt 0 ]; do
  case \$1 in -o) out=\$2; shift ;; esac
  shift
done
echo x >> "$work/curl.count"
head -c 8 "$work/cold-seed.jar" > "\$out"
sleep 2
tail -c +9 "$work/cold-seed.jar" >> "\$out"
SHIM
chmod +x "$work/shim/curl"
# git archive is instant on a fixture, which hides the std race; slow it down
real_git=$(command -v git)
cat > "$work/shim/git" <<SHIM
#!/bin/sh
case "\$*" in *" archive "*) sleep 1 ;; esac
exec "$real_git" "\$@"
SHIM
chmod +x "$work/shim/git"

cold_fan() { # $1 = seed_jar | seed_std_dir; 8 at once -> $work/cold.N.out, $work/cold.fail
  : > "$work/cold.fail"
  for n in 1 2 3 4 5 6 7 8; do
    (
      ROOT="$croot"
      DAWN_GITHUB_REPO=example/none
      PATH="$work/shim:$PATH"
      export ROOT DAWN_GITHUB_REPO PATH
      # shellcheck disable=SC1091
      . "$croot/scripts/seedjar.sh"
      "$1" > "$work/cold.$n.out" 2> "$work/cold.$n.err" || echo "$n" >> "$work/cold.fail"
    ) &
  done
  wait
}

rm -f "$work/curl.count"
cold_fan seed_jar
cold_ok=1
for n in 1 2 3 4 5 6 7 8; do
  [ "$(cat "$work/cold.$n.out")" = "$croot/.dawn/seeds/v9.9.9/seed.jar" ] || cold_ok=0
done
if [ ! -s "$work/cold.fail" ] && [ "$cold_ok" = 1 ] &&
  [ "$(wc -l < "$work/curl.count")" -eq 1 ] &&
  [ "$(find "$croot/.dawn/seeds/v9.9.9" -type f | wc -l)" -eq 1 ]; then
  ok "eight concurrent cold launchers share one seed download and leave no temp files"
else
  bad "concurrent cold seed fetches raced (failed: $(tr '\n' ' ' < "$work/cold.fail"), downloads: $(wc -l < "$work/curl.count" 2>/dev/null))"
  cat "$work"/cold.*.err >&2
fi

cold_fan seed_std_dir
cold_ok=1
for n in 1 2 3 4 5 6 7 8; do
  [ "$(cat "$work/cold.$n.out")" = "$croot/.dawn/seeds/std-v9.9.9" ] || cold_ok=0
done
if [ ! -s "$work/cold.fail" ] && [ "$cold_ok" = 1 ] &&
  [ -z "$(ls "$croot/.dawn/seeds" | grep -v -E '^(v9.9.9|std-v9.9.9)$')" ]; then
  ok "eight concurrent cold launchers extract the seed std once and leave no staging directories"
else
  bad "concurrent cold seed std extraction raced (failed: $(tr '\n' ' ' < "$work/cold.fail"))"
  cat "$work"/cold.*.err >&2
fi

# A lock whose holder died must not wedge every later launcher.
rm -rf "$croot/.dawn/seeds/v9.9.9"
mkdir "$croot/.dawn/seeds/v9.9.9.lock"
dead_pid=$(sh -c 'echo $$')
printf '%s\n' "$dead_pid" > "$croot/.dawn/seeds/v9.9.9.lock/pid"
rm -f "$work/curl.count"
cold_fan seed_jar
if [ ! -s "$work/cold.fail" ] && [ ! -e "$croot/.dawn/seeds/v9.9.9.lock" ]; then
  ok "a lock left by a dead launcher is taken over and released"
else
  bad "a stale seed lock wedged the launchers"
  cat "$work"/cold.*.err >&2
fi

# ---------------------------------------------------------------------------
# TOOL-17: release and fixed-point gates share one build recipe, and release
# compares that recipe's output across both supported JDKs before publishing.
#
# A fixed point only proves the recipe that produced it. If the workflow and
# local gate each spell the chain independently, both may stay green while the
# published artifact drifts from the one tested on every push. Likewise, two
# fixed points produced by different host JDKs are not one reproducible release
# until their final jars compare byte for byte.
# ---------------------------------------------------------------------------
tool17_count_line() {
  # Environment values preserve literal shell continuations; awk -v decodes
  # backslashes and would change the source line this guard is comparing.
  TOOL17_WANT="$2" awk '
    BEGIN { want = ENVIRON["TOOL17_WANT"] }
    {
      line = $0
      sub(/^[[:space:]]+/, "", line)
      sub(/[[:space:]]+$/, "", line)
      if (line == want) count++
    }
    END { print count + 0 }
  ' "$1"
}

tool17_require_line() {
  local file="$1"
  local line="$2"
  local message="$3"
  if [ "$(tool17_count_line "$file" "$line")" -ne 1 ]; then
    echo "$message" >&2
    return 1
  fi
}

tool17_asset_block() {
  awk -v header="$2=(" '
    {
      line = $0
      sub(/^[[:space:]]+/, "", line)
      sub(/[[:space:]]+$/, "", line)
      if (line == header) {
        inside = 1
        next
      }
      if (inside && line == ")") exit
      if (inside) print line
    }
  ' "$1"
}

tool17_line_number() {
  grep -nF "$2" "$1" | sed -n 1p | cut -d: -f1
}

tool17_validate() {
  local release_file="$1"
  local wrapper_file="$2"
  local publisher_file="${3:-$root/scripts/release_publish.py}"
  local protocol_file="${4:-$root/scripts/native_release.py}"
  local compare_line
  local create_line
  local errors=0
  local exact_count
  local expected_assets expected_reports
  local chain_download_line produce_line publisher_call_line
  local publisher_create_line publisher_upload_line publisher_verify_line
  local ref_count
  local metadata_line metadata_pin_line snapshot_line

  exact_count="$(tool17_count_line "$release_file" \
    'run: ./scripts/build-release-jar.sh -o dawn-selfhost.jar')"
  ref_count="$(grep -F -c './scripts/build-release-jar.sh' "$release_file")"
  if [ "$exact_count" -ne 1 ] || [ "$ref_count" -ne 1 ]; then
    echo "release.yml must contain exactly one canonical release-JAR builder call" >&2
    errors=1
  fi

  if ! tool17_require_line "$release_file" \
      "java-version: ['21', '26']" \
      "release.yml must build the canonical jar on exactly JDK 21 and JDK 26"; then
    errors=1
  fi
  # shellcheck disable=SC2016 # literal GitHub expression in workflow source
  if ! tool17_require_line "$release_file" \
      'JAVA_FEATURE: ${{ matrix.java-version }}' \
      "release.yml must feed the JDK matrix into the canonical build job"; then
    errors=1
  fi
  # shellcheck disable=SC2016 # literal GitHub expression in workflow source
  if ! tool17_require_line "$release_file" \
      'name: release-jar-jdk-${{ matrix.java-version }}' \
      "release.yml must retain each matrix candidate under its JDK identity"; then
    errors=1
  fi
  if ! tool17_require_line "$release_file" 'needs: [release-jar, native-chain]' \
      "release.yml must wait for both matrix candidates and the native chain before release"; then
    errors=1
  fi
  # shellcheck disable=SC2016 # literal workflow shell source
  for line in \
    'run: python3 -B scripts/native_fetch.py artifact --run "$GITHUB_RUN_ID" --commit "$GITHUB_SHA" --name release-jar-jdk-21 --out release-candidates/jdk-21' \
    'run: python3 -B scripts/native_fetch.py artifact --run "$GITHUB_RUN_ID" --commit "$GITHUB_SHA" --name release-jar-jdk-26 --out release-candidates/jdk-26' \
    'JDK21_JAR=release-candidates/jdk-21/dawn-selfhost.jar' \
    'JDK26_JAR=release-candidates/jdk-26/dawn-selfhost.jar' \
    'cmp "$JDK21_JAR" "$JDK26_JAR"' \
    'cp "$JDK21_JAR" dawn-selfhost.jar' \
    'cmp "$JDK21_JAR" dawn-selfhost.jar'; do
    if ! tool17_require_line "$release_file" "$line" \
        "release.yml is missing one exact cross-JDK comparison or selection step: $line"; then
      errors=1
    fi
  done

  # Two declared lists since issue #29: the install set the READMEs fetch, and
  # the pub-API report pair published beside it. Each block is pinned exactly;
  # the union line EXPECTED_ASSETS=(...) that the publish step uploads is owned
  # by doc-check.py's repository policy check, not here.
  expected_assets="$(printf '%s\n' \
    dawn-selfhost.jar \
    dawn-selfhost.jar.sha256 \
    dawnc-linux-x86_64 \
    dawnc-linux-x86_64.sha256 \
    dawn-toolchain.json \
    install-native.py)"
  if [ "$(tool17_asset_block "$release_file" INSTALL_ASSETS)" != "$expected_assets" ]; then
    echo "release.yml must publish exactly the six canonical install asset names" >&2
    errors=1
  fi
  expected_reports="$(printf '%s\n' \
    dawn-pub-api.json \
    dawn-pub-api-diff.md \
    native-bootstrap.json)"
  if [ "$(tool17_asset_block "$release_file" REPORT_ASSETS)" != "$expected_reports" ]; then
    echo "release.yml must publish exactly the three report asset names" >&2
    errors=1
  fi
  # Publication is not written in the workflow at all: one call hands the
  # assembled directory to the publisher, which never replaces or deletes an
  # asset. So the workflow must not mutate a release on its own, and the
  # publisher must keep its three properties: one create, one plain upload
  # with no overwrite flag, and a final verification of what is published.
  # The overwrite flag is spelled in two pieces so this guard does not
  # contain the string it forbids.
  overwrite_flag='--clo''bber'
  # shellcheck disable=SC2016 # literal workflow shell source
  for line in \
    'python3 scripts/release_publish.py --tag "$GITHUB_REF_NAME" --dir release-assets' \
    'EXPECTED_ASSETS=("${INSTALL_ASSETS[@]}" "${REPORT_ASSETS[@]}")'; do
    if ! tool17_require_line "$release_file" "$line" \
        "release.yml is missing one exact publication step: $line"; then
      errors=1
    fi
  done
  for forbidden in "$overwrite_flag" 'gh release upload' 'gh release create' 'gh release delete' \
      'gh release edit'; do
    for file in "$release_file" "$publisher_file"; do
      if grep -qF -- "$forbidden" "$file"; then
        echo "$file must not contain '$forbidden': a published asset is never replaced" >&2
        errors=1
      fi
    done
  done
  if [ "$(grep -F -c 'self.run("release", "create"' "$publisher_file")" -ne 1 ] || \
      [ "$(grep -F -c 'self.run("release", "upload", tag, str(path))' "$publisher_file")" -ne 1 ] || \
      [ "$(grep -F -o 'self.run("release", "' "$publisher_file" | wc -l)" -ne 2 ] || \
      [ "$(grep -F -c 'native_fetch.release_info(' "$publisher_file")" -ne 2 ] || \
      [ "$(grep -F -c 'native_fetch.release_asset(' "$publisher_file")" -ne 1 ] || \
      [ "$(grep -F -c '.upload(' "$publisher_file")" -ne 1 ]; then
    echo "release_publish.py must create once, upload once through a plain call, and use verified acquisition for reads" >&2
    errors=1
  fi
  # The metadata is the seal and goes last; that is a property of the order
  # list, so read the list rather than a comment about it.
  if ! python3 - "$protocol_file" <<'PYORDER'
import re
import sys
text = open(sys.argv[1]).read()
match = re.search(r"UPLOAD_ORDER = \((.*?)\)\n", text, re.S)
names = [part.strip() for part in match.group(1).replace("\n", " ").split(",")] if match else []
sys.exit(0 if names and names[-1] == "installer.METADATA" and names.count("installer.METADATA") == 1 else 1)
PYORDER
  then
    echo "native_release.py must upload dawn-toolchain.json (the seal) last" >&2
    errors=1
  fi

  # The native chain's seed is the verified qualified lock, never a candidate
  # and never a name the workflow picked itself: the lock is checked before
  # anything is downloaded, the producer and the chain read the same file, and
  # none of the seed overrides can be set in a release.
  # shellcheck disable=SC2016 # literal workflow shell source
  for line in \
    'python3 -B scripts/native-seed-chain.py check' \
    'LOCK=scripts/native-seed-lock.json' \
    'for name in DAWN_SEED DAWN_NATIVE_SEED DAWN_SEED_CHAIN DAWN_NATIVE_SEED_LOCK; do'; do
    if ! tool17_require_line "$release_file" "$line" \
        "release.yml must verify the native seed lock and refuse seed overrides: $line"; then
      errors=1
    fi
  done
  if [ "$(tool17_count_line "$release_file" '--lock scripts/native-seed-lock.json \')" -ne 3 ]; then
    echo "release.yml must hand the qualified lock to the chain, transfer verifier and producer" >&2
    errors=1
  fi
  for line in \
    'cp "$RUNNER_TEMP/chain/chain-receipt.json" native-chain/chain-receipt.json' \
    'python3 -B scripts/native_release.py verify-chain --current-run \'; do
    if ! tool17_require_line "$release_file" "$line" "release.yml must transfer and verify the full chain: $line"; then
      errors=1
    fi
  done
  # Only this producer's native-chain retention is part of its handoff.
  # Dispatch adds separate failure archives; none can stand in for this one.
  if [ "$(sed -n '/^  native-chain:/,/^  release:/p' "$release_file" | sed -n '/name: retain the native chain/,/compression-level: 0/p' | grep -c 'retention-days: 90')" -ne 1 ]; then
    echo "release.yml must retain the production native chain for 90 days" >&2
    errors=1
  fi
  if [ "$(tool17_count_line "$release_file" '--chain-receipt native-chain/chain-receipt.json \')" -ne 2 ]; then
    echo "release.yml must pass the full chain to the transfer verifier and producer" >&2
    errors=1
  fi
  if grep -qF -- 'native-seed-candidate' "$release_file"; then
    echo "release.yml must not name the unqualified candidate lock" >&2
    errors=1
  fi
  lock_check_line="$(tool17_line_number "$release_file" 'name: verify the native seed lock')"
  seed_fetch_line="$(tool17_line_number "$release_file" 'name: fetch the seed and its input pair')"
  if [ -z "$lock_check_line" ] || [ -z "$seed_fetch_line" ] || [ "$lock_check_line" -ge "$seed_fetch_line" ]; then
    echo "release.yml must verify the native seed lock before it fetches the seed" >&2
    errors=1
  fi

  # The release consumes its native artifact and locked raw metadata. A
  # command-only switch without the web-jvm input breaks the full inventory.
  # shellcheck disable=SC2016 # literal workflow shell source
  for line in \
    'python3 scripts/java-metadata/prepare.py --out "$RUNNER_TEMP/release-api-metadata"' \
    'cmp scripts/java-metadata/jdk21.lock.json "$RUNNER_TEMP/release-api-metadata/manifest.json"' \
    '--dawn "$PWD/dawnc-linux-x86_64" \' \
    '--java-signatures "packages/web-jvm=$RUNNER_TEMP/release-api-metadata/manifest.json" \'; do
    if ! tool17_require_line "$release_file" "$line" \
        "release.yml must retain the native API snapshot input: $line"; then
      errors=1
    fi
  done

  # Presence is not enough: the release job must consume the comparison before
  # the native chain's binary is used, assemble the assets only after the API
  # snapshot, and hand them to the publisher last.
  compare_line="$(tool17_line_number "$release_file" 'cmp "$JDK21_JAR" "$JDK26_JAR"')"
  chain_download_line="$(tool17_line_number "$release_file" 'name: download the native chain')"
  metadata_line="$(tool17_line_number "$release_file" 'python3 scripts/java-metadata/prepare.py')"
  metadata_pin_line="$(tool17_line_number "$release_file" 'cmp scripts/java-metadata/jdk21.lock.json')"
  snapshot_line="$(tool17_line_number "$release_file" 'python3 scripts/api-snapshot.py')"
  produce_line="$(tool17_line_number "$release_file" 'python3 scripts/native_release.py produce')"
  publisher_call_line="$(tool17_line_number "$release_file" 'python3 scripts/release_publish.py')"
  if [ -z "$compare_line" ] || [ -z "$chain_download_line" ] || [ -z "$metadata_line" ] || \
      [ -z "$metadata_pin_line" ] || [ -z "$snapshot_line" ] || [ -z "$produce_line" ] || \
      [ -z "$publisher_call_line" ] || [ "$compare_line" -ge "$chain_download_line" ] || \
      [ "$chain_download_line" -ge "$metadata_line" ] || [ "$metadata_line" -ge "$metadata_pin_line" ] || \
      [ "$metadata_pin_line" -ge "$snapshot_line" ] || [ "$snapshot_line" -ge "$produce_line" ] || \
      [ "$produce_line" -ge "$publisher_call_line" ]; then
    echo "release.yml must compare the JDK candidates, take the native chain, snapshot the API, assemble, then publish" >&2
    errors=1
  fi
  # shellcheck disable=SC2016 # literal publisher source
  publisher_create_line="$(tool17_line_number "$publisher_file" 'gh.create(tag)')"
  # shellcheck disable=SC2016 # literal publisher source
  publisher_upload_line="$(tool17_line_number "$publisher_file" 'gh.upload(tag, local / name)')"
  # shellcheck disable=SC2016 # literal publisher source
  publisher_verify_line="$(tool17_line_number "$publisher_file" 'nr.aggregate(final, tag)')"
  if [ -z "$publisher_create_line" ] || [ -z "$publisher_upload_line" ] || \
      [ -z "$publisher_verify_line" ] || \
      [ "$publisher_create_line" -ge "$publisher_upload_line" ] || \
      [ "$publisher_upload_line" -ge "$publisher_verify_line" ]; then
    echo "release_publish.py must create, upload, then verify the published assets" >&2
    errors=1
  fi

  # shellcheck disable=SC2016 # $work is literal text in the guarded script
  exact_count="$(tool17_count_line "$wrapper_file" \
    './scripts/build-release-jar.sh -o "$work/dawn-selfhost.jar"')"
  ref_count="$(grep -F -c './scripts/build-release-jar.sh' "$wrapper_file")"
  if [ "$exact_count" -ne 1 ] || [ "$ref_count" -ne 1 ]; then
    echo "selfhost-fixpoint.sh must contain exactly one canonical builder call" >&2
    errors=1
  fi

  for caller in "$release_file" "$wrapper_file"; do
    if grep -Eq '(^|[[:space:]])build[[:space:]]+selfhost([[:space:]]|$)' "$caller"; then
      echo "$caller contains a second inline build selfhost recipe" >&2
      errors=1
    fi
    if grep -Eq '(^|[^[:alnum:]_.-])[ac]\.jar([^[:alnum:]_.-]|$)' "$caller"; then
      echo "$caller contains stage artifact names outside the canonical builder" >&2
      errors=1
    fi
  done

  return "$errors"
}

release_file="$root/.github/workflows/release.yml"
wrapper_file="$root/scripts/selfhost-fixpoint.sh"
if tool17_validate "$release_file" "$wrapper_file"; then
  ok "release uses one cross-JDK recipe, a native chain and a non-replacing nine-asset contract"
else
  bad "release bypasses its canonical build, comparison, or publish contract"
fi

tool17_dir="$work/tool17"
mkdir -p "$tool17_dir"
cp "$release_file" "$tool17_dir/release.base.yml"
cp "$wrapper_file" "$tool17_dir/wrapper.base.sh"

tool17_expect_reject() {
  local name="$1"
  local mutated_release="$2"
  local mutated_wrapper="$3"
  local mutated_publisher="${4:-}"
  local mutated_protocol="${5:-}"
  if tool17_validate "$mutated_release" "$mutated_wrapper" \
      ${mutated_publisher:+"$mutated_publisher"} ${mutated_protocol:+"$mutated_protocol"} \
      > "$tool17_dir/control.out" 2>&1; then
    bad "$name did not trip the release-recipe guard"
  else
    ok "$name trips the release-recipe guard"
  fi
}

sed '/build-release-jar\.sh -o dawn-selfhost\.jar/d' \
  "$tool17_dir/release.base.yml" > "$tool17_dir/release.missing.yml"
tool17_expect_reject "a missing builder call" \
  "$tool17_dir/release.missing.yml" "$tool17_dir/wrapper.base.sh"

sed "s/java-version: \['21', '26'\]/java-version: ['21']/" \
  "$tool17_dir/release.base.yml" > "$tool17_dir/release.one-jdk.yml"
tool17_expect_reject "removing the second release JDK" \
  "$tool17_dir/release.one-jdk.yml" "$tool17_dir/wrapper.base.sh"

# shellcheck disable=SC2016 # mutate literal workflow shell source
sed '/cmp "$JDK21_JAR" "$JDK26_JAR"/d' \
  "$tool17_dir/release.base.yml" > "$tool17_dir/release.no-cross-jdk-cmp.yml"
tool17_expect_reject "bypassing the cross-JDK comparison" \
  "$tool17_dir/release.no-cross-jdk-cmp.yml" "$tool17_dir/wrapper.base.sh"

# shellcheck disable=SC2016 # mutate literal workflow shell source
sed '/python3 -B scripts\/native-seed-chain.py check/d' \
  "$tool17_dir/release.base.yml" > "$tool17_dir/release.no-lock-check.yml"
tool17_expect_reject "a release that does not verify the native seed lock" \
  "$tool17_dir/release.no-lock-check.yml" "$tool17_dir/wrapper.base.sh"

sed 's/native-seed-lock\.json/native-seed-candidate-v0.104.0.json/' \
  "$tool17_dir/release.base.yml" > "$tool17_dir/release.candidate-lock.yml"
tool17_expect_reject "a release built from the unqualified candidate" \
  "$tool17_dir/release.candidate-lock.yml" "$tool17_dir/wrapper.base.sh"

sed 's/for name in DAWN_SEED DAWN_NATIVE_SEED DAWN_SEED_CHAIN DAWN_NATIVE_SEED_LOCK; do/for name in DAWN_SEED; do/' \
  "$tool17_dir/release.base.yml" > "$tool17_dir/release.seed-overrides.yml"
tool17_expect_reject "a release that tolerates the native seed override" \
  "$tool17_dir/release.seed-overrides.yml" "$tool17_dir/wrapper.base.sh"

cp "$tool17_dir/release.base.yml" "$tool17_dir/release.double.yml"
printf '\n      - name: duplicate builder mutation\n        run: ./scripts/build-release-jar.sh -o dawn-selfhost.jar\n' \
  >> "$tool17_dir/release.double.yml"
tool17_expect_reject "a duplicate builder call" \
  "$tool17_dir/release.double.yml" "$tool17_dir/wrapper.base.sh"

cp "$tool17_dir/release.base.yml" "$tool17_dir/release.inline.yml"
printf '\n      - name: inline recipe mutation\n        run: java -jar seed.jar build selfhost -o candidate.jar\n' \
  >> "$tool17_dir/release.inline.yml"
tool17_expect_reject "an appended inline build" \
  "$tool17_dir/release.inline.yml" "$tool17_dir/wrapper.base.sh"

for marker in 'retention-days: 90' 'chain/chain-receipt.json' 'native_release.py verify-chain'; do
  grep -vF "$marker" "$tool17_dir/release.base.yml" > "$tool17_dir/release.receipt.yml"
  tool17_expect_reject "omitting chain transfer requirement $marker" \
    "$tool17_dir/release.receipt.yml" "$tool17_dir/wrapper.base.sh"
done

sed 's/verify-chain --current-run/verify-chain/' \
  "$tool17_dir/release.base.yml" > "$tool17_dir/release.previous-run.yml"
tool17_expect_reject "a transfer verifier without the current workflow identity" \
  "$tool17_dir/release.previous-run.yml" "$tool17_dir/wrapper.base.sh"

sed 's/build-release-jar\.sh -o dawn-selfhost\.jar/build-release-jar.sh -o candidate.jar/' \
  "$tool17_dir/release.base.yml" > "$tool17_dir/release.wrong-output.yml"
tool17_expect_reject "a wrong release output name" \
  "$tool17_dir/release.wrong-output.yml" "$tool17_dir/wrapper.base.sh"

sed 's/^[[:space:]]*dawnc-linux-x86_64\.sha256$/            dawnc-linux-amd64.sha256/' \
  "$tool17_dir/release.base.yml" > "$tool17_dir/release.wrong-asset.yml"
tool17_expect_reject "a wrong published asset name" \
  "$tool17_dir/release.wrong-asset.yml" "$tool17_dir/wrapper.base.sh"

for asset in dawn-toolchain.json install-native.py; do
  sed "/^[[:space:]]*$asset\$/d" "$tool17_dir/release.base.yml" > "$tool17_dir/release.missing-$asset.yml"
  tool17_expect_reject "omitting install asset $asset" \
    "$tool17_dir/release.missing-$asset.yml" "$tool17_dir/wrapper.base.sh"
done

for asset in native-bootstrap.json; do
  sed "/^[[:space:]]*$asset\$/d" "$tool17_dir/release.base.yml" > "$tool17_dir/release.missing-$asset.yml"
  tool17_expect_reject "omitting report asset $asset" \
    "$tool17_dir/release.missing-$asset.yml" "$tool17_dir/wrapper.base.sh"
done

sed 's/^[[:space:]]*dawn-pub-api-diff\.md$/            dawn-api-diff.md/' \
  "$tool17_dir/release.base.yml" > "$tool17_dir/release.wrong-report.yml"
tool17_expect_reject "a wrong pub-API report asset name" \
  "$tool17_dir/release.wrong-report.yml" "$tool17_dir/wrapper.base.sh"

for input in 'scripts/java-metadata/prepare.py' 'cmp scripts/java-metadata/jdk21.lock.json' \
    '--dawn "$PWD/dawnc-linux-x86_64"' '--java-signatures "packages/web-jvm='; do
  # Fixed-string deletion keeps the workflow fixture mutation literal.
  awk -v input="$input" 'index($0, input) == 0' \
    "$tool17_dir/release.base.yml" > "$tool17_dir/release.missing-api-input.yml"
  tool17_expect_reject "omitting API input $input" \
    "$tool17_dir/release.missing-api-input.yml" "$tool17_dir/wrapper.base.sh"
done

# shellcheck disable=SC2016 # mutate the guarded script's literal $work
sed 's|\./scripts/build-release-jar\.sh -o "$work/dawn-selfhost\.jar"|java -Xss512m -jar seed.jar build selfhost -o "$work/dawn-selfhost.jar"|' \
  "$tool17_dir/wrapper.base.sh" > "$tool17_dir/wrapper.bypass.sh"
tool17_expect_reject "a wrapper that bypasses the builder" \
  "$tool17_dir/release.base.yml" "$tool17_dir/wrapper.bypass.sh"

# The non-replacing publication contract. Each control puts back one behaviour
# the protocol removed, or removes one thing it added, and must go red. The
# overwrite flag is assembled from two pieces so no file here spells it.
overwrite_flag='--clo''bber'
publisher_file="$root/scripts/release_publish.py"
protocol_file="$root/scripts/native_release.py"
cp "$publisher_file" "$tool17_dir/publisher.base.py"
cp "$protocol_file" "$tool17_dir/protocol.base.py"

# shellcheck disable=SC2016 # mutate literal workflow shell source
sed 's|python3 scripts/release_publish.py --tag "$GITHUB_REF_NAME" --dir release-assets|gh release upload "$GITHUB_REF_NAME" '"$overwrite_flag"' release-assets/*|' \
  "$tool17_dir/release.base.yml" > "$tool17_dir/release.overwrite-upload.yml"
tool17_expect_reject "an overwriting upload in the workflow" \
  "$tool17_dir/release.overwrite-upload.yml" "$tool17_dir/wrapper.base.sh"

# shellcheck disable=SC2016 # mutate literal publisher source
sed 's|self.run("release", "upload", tag, str(path))|self.run("release", "upload", tag, str(path), "'"$overwrite_flag"'")|' \
  "$tool17_dir/publisher.base.py" > "$tool17_dir/publisher.overwrite.py"
tool17_expect_reject "an overwrite flag in the publisher" \
  "$tool17_dir/release.base.yml" "$tool17_dir/wrapper.base.sh" \
  "$tool17_dir/publisher.overwrite.py" "$tool17_dir/protocol.base.py"

# shellcheck disable=SC2016 # mutate literal publisher source
sed 's|self.run("release", "upload", tag, str(path))|self.run("release", "delete-asset", tag, str(path)); self.run("release", "upload", tag, str(path))|' \
  "$tool17_dir/publisher.base.py" > "$tool17_dir/publisher.extra-call.py"
tool17_expect_reject "a second release call in the publisher" \
  "$tool17_dir/release.base.yml" "$tool17_dir/wrapper.base.sh" \
  "$tool17_dir/publisher.extra-call.py" "$tool17_dir/protocol.base.py"

# shellcheck disable=SC2016 # mutate literal publisher source
awk 'index($0, "nr.aggregate(final, tag)") == 0' "$tool17_dir/publisher.base.py" \
  > "$tool17_dir/publisher.no-verify.py"
tool17_expect_reject "a publisher without the final verification" \
  "$tool17_dir/release.base.yml" "$tool17_dir/wrapper.base.sh" \
  "$tool17_dir/publisher.no-verify.py" "$tool17_dir/protocol.base.py"

python3 - "$tool17_dir/protocol.base.py" "$tool17_dir/protocol.seal-first.py" <<'PYMUTATE'
import sys
text = open(sys.argv[1]).read()
text = text.replace("UPLOAD_ORDER = (JAR,", "UPLOAD_ORDER = (installer.METADATA, JAR,", 1)
text = text.replace(",\n                installer.METADATA)\n", ")\n", 1)
open(sys.argv[2], "w").write(text)
PYMUTATE
if cmp -s "$tool17_dir/protocol.base.py" "$tool17_dir/protocol.seal-first.py"; then
  bad "the seal-first fixture was not mutated"
fi
tool17_expect_reject "the seal uploaded before the other assets" \
  "$tool17_dir/release.base.yml" "$tool17_dir/wrapper.base.sh" \
  "$tool17_dir/publisher.base.py" "$tool17_dir/protocol.seal-first.py"

# shellcheck disable=SC2016 # mutate literal workflow shell source
awk 'index($0, "python3 scripts/native_release.py produce") == 0' "$tool17_dir/release.base.yml" \
  > "$tool17_dir/release.no-assemble.yml"
tool17_expect_reject "a release that never assembles the nine assets" \
  "$tool17_dir/release.no-assemble.yml" "$tool17_dir/wrapper.base.sh"

# shellcheck disable=SC2016 # mutate literal workflow shell source
awk 'index($0, "name: download the native chain") == 0' "$tool17_dir/release.base.yml" \
  > "$tool17_dir/release.no-chain.yml"
tool17_expect_reject "a release that does not take the native chain" \
  "$tool17_dir/release.no-chain.yml" "$tool17_dir/wrapper.base.sh"

# shellcheck disable=SC2016 # mutate literal workflow shell source
sed 's|needs: \[release-jar, native-chain\]|needs: release-jar|' "$tool17_dir/release.base.yml" \
  > "$tool17_dir/release.no-chain-wait.yml"
tool17_expect_reject "a release that does not wait for the native chain" \
  "$tool17_dir/release.no-chain-wait.yml" "$tool17_dir/wrapper.base.sh"

# shellcheck disable=SC2016 # mutate literal workflow shell source
sed 's|EXPECTED_ASSETS=("${INSTALL_ASSETS\[@\]}" "${REPORT_ASSETS\[@\]}")|EXPECTED_ASSETS=("${INSTALL_ASSETS[@]}")|' \
  "$tool17_dir/release.base.yml" > "$tool17_dir/release.install-only.yml"
tool17_expect_reject "publishing only the install list" \
  "$tool17_dir/release.install-only.yml" "$tool17_dir/wrapper.base.sh"

# ---------------------------------------------------------------------------
# TOOL-18: one entry advances both seed trust records before the pointer.
#
# The safe order is not observable after a successful run, and a release notice
# that prints two hashes looks almost as helpful as the single command while
# putting the protocol back in human hands. Keep these source-level invariants
# executable, then mutate each one below.
# ---------------------------------------------------------------------------
tool18_validate() {
  local script_file="$1"
  local action_file="$2"
  local release_workflow="$3"
  local archive_line std_hash_line seed_verify_line std_verify_line
  local recheck_line checksum_line std_line pointer_line
  local errors=0

  # shellcheck disable=SC2016 # literal GitHub expression in action source
  if ! tool17_require_line "$action_file" \
      "key: dawn-seed-\${{ hashFiles('scripts/seed-release.txt', 'scripts/seed-checksums.txt', 'scripts/seed-std-checksums.txt') }}" \
      "the seed cache key must cover the pointer and both trust records"; then
    errors=1
  fi

  # shellcheck disable=SC2016 # literal workflow shell source
  if ! tool17_require_line "$release_workflow" \
      'run: echo "::notice::./scripts/advance-seed.sh $GITHUB_REF_NAME"' \
      "release.yml must report only the single seed-advance command"; then
    errors=1
  fi
  if [ "$(grep -F -c '::notice::' "$release_workflow")" -ne 1 ]; then
    echo "release.yml must contain exactly one seed notice" >&2
    errors=1
  fi

  # shellcheck disable=SC2016 # literal script source
  for line in \
    'git -C "$root" archive "$tag_commit" std | tar -x -C "$archive_dir"' \
    'std_sha="$(seed_tree_sha "$archive_dir/std")"' \
    'seed_verify "$jar_file" "$tag"' \
    'seed_std_verify "$archive_dir/std" "$tag"' \
    'verify_remote_tag_unchanged' \
    'promote_file "$checksum_candidate" "$checksum_file"' \
    'promote_file "$std_checksum_candidate" "$std_checksum_file"' \
    'promote_file "$seed_release_candidate" "$seed_release_file"'; do
    if ! tool17_require_line "$script_file" "$line" \
        "advance-seed.sh is missing one exact trust or promotion step: $line"; then
      errors=1
    fi
  done

  # Presence and source order both matter. The remote-tag check is final only
  # when it follows both consumer verifiers.
  # shellcheck disable=SC2016 # literal script source
  archive_line="$(tool18_line_number "$script_file" 'git -C "$root" archive "$tag_commit" std | tar -x -C "$archive_dir"')"
  # shellcheck disable=SC2016 # literal script source
  std_hash_line="$(tool18_line_number "$script_file" 'std_sha="$(seed_tree_sha "$archive_dir/std")"')"
  # shellcheck disable=SC2016 # literal script source
  seed_verify_line="$(tool18_line_number "$script_file" 'seed_verify "$jar_file" "$tag"')"
  # shellcheck disable=SC2016 # literal script source
  std_verify_line="$(tool18_line_number "$script_file" 'seed_std_verify "$archive_dir/std" "$tag"')"
  # shellcheck disable=SC2016 # literal script source
  recheck_line="$(tool18_line_number "$script_file" 'verify_remote_tag_unchanged')"
  # shellcheck disable=SC2016 # literal script source
  checksum_line="$(tool18_line_number "$script_file" 'promote_file "$checksum_candidate" "$checksum_file"')"
  # shellcheck disable=SC2016 # literal script source
  std_line="$(tool18_line_number "$script_file" 'promote_file "$std_checksum_candidate" "$std_checksum_file"')"
  # shellcheck disable=SC2016 # literal script source
  pointer_line="$(tool18_line_number "$script_file" 'promote_file "$seed_release_candidate" "$seed_release_file"')"
  if [ -z "$archive_line" ] || [ -z "$std_hash_line" ] ||
      [ -z "$seed_verify_line" ] || [ -z "$std_verify_line" ] ||
      [ -z "$recheck_line" ] || [ -z "$checksum_line" ] ||
      [ -z "$std_line" ] || [ -z "$pointer_line" ] ||
      [ "$archive_line" -ge "$std_hash_line" ] ||
      [ "$std_hash_line" -ge "$seed_verify_line" ] ||
      [ "$seed_verify_line" -ge "$std_verify_line" ] ||
      [ "$std_verify_line" -ge "$recheck_line" ] ||
      [ "$recheck_line" -ge "$checksum_line" ] ||
      [ "$checksum_line" -ge "$std_line" ] || [ "$std_line" -ge "$pointer_line" ]; then
    echo "advance-seed.sh must hash tagged std, run both consumer verifiers, recheck the tag, then promote jar hash, std hash, and pointer" >&2
    errors=1
  fi

  return "$errors"
}

tool18_line_number() {
  awk -v want="$2" '
    {
      line = $0
      sub(/^[[:space:]]+/, "", line)
      sub(/[[:space:]]+$/, "", line)
      if (line == want) {
        print NR
        exit
      }
    }
  ' "$1"
}

advance_file="$root/scripts/advance-seed.sh"
action_file="$root/.github/actions/dawn-toolchain/action.yml"
if tool18_validate "$advance_file" "$action_file" "$release_file"; then
  ok "one entry advances both verified seed inputs before the pointer"
else
  bad "the seed-advance protocol is incomplete or manually split"
fi

tool18_dir="$work/tool18"
mkdir -p "$tool18_dir"
cp "$advance_file" "$tool18_dir/advance.base.sh"
cp "$action_file" "$tool18_dir/action.base.yml"
cp "$release_file" "$tool18_dir/release.base.yml"

tool18_expect_reject() {
  local name="$1"
  local mutated_script="$2"
  local mutated_action="$3"
  local mutated_release="$4"
  if tool18_validate "$mutated_script" "$mutated_action" "$mutated_release" \
      > "$tool18_dir/control.out" 2>&1; then
    bad "$name did not trip the seed-advance guard"
  else
    ok "$name trips the seed-advance guard"
  fi
}

sed "s/, 'scripts\/seed-std-checksums.txt'//" \
  "$tool18_dir/action.base.yml" > "$tool18_dir/action.no-std.yml"
tool18_expect_reject "omitting the std checksum from the seed cache key" \
  "$tool18_dir/advance.base.sh" "$tool18_dir/action.no-std.yml" "$tool18_dir/release.base.yml"

# shellcheck disable=SC2016 # mutate literal workflow shell source
sed 's|run: echo "::notice::./scripts/advance-seed.sh $GITHUB_REF_NAME"|run: echo "::notice::add hashes to both seed tables by hand"|' \
  "$tool18_dir/release.base.yml" > "$tool18_dir/release.manual-notice.yml"
tool18_expect_reject "replacing the command with a manual seed notice" \
  "$tool18_dir/advance.base.sh" "$tool18_dir/action.base.yml" "$tool18_dir/release.manual-notice.yml"

# shellcheck disable=SC2016 # mutate literal script source
sed 's/archive "$tag_commit" std/archive HEAD std/' \
  "$tool18_dir/advance.base.sh" > "$tool18_dir/advance.head-std.sh"
tool18_expect_reject "hashing HEAD std instead of the tag archive" \
  "$tool18_dir/advance.head-std.sh" "$tool18_dir/action.base.yml" "$tool18_dir/release.base.yml"

# shellcheck disable=SC2016 # mutate literal script source
sed '/seed_verify "$jar_file" "$tag"/d' \
  "$tool18_dir/advance.base.sh" > "$tool18_dir/advance.no-jar-verify.sh"
tool18_expect_reject "omitting the release JAR consumer verification" \
  "$tool18_dir/advance.no-jar-verify.sh" "$tool18_dir/action.base.yml" "$tool18_dir/release.base.yml"

# shellcheck disable=SC2016 # mutate literal script source
sed '/seed_std_verify "$archive_dir\/std" "$tag"/d' \
  "$tool18_dir/advance.base.sh" > "$tool18_dir/advance.no-std-verify.sh"
tool18_expect_reject "omitting the tagged std consumer verification" \
  "$tool18_dir/advance.no-std-verify.sh" "$tool18_dir/action.base.yml" "$tool18_dir/release.base.yml"

# Move the invocation, not the function definition, ahead of both verifiers.
# shellcheck disable=SC2016 # mutate literal script source
awk '
  /^[[:space:]]*seed_verify "\$jar_file" "\$tag"[[:space:]]*$/ {
    print "verify_remote_tag_unchanged"
  }
  /^[[:space:]]*verify_remote_tag_unchanged[[:space:]]*$/ { next }
  { print }
' "$tool18_dir/advance.base.sh" > "$tool18_dir/advance.early-recheck.sh"
tool18_expect_reject "moving the final tag recheck before consumer verification" \
  "$tool18_dir/advance.early-recheck.sh" "$tool18_dir/action.base.yml" "$tool18_dir/release.base.yml"

awk '
  /promote_file "\$checksum_candidate" "\$checksum_file"/ {
    print "promote_file \"$std_checksum_candidate\" \"$std_checksum_file\""
    next
  }
  /promote_file "\$std_checksum_candidate" "\$std_checksum_file"/ {
    print "promote_file \"$checksum_candidate\" \"$checksum_file\""
    next
  }
  { print }
' "$tool18_dir/advance.base.sh" > "$tool18_dir/advance.wrong-order.sh"
tool18_expect_reject "promoting the std record before the JAR record" \
  "$tool18_dir/advance.wrong-order.sh" "$tool18_dir/action.base.yml" "$tool18_dir/release.base.yml"

# ---------------------------------------------------------------------------
# TOOL-19: native release publication is reproducible, static, and machine-
# exact before the old output is replaced.
#
# Runtime smoke tests cannot prove that the linker was invoked twice, that the
# two results met before promotion, or that a runnable binary has no loader or
# shared-library dependency. Pin those source-level facts and drive every new
# rejection against a focused mutant.
# ---------------------------------------------------------------------------
tool19_validate() {
  local script_file="$1"
  local units_file="${2:-$root/scripts/cc-units.sh}"
  local build_count
  local static_line_count
  local compare_line
  local promote_line
  local verify_a_line
  local verify_b_line
  local errors=0

  # Each candidate is its own compile and link of the translation units
  # (scripts/cc-units.sh, docs/c-tu-split-design.md knife 2): two builds,
  # both static.
  # shellcheck disable=SC2016 # literal source in the guarded script
  build_count="$(grep -F -c 'scripts/cc-units.sh ' "$script_file")"
  static_line_count="$(grep -F -c -- 'scripts/cc-units.sh --static ' "$script_file")"
  if [ "$build_count" -ne 2 ] || [ "$static_line_count" -ne 2 ]; then
    echo "release-native.sh must contain exactly two identical static builds" >&2
    errors=1
  fi
  # both links carry the build manifest unit (docs/build-info-design.md §八):
  # the artifact's `dawnc --version` digest and check 2b read it
  # shellcheck disable=SC2016 # literal source in the guarded script
  if [ "$(grep -F -c -- '"$WORK/units" "$WORK/build_info.c"' "$script_file")" -ne 2 ]; then
    echo "release-native.sh must link the build manifest unit into both candidates" >&2
    errors=1
  fi
  # and the build script hands --static to the one link it runs
  # shellcheck disable=SC2016 # literal source in the guarded script
  for line in \
    '--static) static=(-static); shift ;;' \
    '"$cc_bin" "${ccflags[@]}" "${static[@]}" -o "$out" "${objs[@]}" -lm'; do
    if ! tool17_require_line "$units_file" "$line" \
        "cc-units.sh is missing one exact native release contract: $line"; then
      errors=1
    fi
  done

  # shellcheck disable=SC2016 # literal source in the guarded script
  for line in \
    'scripts/cc-units.sh --static "${INLINE_RC[@]+"${INLINE_RC[@]}"}" -o "$CANDIDATE_A" "$WORK/units" "$WORK/build_info.c"' \
    'scripts/cc-units.sh --static "${INLINE_RC[@]+"${INLINE_RC[@]}"}" -o "$CANDIDATE_B" "$WORK/units" "$WORK/build_info.c"' \
    'INLINE_RC=(--inline-rc)' \
    'if ! command -v readelf >/dev/null 2>&1; then' \
    'if ! elf_header=$(LC_ALL=C readelf -h "$candidate" 2>&1); then' \
    'if ! program_headers=$(LC_ALL=C readelf -l "$candidate" 2>&1); then' \
    'if ! dynamic_section=$(LC_ALL=C readelf -d "$candidate" 2>&1); then' \
    'require_elf_field "$candidate" "$elf_header" Class ELF64' \
    'require_elf_field "$candidate" "$elf_header" Machine "Advanced Micro Devices X86-64"' \
    'reject_elf_marker "$candidate" "$program_headers" INTERP' \
    'reject_elf_marker "$candidate" "$dynamic_section" NEEDED' \
    'verify_elf_contract "$CANDIDATE_A"' \
    'verify_elf_contract "$CANDIDATE_B"' \
    'mv -f "$ARTIFACT" "$OUT"'; do
    if ! tool17_require_line "$script_file" "$line" \
        "release-native.sh is missing one exact native release contract: $line"; then
      errors=1
    fi
  done
  if ! tool17_require_line "$script_file" \
      "require_elf_field \"\$candidate\" \"\$elf_header\" Data \"2's complement, little endian\"" \
      "release-native.sh must require readelf's exact little-endian Data value"; then
    errors=1
  fi

  # shellcheck disable=SC2016 # literal source in the guarded script
  compare_line="$(tool17_line_number "$script_file" 'cmp -s "$CANDIDATE_A" "$CANDIDATE_B"')"
  # shellcheck disable=SC2016 # literal source in the guarded script
  verify_a_line="$(tool17_line_number "$script_file" 'verify_elf_contract "$CANDIDATE_A"')"
  # shellcheck disable=SC2016 # literal source in the guarded script
  verify_b_line="$(tool17_line_number "$script_file" 'verify_elf_contract "$CANDIDATE_B"')"
  # shellcheck disable=SC2016 # literal source in the guarded script
  promote_line="$(tool17_line_number "$script_file" 'mv -f "$ARTIFACT" "$OUT"')"
  if [ -z "$compare_line" ] || [ -z "$verify_a_line" ] || \
      [ -z "$verify_b_line" ] || [ -z "$promote_line" ] || \
      [ "$compare_line" -ge "$verify_a_line" ] || \
      [ "$verify_a_line" -ge "$verify_b_line" ] || \
      [ "$verify_b_line" -ge "$promote_line" ]; then
    echo "release-native.sh must compare, verify both ELF candidates, then promote" >&2
    errors=1
  fi

  return "$errors"
}

native_file="$root/scripts/release-native.sh"
if tool19_validate "$native_file"; then
  ok "native release links twice and verifies exact static x86-64 ELF bytes before promotion"
else
  bad "native release bypasses its reproducibility or machine contract"
fi

tool19_dir="$work/tool19"
mkdir -p "$tool19_dir"
cp "$native_file" "$tool19_dir/native.base.sh"

tool19_expect_reject() {
  local name="$1"
  local mutated_script="$2"
  local units_script="${3:-$root/scripts/cc-units.sh}"
  if tool19_validate "$mutated_script" "$units_script" > "$tool19_dir/control.out" 2>&1; then
    bad "$name did not trip the native-release guard"
  else
    ok "$name trips the native-release guard"
  fi
}

# shellcheck disable=SC2016 # mutate literal source in the guarded script
sed 's/cc-units.sh --static /cc-units.sh /' \
  "$tool19_dir/native.base.sh" > "$tool19_dir/native.no-static.sh"
tool19_expect_reject "removing -static" "$tool19_dir/native.no-static.sh"

# the release still asks for --static, and the build script drops it at the link
# shellcheck disable=SC2016 # mutate literal source in the guarded script
sed 's/ "\${static\[@\]}" -o / -o /' \
  "$root/scripts/cc-units.sh" > "$tool19_dir/units.no-static.sh"
tool19_expect_reject "a build script that drops -static at the link" \
  "$tool19_dir/native.base.sh" "$tool19_dir/units.no-static.sh"

# the shipped compiler is built with the inline fast paths (docs/native-inline-design.md section 10)
# shellcheck disable=SC2016 # mutate literal source in the guarded script
sed 's/^INLINE_RC=(--inline-rc)$/INLINE_RC=()/' \
  "$tool19_dir/native.base.sh" > "$tool19_dir/native.no-inline.sh"
tool19_expect_reject "building the release without --inline-rc" "$tool19_dir/native.no-inline.sh"

# shellcheck disable=SC2016 # mutate literal source in the guarded script
sed 's/ "\$WORK\/units" "\$WORK\/build_info.c"$/ "$WORK\/units"/' \
  "$tool19_dir/native.base.sh" > "$tool19_dir/native.no-build-info.sh"
tool19_expect_reject "removing the build manifest unit" "$tool19_dir/native.no-build-info.sh"

# shellcheck disable=SC2016 # mutate literal source in the guarded script
sed '/cmp -s "$CANDIDATE_A" "$CANDIDATE_B"/d' \
  "$tool19_dir/native.base.sh" > "$tool19_dir/native.no-cmp.sh"
tool19_expect_reject "removing the candidate comparison" "$tool19_dir/native.no-cmp.sh"

# shellcheck disable=SC2016 # mutate literal source in the guarded script
sed '/require_elf_field "$candidate" "$elf_header" Machine "Advanced Micro Devices X86-64"/d' \
  "$tool19_dir/native.base.sh" > "$tool19_dir/native.no-machine.sh"
tool19_expect_reject "removing the x86-64 machine assertion" "$tool19_dir/native.no-machine.sh"

# shellcheck disable=SC2016 # mutate literal source in the guarded script
sed '/reject_elf_marker "$candidate" "$program_headers" INTERP/d' \
  "$tool19_dir/native.base.sh" > "$tool19_dir/native.no-interp.sh"
tool19_expect_reject "removing the INTERP rejection" "$tool19_dir/native.no-interp.sh"

# shellcheck disable=SC2016 # mutate literal source in the guarded script
sed '/reject_elf_marker "$candidate" "$dynamic_section" NEEDED/d' \
  "$tool19_dir/native.base.sh" > "$tool19_dir/native.no-needed.sh"
tool19_expect_reject "removing the NEEDED rejection" "$tool19_dir/native.no-needed.sh"


# The release protocol itself, not only the text that calls it: states, every
# interruption point of the upload order, and the refusals of the schema 2
# metadata. A fake release store and a fake compiler; see the script's header.
if python3 "$root/scripts/release-protocol-test.py" > "$work/release-protocol.out" 2>&1; then
  ok "the release protocol holds: $(tail -n 1 "$work/release-protocol.out")"
else
  tail -n 20 "$work/release-protocol.out" >&2
  bad "the release protocol contract failed"
fi

exit "$fail"
