#!/usr/bin/env bash
# apply-test-patches.sh <recipe-dir> <unpacked-tree> — append a source's TEST-ONLY patches to
# the quilt series of an unpacked build tree. Called by a recipe's test-build.sh hook, which
# build-stack.sh runs only under TEST_BUILD=1; a release build never reaches this script.
#
# Test-only patches live in `<recipe>/test-patches/` beside the recipe's debian/, listed in
# `<recipe>/test-patches/series` (quilt series syntax, one patch per line, `#` comments). They
# are copied into the tree's debian/patches/ and appended AFTER the release series, so a test
# build is the release build plus those patches and nothing else. No series file is a no-op.
set -euo pipefail

recipe="${1:?usage: apply-test-patches.sh <recipe-dir> <unpacked-tree>}"
tree="${2:?usage: apply-test-patches.sh <recipe-dir> <unpacked-tree>}"
series="$recipe/test-patches/series"
[ -d "$tree/debian" ] || { echo "apply-test-patches: '$tree' has no debian/ directory" >&2; exit 2; }
if [ ! -r "$series" ]; then
	echo "apply-test-patches: no $series; no test-only patches to add"
	exit 0
fi

mkdir -p "$tree/debian/patches"
touch "$tree/debian/patches/series"
n=0
while IFS= read -r line; do
	patch="${line%%#*}"
	patch="$(printf '%s' "$patch" | awk '{print $1}')"
	[ -n "$patch" ] || continue
	[ -r "$recipe/test-patches/$patch" ] || { echo "apply-test-patches: '$patch' is listed in $series but missing" >&2; exit 2; }
	[ ! -e "$tree/debian/patches/$patch" ] || { echo "apply-test-patches: '$patch' would overwrite a release patch" >&2; exit 2; }
	mkdir -p "$(dirname "$tree/debian/patches/$patch")"
	cp "$recipe/test-patches/$patch" "$tree/debian/patches/$patch"
	printf '%s\n' "$patch" >>"$tree/debian/patches/series"
	echo "apply-test-patches: + $patch"
	n=$((n + 1))
done <"$series"
echo "apply-test-patches: appended $n test-only patch(es) to the series"
