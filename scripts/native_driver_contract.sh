#!/usr/bin/env bash
# Shared native driver verification and C emission helpers for pure-native and
# WASM contract or benchmark scripts (D12-5b-1).
#
# Sourcing this file avoids duplicating ELF/banner validation and `emitc` vs
# `__emitc` dispatch across nine scripts while keeping explicit `--dawnc` /
# `DAWNC_BIN` callers strictly fail-closed (never silently falling back to
# `./bin/dawn` or the JVM chain).

dawn_resolve_native_driver() {
  local root="$1" candidate="${2:-}"
  if [ -z "$candidate" ]; then
    return 0
  fi
  case "$candidate" in
    /*) ;;
    *)
      if [ -e "$candidate" ]; then
        candidate="$PWD/$candidate"
      else
        candidate="$root/$candidate"
      fi
      ;;
  esac
  python3 -B "$root/scripts/native_driver_contract.py" "$candidate"
}

dawn_emitc() {
  local root="$1" dawnc="${2:-}"
  shift 2
  if [ -n "$dawnc" ]; then
    "$dawnc" emitc "$@"
  else
    "$root/bin/dawn" __emitc "$@"
  fi
}
