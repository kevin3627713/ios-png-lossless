#!/usr/bin/env bash
set -euo pipefail
: "${RUNNER_TEMP:?}" "${GITHUB_PATH:?}" "${FLUTTER_VERSION:?}" "${FLUTTER_SHA:?}"
flutter_dir="$RUNNER_TEMP/flutter"
git clone --quiet --depth 1 --single-branch --branch "$FLUTTER_VERSION" https://github.com/flutter/flutter.git "$flutter_dir"
test "$(git -C "$flutter_dir" rev-parse HEAD)" = "$FLUTTER_SHA"
echo "$flutter_dir/bin" >> "$GITHUB_PATH"
"$flutter_dir/bin/flutter" --version
