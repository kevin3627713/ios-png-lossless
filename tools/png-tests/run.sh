#!/usr/bin/env bash
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
flags=(-std=c11 -O2 -Wall -Wextra -Werror)
if [[ "${PNG_SANITIZE:-}" == "1" ]]; then
  flags+=(-fsanitize=undefined -fno-sanitize-recover=undefined)
fi

if [[ "$(uname)" == "Darwin" ]]; then
  flags+=(-dynamiclib)
  ext=dylib
  xcrun swiftc -typecheck -import-objc-header "$root/ios/Runner/PNGCore.h" \
    "$root/ios/Runner/PNGOptimizer.swift"
else
  flags+=(-fPIC -shared)
  ext=so
fi
source="$root/ios/Runner/PNGCore.c"
tests="$root/tools/png-tests/test_core.py"
vendor="$root/ios/Runner/vendor/zopfli"
cc "${flags[@]}" "$source" -lz -o "$tmp/core.$ext"
python3 "$tests" "$tmp/core.$ext"

# The unmodified pinned upstream library has intentionally unused helpers.
cc "${flags[@]}" -Wno-unused-function -DPNG_WITH_ZOPFLI=1 "$source" "$vendor"/*.c \
  -lz -lm -o "$tmp/core-zopfli.$ext"
python3 "$tests" "$tmp/core-zopfli.$ext"
