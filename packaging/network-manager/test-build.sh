#!/usr/bin/env bash
# test-build.sh <unpacked-tree> — turn this network-manager build into a TEST BUILD.
#
# Run by ci/build-stack.sh only under TEST_BUILD=1 (see packaging/README.md, "Test builds"); the
# resulting version carries `~osbtest1` and the release scripts refuse it. A release build never
# runs this hook.
#
# The test switch has two halves: test-patches/series lists the test-only patches, appended
# after the release series, and the meson option they add is switched on in debian/rules. A
# release build carries neither.
set -euo pipefail

tree="${1:?usage: test-build.sh <unpacked-tree>}"
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

bash "$here/../ci/apply-test-patches.sh" "$here" "$tree"

rules="$tree/debian/rules"
option="-Dwifi_reapply_test_hold=true"
grep -q -- "$option" "$rules" && { echo "test-build: $option already set"; exit 0; }
# The meson option list in debian/rules ends with `-Dofono=true`; append the test option there.
grep -q -- '-Dofono=true$' "$rules" || { echo "test-build: '-Dofono=true' not found in $rules; cannot place $option" >&2; exit 2; }
sed -i "s|-Dofono=true\$|-Dofono=true \\\\\n\t\t$option|" "$rules"
grep -q -- "$option" "$rules" || { echo "test-build: failed to add $option to $rules" >&2; exit 2; }
echo "test-build: debian/rules builds with $option"
