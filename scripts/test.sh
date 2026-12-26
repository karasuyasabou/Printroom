#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
export CLANG_MODULE_CACHE_PATH="$PWD/.build/ModuleCache"
export SWIFTPM_MODULECACHE_OVERRIDE="$PWD/.build/ModuleCache"

args=()
fast=0
while [[ "$#" -gt 0 ]]; do
  case "$1" in
    --full)
      export PRINTROOM_VALIDATE_ASSETS=1
      shift
      ;;
    --fast)
      fast=1
      shift
      ;;
    *)
      args+=("$1")
      shift
      ;;
  esac
done

if [[ "$fast" == 1 ]]; then
  exec swift test --build-system native --disable-sandbox --parallel \
    --filter PrintroomCoreTests \
    ${args[@]+"${args[@]}"}
fi

exec swift test --build-system native --disable-sandbox ${args[@]+"${args[@]}"}
