#!/usr/bin/env bash
# test-verify-upstream-pins.sh — executable proof that verify-upstream-pins.sh FAILS CLOSED.
#
# Runs the four negative fixtures under ci/fixtures/ and asserts that each makes the verifier
# exit non-zero AND print the correct NAMED failing field on stderr:
#
#   wrong-signer       -> FAIL [modemmanager] signer_fingerprint: signer mismatch …
#   altered-dsc        -> FAIL [modemmanager] dsc_signature:      signature invalid (BADSIG) …
#   altered-orig       -> FAIL [modemmanager] orig_tar_sha256:    checksum mismatch …
#   altered-salsa-tree -> FAIL [libqrtr-glib] debian_tree:        salsa vs .debian.tar.xz differ …
#
# The first three trip a link-1/2/3 tamper; altered-salsa-tree passes links 1–3 and trips the
# 4th (PACKAGING) link — a hash-valid .debian.tar.xz whose debian/ tree diverges (a dropped
# executable bit on debian/rules) from the fixture's local salsa comparison tree.
#
# Fixtures are OFFLINE: they use `local:` URLs (files packaged next to each fixture manifest)
# and are run with --no-lineage, so this test needs no network and isolates the one tamper it
# targets. Two more fixtures pin the one tolerated tree difference: vcs-metadata-salsa-tree
# (salsa has debian/.gitignore, which dpkg-source leaves out of a .debian.tar.xz by default)
# must PASS with a note, and extra-salsa-entry (salsa has a non-VCS file the tarball lacks)
# must still FAIL on missing-entry. The baseline-delta* fixtures cover a pin whose salsa tag
# is not published yet: the exact pinned delta passes; an unlisted entry, a second differing field
# of a listed file, a path that only equals a listed one as a number or with its spaces collapsed,
# a stale entry (also after a blank line) and a missing or wrong expected tag fail. The real
# acceptance run (verify-upstream-pins.sh with no flags) does the full network verification and
# is exercised by ci/contract.sh, not here.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PKG_ROOT="$(cd "$HERE/.." && pwd)"          # packaging/  (holds keys/)
FIX="$HERE/fixtures"
VERIFY="$HERE/verify-upstream-pins.sh"

rc=0

# assert_reject <fixture-dir> <expected-field> <expected-substring> [source-name]
#   Runs the verifier on <fixture-dir>/pins.yaml and requires: non-zero exit, a
#   `FAIL [<source>] <expected-field>:` line, and <expected-substring> somewhere in stderr.
#   <source-name> defaults to modemmanager (the source keyed by the first three fixtures);
#   the tree-equality fixture keys its stanza `libqrtr-glib`, so it passes that name.
assert_reject() {
	local dir="$1" field="$2" needle="$3" src="${4:-modemmanager}"
	local manifest="$FIX/$dir/pins.yaml" out ec
	out="$(bash "$VERIFY" --no-lineage --source "$src" --keys-base "$PKG_ROOT" "$manifest" 2>&1)"
	ec=$?
	if [ "$ec" -eq 0 ]; then
		echo "FAIL:   '$dir' unexpectedly PASSED (exit 0) — fail-closed broken"
		rc=1
		return
	fi
	if ! printf '%s\n' "$out" | grep -q "FAIL \[$src\] $field:"; then
		echo "FAIL:   '$dir' rejected but not on field '$field'; got:"
		printf '        %s\n' "$out" | tail -1
		rc=1
		return
	fi
	if ! printf '%s\n' "$out" | grep -qi "$needle"; then
		echo "FAIL:   '$dir' rejected on '$field' but message lacked '$needle'"
		rc=1
		return
	fi
	echo "ok:     REJECT '$dir' (exit $ec) -> $(printf '%s\n' "$out" | grep -o "FAIL \[$src\] $field:.*" | sed "s/^FAIL \[$src\] //")"
}

# assert_accept <fixture-dir> <expected-note-substring> <source-name>
#   Requires exit 0 and <expected-note-substring> in the output.
assert_accept() {
	local dir="$1" needle="$2" src="$3"
	local manifest="$FIX/$dir/pins.yaml" out ec
	out="$(bash "$VERIFY" --no-lineage --source "$src" --keys-base "$PKG_ROOT" "$manifest" 2>&1)"
	ec=$?
	if [ "$ec" -ne 0 ]; then
		echo "FAIL:   '$dir' unexpectedly REJECTED (exit $ec); got:"
		printf '        %s\n' "$out" | tail -1
		rc=1
		return
	fi
	if ! printf '%s\n' "$out" | grep -qi -- "$needle"; then
		echo "FAIL:   '$dir' passed but output lacked '$needle'"
		rc=1
		return
	fi
	echo "ok:     ACCEPT '$dir' -> $(printf '%s\n' "$out" | grep -i -- "$needle" | head -1 | sed 's/^ *//')"
}

assert_reject wrong-signer       signer_fingerprint "signer mismatch"
assert_reject altered-dsc        dsc_signature      "signature invalid"
assert_reject altered-orig       orig_tar_sha256    "checksum mismatch"
assert_reject altered-salsa-tree debian_tree        "executable-bit"     libqrtr-glib
assert_reject extra-salsa-entry  debian_tree        "missing-entry"      libqrtr-glib
assert_accept vcs-metadata-salsa-tree "'.gitignore' is VCS metadata"     libqrtr-glib
# A pin whose salsa tag is not published yet: exactly the pinned delta to the baseline tag.
assert_accept baseline-delta          "'README.source' \[missing-entry\] differs from the baseline tag as pinned" libqrtr-glib
assert_reject baseline-delta-unlisted debian_tree          "'NOT-LISTED'" libqrtr-glib
assert_reject baseline-delta-stale    salsa_baseline_delta "'control' \[content-sha256\] is pinned but" libqrtr-glib
assert_accept baseline-delta-all-fields   "'rules' \[content-sha256\] differs from the baseline tag as pinned" libqrtr-glib
assert_reject baseline-delta-second-field debian_tree "'rules' \[content-sha256\]" libqrtr-glib
assert_reject baseline-delta-literal-path debian_tree "'01' \[missing-entry\]" libqrtr-glib
assert_accept baseline-delta-all-fields   "'a b' \[missing-entry\] differs from the baseline tag as pinned" libqrtr-glib
assert_reject baseline-delta-path-spaces  salsa_baseline_delta "'a  b' \[missing-entry\] is pinned but" libqrtr-glib
assert_reject baseline-delta-blank-line   salsa_baseline_delta "'control' \[content-sha256\] is pinned but" libqrtr-glib
assert_reject baseline-delta-no-tag       salsa_tag "must name debian/1.4.0-1, got ''" libqrtr-glib
assert_reject baseline-delta-wrong-tag    salsa_tag "must name debian/1.4.0-1, got 'debian/1.4.0-2'" libqrtr-glib

if [ "$rc" -eq 0 ]; then
	echo "PASS: verify-upstream-pins fails closed on wrong-signer / altered-.dsc / altered-.orig.tar / altered-salsa-tree / extra-salsa-entry / unlisted or stale baseline delta / missing or wrong expected tag, accepts VCS-metadata-only salsa files and an exact baseline delta"
else
	echo "FAIL: fail-closed contract violated"
fi
exit "$rc"
