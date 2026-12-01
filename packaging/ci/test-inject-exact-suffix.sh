#!/usr/bin/env bash
# test-inject-exact-suffix.sh — EXACT_SUFFIX (downstream rebuild of a released source), the
# above-stock suffix mode (network-manager, wpa) and the TEST_BUILD label.
# Needs dpkg-dev and devscripts (run in debian:trixie, like the other packaging contracts).
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PKG_ROOT="$(cd "$HERE/.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
fail=0
check() { if eval "$2"; then echo "ok   - $1"; else echo "FAIL - $1"; fail=1; fi; }

fresh() {
	rm -rf "$WORK/pkg"
	mkdir -p "$WORK/pkg/ci" "$WORK/pkg/ModemManager/debian" "$WORK/pkg/wpa/debian"
	cp "$PKG_ROOT/ci/inject-deb-version.sh" "$PKG_ROOT/ci/tag-guard.sh" "$PKG_ROOT/ci/stack-sources.sh" "$WORK/pkg/ci/"
	cp "$PKG_ROOT/ModemManager/debian/changelog" "$WORK/pkg/ModemManager/debian/"
	cp "$PKG_ROOT/wpa/debian/changelog" "$WORK/pkg/wpa/debian/"
	cp "$PKG_ROOT/wpa/test-build.sh" "$WORK/pkg/wpa/"
}
top() { dpkg-parsechangelog -l "$WORK/pkg/ModemManager/debian/changelog" -S Version; }
wtop() { dpkg-parsechangelog -l "$WORK/pkg/wpa/debian/changelog" -S Version; }
wbase="$(dpkg-parsechangelog -l "$PKG_ROOT/wpa/debian/changelog" -S Version)"
base="$(dpkg-parsechangelog -l "$PKG_ROOT/ModemManager/debian/changelog" -S Version)"
base="${base%%~ceralive*}"

fresh
EXACT_SUFFIX='~ceralive.3+osb1' DEBEMAIL=ci@example.invalid DEBFULLNAME=ci \
	bash "$WORK/pkg/ci/inject-deb-version.sh" --source modemmanager --dev 2>/dev/null
check "exact suffix replaces the dev suffix" '[ "$(top)" = "${base}~ceralive.3+osb1" ]'
check "sorts above the released counter" 'dpkg --compare-versions "$(top)" gt "${base}~ceralive.3"'
check "sorts below the next upstream counter" 'dpkg --compare-versions "$(top)" lt "${base}~ceralive.4"'

fresh
DEBEMAIL=ci@example.invalid DEBFULLNAME=ci \
	bash "$WORK/pkg/ci/inject-deb-version.sh" --source modemmanager --dev 2>/dev/null
check "unset EXACT_SUFFIX keeps the dev suffix" '[ "$(top)" = "${base}~ceralive0.0.0~dev" ]'

for bad in '~ceralive.3' '+osb1' '~ceralive.0+osb1' '~ceralive.3+osb0' '~ceralive.3+OSB1' '~ceralive.3+osb1~x'; do
	fresh
	rc=0
	EXACT_SUFFIX="$bad" DEBEMAIL=ci@example.invalid DEBFULLNAME=ci \
		bash "$WORK/pkg/ci/inject-deb-version.sh" --source modemmanager --dev >/dev/null 2>&1 || rc=$?
	check "malformed EXACT_SUFFIX '$bad' is refused" '[ "$rc" -eq 2 ]'
	check "malformed EXACT_SUFFIX '$bad' leaves the changelog alone" 'cmp -s "$WORK/pkg/ModemManager/debian/changelog" "$PKG_ROOT/ModemManager/debian/changelog"'
done

# ---- above-stock (wpa: epoch-carrying, `+ceralive`) ----------------------------------------
fresh
DEBEMAIL=ci@example.invalid DEBFULLNAME=ci \
	bash "$WORK/pkg/ci/inject-deb-version.sh" --source wpa --dev 2>/dev/null
check "above-stock dev suffix is +ceralive.0~dev (epoch kept)" '[ "$(wtop)" = "${wbase}+ceralive.0~dev" ]'
check "the above-stock dev build sorts above stock" 'dpkg --compare-versions "$(wtop)" gt "${wbase}"'

fresh
EXACT_SUFFIX='+ceralive.3+osb1' DEBEMAIL=ci@example.invalid DEBFULLNAME=ci \
	bash "$WORK/pkg/ci/inject-deb-version.sh" --source wpa --dev 2>/dev/null
check "above-stock exact suffix is applied" '[ "$(wtop)" = "${wbase}+ceralive.3+osb1" ]'
check "above-stock exact suffix sorts above the released counter" 'dpkg --compare-versions "$(wtop)" gt "${wbase}+ceralive.3"'
check "above-stock exact suffix sorts below the next counter" 'dpkg --compare-versions "$(wtop)" lt "${wbase}+ceralive.4"'

for bad in '~ceralive.3+osb1' '+ceralive.0+osb1' '+ceralive.3'; do
	fresh
	rc=0
	EXACT_SUFFIX="$bad" DEBEMAIL=ci@example.invalid DEBFULLNAME=ci \
		bash "$WORK/pkg/ci/inject-deb-version.sh" --source wpa --dev >/dev/null 2>&1 || rc=$?
	check "above-stock source refuses EXACT_SUFFIX '$bad'" '[ "$rc" -eq 2 ]'
done
fresh
rc=0
EXACT_SUFFIX='+ceralive.3+osb1' DEBEMAIL=ci@example.invalid DEBFULLNAME=ci \
	bash "$WORK/pkg/ci/inject-deb-version.sh" --source modemmanager --dev >/dev/null 2>&1 || rc=$?
check "below-upstream source refuses an above-stock EXACT_SUFFIX" '[ "$rc" -eq 2 ]'

# ---- TEST_BUILD ----------------------------------------------------------------------------
fresh
TEST_BUILD=1 DEBEMAIL=ci@example.invalid DEBFULLNAME=ci \
	bash "$WORK/pkg/ci/inject-deb-version.sh" --source wpa --dev 2>/dev/null
check "a test build of a source with a test-build hook carries ~osbtest1" '[ "$(wtop)" = "${wbase}+ceralive.0~dev~osbtest1" ]'
check "the test build sorts below the build it was cut from" 'dpkg --compare-versions "$(wtop)" lt "${wbase}+ceralive.0~dev"'
fresh
TEST_BUILD=1 DEBEMAIL=ci@example.invalid DEBFULLNAME=ci \
	bash "$WORK/pkg/ci/inject-deb-version.sh" --source modemmanager --dev 2>/dev/null
check "a test build of a source without a hook keeps its version" '[ "$(top)" = "${base}~ceralive0.0.0~dev" ]'
fresh
rc=0
TEST_BUILD=yes DEBEMAIL=ci@example.invalid DEBFULLNAME=ci \
	bash "$WORK/pkg/ci/inject-deb-version.sh" --source wpa --dev >/dev/null 2>&1 || rc=$?
check "TEST_BUILD other than 0/1 is refused" '[ "$rc" -eq 2 ]'

exit "$fail"
