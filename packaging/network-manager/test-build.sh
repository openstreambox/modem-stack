#!/usr/bin/env bash
# test-build.sh <unpacked-tree> — turn this network-manager build into a TEST BUILD.
#
# Run by ci/build-stack.sh only under TEST_BUILD=1 (see packaging/README.md, "Test builds"); the
# resulting version carries `~osbtest1` and the release scripts refuse it. A release build never
# runs this hook.
#
# The test switch is a patch: test-patches/series lists the test-only patches (fault and timing
# hooks the VM tests drive), and they are appended after the release series. A release build
# carries none of them.
set -euo pipefail

tree="${1:?usage: test-build.sh <unpacked-tree>}"
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

bash "$here/../ci/apply-test-patches.sh" "$here" "$tree"
