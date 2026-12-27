#!/bin/bash
# Usage: scripts/test-fast.sh [core-filter] [web-filter]     ("-" skips one side)
# Builds the package tests once, then runs the suites side by side in about 20 s. `swift test` can't: it holds a lock on .build, so parallel
# runs queue, and the WebKit suites are serialized inside one process. Logs go to a folder named at the end. CI still runs plain `swift test`.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
package=Packages/StaveCore
logs=$(mktemp -d "${TMPDIR:-/tmp}/stave-tests.XXXXXX")
if ! swift build --build-tests --package-path "$package" > "$logs/build.log" 2>&1; then
  /usr/bin/grep -a "error:" "$logs/build.log" | sort -u | head -20
  echo "build failed, see $logs/build.log"
  exit 1
fi
products=$(swift build --show-bin-path --package-path "$package")
toolchain=$(dirname "$(dirname "$(xcrun --find swift)")")
helper="$toolchain/libexec/swift/pm/swiftpm-testing-helper"
platform=$(xcrun --show-sdk-platform-path)
export DYLD_FRAMEWORK_PATH="$platform/Developer/Library/Frameworks" DYLD_LIBRARY_PATH="$platform/Developer/usr/lib"

pids=()
names=()
run() { # run <log name> <test bundle> <filters…>
  local name=$1 binary="$products/$2.xctest/Contents/MacOS/$2"
  shift 2
  "$helper" --test-bundle-path "$binary" "$binary" --testing-library swift-testing "$@" > "$logs/$name.log" 2>&1 &
  pids+=("$!")
  names+=("$name")
}

core=${1:-StaveCoreTests}
web=${2:-}
[ "$core" = "-" ] || run core StaveCoreTests --filter "$core"
if [ -z "$web" ]; then
  # The slowest suite is split in three: the tests in PageExtrasTests.swift, in two halves, and the rest.
  extras=$(sed -nE 's/^ *@Test.* func ([A-Za-z0-9_]+)\(.*/\1/p' "$package/Tests/StaveWebTests/PageExtrasTests.swift")
  odd=$(echo "$extras" | awk 'NR % 2' | paste -sd '|' -)
  even=$(echo "$extras" | awk 'NR % 2 == 0' | paste -sd '|' -)
  run web-delegate StaveWebTests --filter PageDelegateTests --skip "/($odd|$even)\("
  run web-extras-1 StaveWebTests --filter "PageDelegateTests/($odd)\("
  run web-extras-2 StaveWebTests --filter "PageDelegateTests/($even)\("
  run web-host StaveWebTests --filter PageHostTests
  run web-rest StaveWebTests --filter StaveWebTests --skip "PageDelegateTests|PageHostTests"
elif [ "$web" != "-" ]; then
  run web StaveWebTests --filter "$web"
fi

failed=0
for i in "${!pids[@]}"; do
  wait "${pids[$i]}" || failed=1
  /usr/bin/grep -aE "recorded an issue|Test run with|Fatal error" "$logs/${names[$i]}.log" | cut -c1-400
done
echo "logs: $logs"
exit "$failed"
