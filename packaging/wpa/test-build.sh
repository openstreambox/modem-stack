#!/usr/bin/env bash
# test-build.sh <unpacked-tree> — turn this wpa build into a TEST BUILD.
#
# Run by ci/build-stack.sh only under TEST_BUILD=1 (see packaging/README.md, "Test builds"); the
# resulting version carries `~osbtest1` and the release scripts refuse it. A release build never
# runs this hook.
#
#   * wpasupplicant is built with CONFIG_TESTING_OPTIONS=y, which compiles in the test-only
#     control-interface commands and fault hooks the hwsim and VM tests drive. (Debian's hostapd
#     configuration already enables it.)
#   * any patches in test-patches/series are appended to the quilt series.
set -euo pipefail

tree="${1:?usage: test-build.sh <unpacked-tree>}"
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

cfg="$tree/debian/config/wpasupplicant/linux"
[ -w "$cfg" ] || { echo "wpa test-build: cannot write $cfg" >&2; exit 2; }
if ! grep -q '^CONFIG_TESTING_OPTIONS=y' "$cfg"; then
	printf '\n# Test build only (build-stack.sh TEST_BUILD=1).\nCONFIG_TESTING_OPTIONS=y\n' >>"$cfg"
fi
grep -q '^CONFIG_TESTING_OPTIONS=y' "$tree/debian/config/hostapd/linux" ||
	printf '\n# Test build only (build-stack.sh TEST_BUILD=1).\nCONFIG_TESTING_OPTIONS=y\n' >>"$tree/debian/config/hostapd/linux"
echo "wpa test-build: CONFIG_TESTING_OPTIONS=y for wpasupplicant and hostapd"

bash "$here/../ci/apply-test-patches.sh" "$here" "$tree"
