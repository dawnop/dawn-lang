#!/usr/bin/env bash
# Rehearsal transports the canonical builders through the hosted release run.
# Production jobs keep their exact commands and existing static guards; every
# dispatch command also checks its actual event before it can do any work.
set -euo pipefail
TAG=$(python3 -B scripts/native-rehearsal.py plan)
case ${1:?rehearsal command required} in
  jar)
    ./scripts/build-release-jar.sh -o dawn-selfhost.jar
    ;;
  native-check)
    for name in DAWN_SEED DAWN_NATIVE_SEED DAWN_SEED_CHAIN DAWN_NATIVE_SEED_LOCK; do
      if [ -n "$(printenv "$name")" ]; then
        echo "error: $name must not be set in a release" >&2
        exit 1
      fi
    done
    python3 -B scripts/native-seed-chain.py check
    ;;
  native-fetch)
    LOCK=scripts/native-seed-lock.json
    SEED_TAG=$(python3 -c "import json,sys; print(json.load(open(sys.argv[1]))['seed']['tag'])" "$LOCK")
    SEED_COMMIT=$(python3 -c "import json,sys; print(json.load(open(sys.argv[1]))['seed']['commit'])" "$LOCK")
    mkdir -p "$RUNNER_TEMP/seed" "$RUNNER_TEMP/seed-tree"
    gh release download "$SEED_TAG" --pattern dawnc-linux-x86_64 --dir "$RUNNER_TEMP/seed"
    chmod 0755 "$RUNNER_TEMP/seed/dawnc-linux-x86_64"
    git fetch --depth 1 origin "$SEED_COMMIT"
    rmdir "$RUNNER_TEMP/seed-tree"
    python3 -B scripts/native-seed-chain.py prepare-pair \
      --lock "$LOCK" --out "$RUNNER_TEMP/seed-tree"
    ;;
  native-build)
    python3 scripts/native_release.py chain \
      --lock scripts/native-seed-lock.json \
      --seed-elf "$RUNNER_TEMP/seed/dawnc-linux-x86_64" \
      --seed-tree "$RUNNER_TEMP/seed-tree" \
      --jobs 1 --out "$RUNNER_TEMP/chain" | tee "$RUNNER_TEMP/chain.log"
    mkdir native-chain
    cp "$RUNNER_TEMP/chain/A/dawnc" native-chain/dawnc-stage-a
    cp "$RUNNER_TEMP/chain/B/dawnc" native-chain/dawnc-linux-x86_64
    cp "$RUNNER_TEMP/chain/chain-receipt.json" native-chain/chain-receipt.json
    ;;
  select-jar)
    JDK21_JAR=release-candidates/jdk-21/dawn-selfhost.jar
    JDK26_JAR=release-candidates/jdk-26/dawn-selfhost.jar
    test -f "$JDK21_JAR"
    test -f "$JDK26_JAR"
    cmp "$JDK21_JAR" "$JDK26_JAR"
    cp "$JDK21_JAR" dawn-selfhost.jar
    cmp "$JDK21_JAR" dawn-selfhost.jar
    ;;
  jar-identity)
    mapfile -t SOURCE_VERSIONS < <(
      sed -nE 's/^pub const VERSION: String = "([^"]+)"$/\1/p' \
        selfhost/src/version.dawn
    )
    if [ "${#SOURCE_VERSIONS[@]}" -ne 1 ]; then
      echo "::error::selfhost/src/version.dawn must declare exactly one VERSION"
      exit 1
    fi
    VERSION="${SOURCE_VERSIONS[0]}"
    BUILD=$(java -XX:-UsePerfData -Xss512m -jar dawn-selfhost.jar version -m selfhost \
      | sed -nE 's/^\tbuild\t(b1:[0-9a-f]{12})[0-9a-f]{52}$/\1/p')
    if [ -z "$BUILD" ]; then
      echo "::error::'version -m selfhost' printed no build digest"
      exit 1
    fi
    OUT=$(java -XX:-UsePerfData -Xss512m -jar dawn-selfhost.jar --version)
    echo "$OUT"
    if [ "$OUT" != "dawn $VERSION (selfhost) $BUILD" ]; then
      echo "::error::--version said '$OUT', expected 'dawn $VERSION (selfhost) $BUILD'"
      exit 1
    fi
    ;;
  native-verify)
    cp native-chain/dawnc-linux-x86_64 dawnc-linux-x86_64
    chmod +x dawnc-linux-x86_64 native-chain/dawnc-stage-a
    python3 -B scripts/native_release.py verify-chain --current-run \
      --lock scripts/native-seed-lock.json \
      --chain-receipt native-chain/chain-receipt.json \
      --native dawnc-linux-x86_64 --builder native-chain/dawnc-stage-a
    ;;
  api)
    python3 scripts/api-diff.py --self-test
    python3 scripts/java-metadata/prepare.py --out "$RUNNER_TEMP/release-api-metadata"
    cmp scripts/java-metadata/jdk21.lock.json "$RUNNER_TEMP/release-api-metadata/manifest.json"
    python3 scripts/api-snapshot.py \
      --dawn "$PWD/dawnc-linux-x86_64" \
      --java-signatures "packages/web-jvm=$RUNNER_TEMP/release-api-metadata/manifest.json" \
      -o dawn-pub-api.json
    PREVIOUS=$(
      gh release list --limit 30 --json tagName --jq '.[].tagName' \
        | grep -vFx "$GITHUB_REF_NAME" | head -n 1 || true
    )
    if [ -n "$PREVIOUS" ] && gh release download "$PREVIOUS" \
        --pattern dawn-pub-api.json --dir previous; then
      echo "pub-API diff against $PREVIOUS"
      python3 scripts/api-diff.py previous/dawn-pub-api.json \
        dawn-pub-api.json -o dawn-pub-api-diff.md
    else
      echo "no previous pub-API snapshot; reporting this surface alone"
      python3 scripts/api-diff.py dawn-pub-api.json -o dawn-pub-api-diff.md
    fi
    ;;
  produce)
    python3 scripts/native_release.py produce \
      --lock scripts/native-seed-lock.json \
      --native dawnc-linux-x86_64 \
      --builder native-chain/dawnc-stage-a \
      --jdk21-jar release-candidates/jdk-21/dawn-selfhost.jar \
      --jdk26-jar release-candidates/jdk-26/dawn-selfhost.jar \
      --pub-api dawn-pub-api.json --pub-api-diff dawn-pub-api-diff.md \
      --chain-receipt native-chain/chain-receipt.json \
      --env rehearsal --expect-tag "$TAG" \
      --out "$RUNNER_TEMP/rehearsal-assets"
    ;;
  publish)
    INSTALL_ASSETS=(
      dawn-selfhost.jar
      dawn-selfhost.jar.sha256
      dawnc-linux-x86_64
      dawnc-linux-x86_64.sha256
      dawn-toolchain.json
      install-native.py
    )
    REPORT_ASSETS=(
      dawn-pub-api.json
      dawn-pub-api-diff.md
      native-bootstrap.json
    )
    EXPECTED_ASSETS=("${INSTALL_ASSETS[@]}" "${REPORT_ASSETS[@]}")
    if [ "$(ls "$RUNNER_TEMP/rehearsal-assets" | sort)" != "$(printf '%s\n' "${EXPECTED_ASSETS[@]}" | sort)" ]; then
      echo "::error::the assembled assets are not the declared contract"
      exit 1
    fi
    python3 scripts/release_publish.py --env rehearsal \
      --tag "$TAG" --dir "$RUNNER_TEMP/rehearsal-assets"
    ;;
  *) echo "unknown rehearsal command" >&2; exit 2 ;;
esac
