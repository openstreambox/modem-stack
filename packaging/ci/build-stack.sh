#!/usr/bin/env bash
# build-stack.sh <amd64|arm64> — differential rebuild of the pinned upstream sources
# (the ModemManager stack, network-manager and wpa; the list is ci/stack-sources.sh).
#
# TARGET SUITE
#   The build container is `debian:$TARGET_SUITE`, default `trixie` — the suite the device
#   image actually runs. The suite is a variable rather than a literal because the build suite
#   and the target suite must agree: a binary built against a newer libc than the board ships
#   fails at load with a GLIBC_ symbol error the build itself never sees. Overriding it is for
#   bisecting a suite-specific build break, not for producing a release.
#
# BUILD SET
#   BUILD_SOURCES may be an explicitly set space/comma-separated list of upstream-pins.yaml
#   pin keys: libqrtr-glib libmbim libqmi modemmanager network-manager wpa. An explicitly empty
#   value selects zero sources. Alternatively, VERDICTS_FILE may point directly at
#   detect-changed-sources.sh's `<pin-key>=changed|unchanged` + `mode=` output. Supplying
#   neither preserves the local-development default and builds every source. Supplying both
#   fails closed.
#
# ARCHITECTURE-INDEPENDENT BINARIES
#   A source that also builds `Architecture: all` packages (network-manager) is built with
#   `dpkg-buildpackage -b` on amd64, so its arch:all binaries are produced once, and with `-B`
#   on every other architecture. The arch:all .debs go to the shared build/all/ directory
#   (OUT_ALL), the arch-dependent ones to build/<arch>/. An arm64 run never removes or rebuilds
#   build/all/ content.
#
# BUILD PROFILES
#   stack_build_profiles names a source's DEB_BUILD_PROFILES (wpa: `noudeb pkg.wpa.nogui`, so
#   no udeb and no Qt GUI is built). The profiles apply to `apt-get build-dep` and to
#   `dpkg-buildpackage` alike.
#
# TEST BUILDS
#   TEST_BUILD=1 runs each selected source's `<recipe>/test-build.sh <tree>` hook, when it has one,
#   after the recipe is overlaid (it switches on test-only code, e.g. CONFIG_TESTING_OPTIONS), and
#   inject-deb-version.sh appends `~osbtest1` to that source's version. Output goes to
#   build-osbtest/<arch>/ and build-osbtest/all/ instead of build/, so test .debs never meet
#   release ones; generate-release-manifest.sh and reconcile-release-assets.sh refuse any .deb
#   carrying the label anyway. Sources without a hook build as usual in the test tree.
#     TEST_BUILD=1 BUILD_SOURCES="network-manager wpa" build-stack.sh amd64
#   needs the skipped sources' .debs in build-osbtest/amd64/ (copy them from build/amd64/), or
#   build everything: TEST_BUILD=1 build-stack.sh amd64.
#
# DIFFERENTIAL INVARIANT
#   Selected sources build in the mandatory bootstrap order. Before the first build, every deb
#   belonging to each skipped source is copied from the already-staged output directory into the
#   temporary Pin-Priority 1001 local apt repo. A selected source therefore resolves stack
#   build-deps and gir typelibs against carried CeraLive packages, never the stock suite merely
#   because its dependency source was skipped.
#
# OUTPUT + ASSERTIONS
#   Carried .debs already staged by stage-carryforward-debs.sh are preserved. Only stale
#   *.changes/*.buildinfo and artifacts belonging to sources selected for this run are removed.
#   Freshly built sources retain the existing exact check-package-sets.sh verification from their
#   .changes. The full runtime closure is asserted from the MERGED staged deb set (built + carried)
#   at the end. A zero-source run starts no container and still performs that merged assertion.
#
# VERSIONING
#   Release builds invoke inject-deb-version.sh once per selected source. It consumes the caller's
#   already-resolved PREV_MANIFEST_FILE and derives that source's next ~ceralive.N counter; this
#   script never fetches the previous manifest. Dev builds retain ~ceralive0.0.0~dev.
#
# TEST SEAM
#   BUILD_STACK_STUB_DIR is used only by test-build-stack-differential.sh. It replaces the
#   expensive build body with source-keyed fixture artifacts while exercising production build-set
#   parsing, seeding, dispatch, check-package-sets.sh, and merged-closure logic.
#
# EXIT
#   0 success. 2 usage/environment. 3 fail-closed package/carry/closure drift. Other non-zero is a
#   real tooling or source-build failure.
set -euo pipefail

EXPECTED_RUNTIME=(libmbim-glib4 libmbim-proxy libmbim-utils libmm-glib0 libqmi-glib5 \
	libqmi-proxy libqmi-utils libqrtr-glib0 modemmanager \
	libnm0 network-manager \
	eapoltest hostapd wpasupplicant)
# Architecture: all runtime packages of the upstream sources, built once into build/all/ on amd64.
# (The companion also lives in build/all/ but is built by build-companion.sh, not here.)
EXPECTED_RUNTIME_INDEP=(network-manager-config-connectivity-debian network-manager-l10n)

TARGET_SUITE="${TARGET_SUITE:-trixie}"
BUILD_IMAGE="${BUILD_IMAGE:-debian:$TARGET_SUITE}"

LOG_PREFIX="build-stack"
build_log() { printf '%s: %s\n' "$LOG_PREFIX" "$*" >&2; }
die() {
	printf '%s: %s\n' "$LOG_PREFIX" "$*" >&2
	exit 2
}
refuse() {
	printf '%s: FAIL CLOSED — %s\n' "$LOG_PREFIX" "$*" >&2
	exit 3
}

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT_PKG_ROOT="$(cd "$HERE/.." && pwd)"

# shellcheck source=./stack-sources.sh
. "$HERE/stack-sources.sh"
BUILD_ORDER=()
for _key in "${STACK_SOURCES[@]}"; do BUILD_ORDER+=("$(stack_recipe_dir "$_key")"); done
unset _key

# Map a packaging directory name to its upstream-pins.yaml source key. Only ModemManager differs.
pin_key() { stack_pin_key "$1"; }

is_known_key() {
	local wanted="$1" dir
	for dir in "${BUILD_ORDER[@]}"; do
		[ "$(pin_key "$dir")" = "$wanted" ] && return 0
	done
	return 1
}

expected_source_set() { # <source-key> <expected-packages-file> [set-name, default all-artifact]
	awk -v want="[$1 ${3:-all-artifact}]" '
		/^\[/ { h=$0; sub(/[ \t]*#.*$/, "", h); insec=(h==want)?1:0; next }
		insec { l=$0; sub(/#.*$/, "", l); gsub(/[ \t]+/, "", l); if (l!="") print l }
	' "$2" | LC_ALL=C sort -u
}

declare -A SELECTED=()
BUILD_DIRS=()
BUILD_SOURCE_KEYS=()

select_key() {
	local key="$1"
	is_known_key "$key" || die "unknown build source '$key' (expected pin-key names: ${STACK_SOURCES[*]})"
	[ -z "${SELECTED[$key]:-}" ] || die "build source '$key' was selected more than once"
	SELECTED["$key"]=1
}

resolve_verdicts_file() { # <path>
	local verdicts_file="$1" line key value mode="" dir
	local -A verdict=()

	[ -r "$verdicts_file" ] || die "VERDICTS_FILE='$verdicts_file' is set but not readable"
	while IFS= read -r line || [ -n "$line" ]; do
		[ -n "$line" ] || continue
		case "$line" in
		\#*) continue ;;
		mode=*)
			[ -z "$mode" ] || die "VERDICTS_FILE='$verdicts_file' contains more than one mode= line"
			mode="${line#mode=}"
			;;
		*=changed | *=unchanged)
			key="${line%%=*}"
			value="${line#*=}"
			is_known_key "$key" || die "VERDICTS_FILE='$verdicts_file' names unknown source '$key'"
			[ -z "${verdict[$key]:-}" ] || die "VERDICTS_FILE='$verdicts_file' verdicts source '$key' more than once"
			verdict["$key"]="$value"
			;;
		*) die "VERDICTS_FILE='$verdicts_file' has unparseable line '$line'" ;;
		esac
	done <"$verdicts_file"

	case "$mode" in
	differential | force-all) ;;
	"") die "VERDICTS_FILE='$verdicts_file' contains no mode= line" ;;
	*) die "VERDICTS_FILE='$verdicts_file' has unrecognized mode '$mode'" ;;
	esac

	for dir in "${BUILD_ORDER[@]}"; do
		key="$(pin_key "$dir")"
		[ -n "${verdict[$key]:-}" ] || die "VERDICTS_FILE='$verdicts_file' contains no verdict for source '$key'"
		if [ "$mode" = force-all ] && [ "${verdict[$key]}" != changed ]; then
			die "VERDICTS_FILE='$verdicts_file' says mode=force-all but source '$key' is '${verdict[$key]}'"
		fi
		if [ "${verdict[$key]}" = changed ]; then select_key "$key"; fi
	done
	build_log "build set read from VERDICTS_FILE='$verdicts_file' (mode=$mode)"
}

resolve_build_set() {
	local normalized token dir key
	local requested=()

	if [ -n "${VERDICTS_FILE:-}" ] && [ "${BUILD_SOURCES+x}" = x ]; then
		die "BUILD_SOURCES and VERDICTS_FILE are mutually exclusive; pass one build-set contract"
	fi

	if [ -n "${VERDICTS_FILE:-}" ]; then
		resolve_verdicts_file "$VERDICTS_FILE"
	elif [ "${BUILD_SOURCES+x}" = x ]; then
		normalized="${BUILD_SOURCES//,/ }"
		if [[ "$normalized" =~ [^[:space:]] ]]; then
			read -r -a requested <<<"$normalized"
		fi
		for token in "${requested[@]}"; do select_key "$token"; done
		build_log "build set read from BUILD_SOURCES='${BUILD_SOURCES}'"
	else
		for dir in "${BUILD_ORDER[@]}"; do select_key "$(pin_key "$dir")"; done
		build_log "no build-set input supplied; defaulting to all sources"
	fi

	for dir in "${BUILD_ORDER[@]}"; do
		key="$(pin_key "$dir")"
		if [ -n "${SELECTED[$key]:-}" ]; then
			BUILD_DIRS+=("$dir")
			BUILD_SOURCE_KEYS+=("$key")
		fi
	done
}

is_selected() { [ -n "${SELECTED[$1]:-}" ]; }

assert_merged_runtime_closure() { # <staged-arch-dir>
	local staged_dir="$1" deb filename package expected got
	local debs=() runtime=() runtime_sorted=()
	local -A seen=()

	shopt -s nullglob
	debs=("$staged_dir"/*.deb)
	shopt -u nullglob
	for deb in "${debs[@]}"; do
		filename="$(basename "$deb")"
		case "$filename" in
		*_*.deb) package="${filename%%_*}" ;;
		*) refuse "merged staged file '$filename' is not a canonical '<package>_<version>_<arch>.deb' name" ;;
		esac
		case "$package" in
		*-dev | *-doc | *-dbgsym | gir1.2-*) continue ;;
		esac
		if [ -n "${seen[$package]:-}" ]; then
			refuse "merged runtime set contains more than one staged deb for package '$package' ('$filename' and '${seen[$package]}')"
		fi
		seen["$package"]="$filename"
		runtime+=("$package")
	done

	if [ "${#runtime[@]}" -gt 0 ]; then
		mapfile -t runtime_sorted < <(printf '%s\n' "${runtime[@]}" | LC_ALL=C sort -u)
	fi
	expected="$(printf '%s\n' "${EXPECTED_RUNTIME[@]}" | LC_ALL=C sort -u)"
	got="$(printf '%s\n' "${runtime_sorted[@]:-}" | sed '/^$/d')"

	if [ "$expected" != "$got" ]; then
		printf '%s: FAIL CLOSED — merged runtime closure drift in %s\n' "$LOG_PREFIX" "$staged_dir" >&2
		comm -23 <(printf '%s\n' "$expected") <(printf '%s\n' "$got") \
			| sed 's/^/  MISSING (expected, not staged): /' >&2 || true
		comm -13 <(printf '%s\n' "$expected") <(printf '%s\n' "$got") \
			| sed 's/^/  UNEXPECTED (staged, not expected): /' >&2 || true
		exit 3
	fi
	build_log "MERGED RUNTIME CLOSURE OK: ${#EXPECTED_RUNTIME[@]} expected packages across built + carried debs in '$staged_dir'"
}

# The arch:all half of the closure: each expected arch:all runtime package has exactly one deb in
# build/all/. Asserted on amd64 runs only, which is where those packages are built; an arm64 run
# neither builds nor removes them.
assert_merged_indep_closure() { # <staged-all-dir>
	local all_dir="$1" pkg matches=() fail=0
	for pkg in "${EXPECTED_RUNTIME_INDEP[@]}"; do
		shopt -s nullglob
		matches=("$all_dir/${pkg}_"*_all.deb)
		shopt -u nullglob
		if [ "${#matches[@]}" -eq 0 ]; then
			printf '%s:   MISSING (expected, not staged): %s in %s\n' "$LOG_PREFIX" "$pkg" "$all_dir" >&2
			fail=1
		elif [ "${#matches[@]}" -gt 1 ]; then
			printf '%s:   AMBIGUOUS: %d staged debs for %s in %s\n' "$LOG_PREFIX" "${#matches[@]}" "$pkg" "$all_dir" >&2
			fail=1
		fi
	done
	[ "$fail" -eq 0 ] || refuse "merged arch:all runtime closure drift in '$all_dir'"
	build_log "MERGED ARCH:ALL CLOSURE OK: ${#EXPECTED_RUNTIME_INDEP[@]} expected packages in '$all_dir'"
}

clean_run_outputs() { # <out-dir> <expected-packages-file> <out-all-dir> <arch>
	local out_dir="$1" expected_file="$2" out_all="$3" arch="$4" key package source_set
	rm -f "$out_dir"/*.changes "$out_dir"/*.buildinfo 2>/dev/null || true
	for key in "${BUILD_SOURCE_KEYS[@]}"; do
		source_set="$(expected_source_set "$key" "$expected_file")"
		[ -n "$source_set" ] || die "source '$key' has no [$key all-artifact] block in '$expected_file'"
		while IFS= read -r package; do
			[ -n "$package" ] || continue
			rm -f "$out_dir/${package}_"*.deb
		done <<<"$source_set"
		# arch:all binaries are rebuilt only by the amd64 run, so only it clears them.
		if stack_builds_indep "$key" && [ "$arch" = amd64 ]; then
			source_set="$(expected_source_set "$key" "$expected_file" indep-artifact)"
			[ -n "$source_set" ] || die "source '$key' builds arch:all binaries but has no [$key indep-artifact] block in '$expected_file'"
			while IFS= read -r package; do
				[ -n "$package" ] || continue
				rm -f "$out_all/${package}_"*_all.deb
			done <<<"$source_set"
		fi
		build_log "cleared stale artifacts for selected source '$key'; carried debs for skipped sources were preserved"
	done
}

guard_test_outputs() { # <release-root> <arch-output> <arch-all-output>
	local release_root="$1" output release_path
	shift
	for output in "$@"; do
		output="$(realpath -m -- "$output")" || die "cannot resolve test output path"
		# Resolve each staging path as it may itself be a symlink.
		for release_path in "$release_root" "$release_root/amd64" "$release_root/arm64" "$release_root/all"; do
			release_path="$(realpath -m -- "$release_path")" || die "cannot resolve release staging path"
			if [[ "${output%/}/" == "${release_path%/}/"* || "${release_path%/}/" == "${output%/}/"* ]]; then
				refuse "test output '$output' overlaps release staging path '$release_path'"
			fi
		done
	done
}

resolve_build_set
CANONICAL_BUILD_SOURCES="${BUILD_SOURCE_KEYS[*]}"

# ==========================================================================================
# HOST ROLE — preserve staged carries, launch selected builds, or prove a zero-build closure.
# ==========================================================================================
if [ "${BUILD_IN_CONTAINER:-0}" != 1 ]; then
	ARCH="${1:-}"
	case "$ARCH" in
	amd64) PLATFORM="linux/amd64" ;;
	arm64) PLATFORM="linux/arm64" ;;
	*) echo "usage: build-stack.sh <amd64|arm64>" >&2; exit 2 ;;
	esac

	PKG_ROOT="$SCRIPT_PKG_ROOT"
	case "${TEST_BUILD:-0}" in
	0 | "") BUILD_TREE="$PKG_ROOT/build" ;;
	1) BUILD_TREE="$PKG_ROOT/build-osbtest" ;;
	*) die "TEST_BUILD='${TEST_BUILD}' must be 0 or 1" ;;
	esac
	OUT="${OUT:-$BUILD_TREE/$ARCH}"
	OUT_ALL="${OUT_ALL:-$BUILD_TREE/all}"
	if [ "${TEST_BUILD:-0}" = 1 ]; then
		guard_test_outputs "$PKG_ROOT/build" "$OUT" "$OUT_ALL"
	fi
	mkdir -p "$OUT" "$OUT_ALL"
	clean_run_outputs "$OUT" "$PKG_ROOT/ci/expected-packages.txt" "$OUT_ALL" "$ARCH"

	build_log "arch=$ARCH platform=$PLATFORM suite=$TARGET_SUITE image=$BUILD_IMAGE"
	build_log "packaging root=$PKG_ROOT"
	build_log "output=$OUT (arch:all: $OUT_ALL)"
	[ "${TEST_BUILD:-0}" != 1 ] || build_log "TEST BUILD: test-build hooks run and versions carry '~${STACK_TEST_LABEL}1'"
	build_log "selected sources (${#BUILD_SOURCE_KEYS[@]}): ${CANONICAL_BUILD_SOURCES:-none}"

	if [ "${#BUILD_SOURCE_KEYS[@]}" -eq 0 ]; then
		build_log "zero-build path: no source selected; no container will be started"
		assert_merged_runtime_closure "$OUT"
		if [ "$ARCH" = amd64 ]; then assert_merged_indep_closure "$OUT_ALL"; fi
		build_log "PASS [$ARCH]: zero sources built; carried-only merged runtime closure is complete"
		exit 0
	fi

	command -v docker >/dev/null 2>&1 || die "docker not found"
	if [ -n "${PREV_MANIFEST_FILE:-}" ] && [ ! -r "$PREV_MANIFEST_FILE" ]; then
		die "PREV_MANIFEST_FILE='$PREV_MANIFEST_FILE' is set but not readable"
	fi
	if [ -n "${RELEASE_VERSION:-}" ] && [ -z "${PREV_MANIFEST_FILE:-}" ] &&
		[ "${#BUILD_SOURCE_KEYS[@]}" -ne "${#BUILD_ORDER[@]}" ]; then
		die "release differential build selects ${#BUILD_SOURCE_KEYS[@]} source(s) but PREV_MANIFEST_FILE is absent; only a force-all bootstrap may initialize counters without a previous manifest"
	fi

	docker_args=(
		run --rm --platform "$PLATFORM"
		-e BUILD_IN_CONTAINER=1
		-e ARCH="$ARCH"
		-e BUILD_SOURCES="$CANONICAL_BUILD_SOURCES"
		-e RELEASE_VERSION="${RELEASE_VERSION:-}"
		-e EXACT_SUFFIX="${EXACT_SUFFIX:-}"
		-e TEST_BUILD="${TEST_BUILD:-0}"
		-e TARGET_SUITE="$TARGET_SUITE"
	)
	if [ -n "${PREV_MANIFEST_FILE:-}" ]; then
		docker_args+=(
			-e PREV_MANIFEST_FILE=/previous-release-manifest.txt
			-v "$PREV_MANIFEST_FILE":/previous-release-manifest.txt:ro
		)
	fi
	docker_args+=(
		-v "$PKG_ROOT":/pkg:ro
		-v "$OUT":/out
		-v "$OUT_ALL":/out-all
		"$BUILD_IMAGE"
		bash /pkg/ci/build-stack.sh "$ARCH"
	)
	docker "${docker_args[@]}"

	build_log "container finished; merged artifacts are in '$OUT'"
	exit 0
fi

# ==========================================================================================
# CONTAINER ROLE — seed skipped sources, then build only selected sources in bootstrap order.
# ==========================================================================================
PKG_MOUNT="${BUILD_STACK_PKG_ROOT:-/pkg}"
OUT_DIR="${BUILD_STACK_OUT_DIR:-/out}"
OUT_ALL_DIR="${BUILD_STACK_OUT_ALL_DIR:-/out-all}"
STUB_BUILD_DIR="${BUILD_STACK_STUB_DIR:-}"
[ -d "$PKG_MOUNT" ] || die "container packaging root '$PKG_MOUNT' is not a directory"
[ -d "$OUT_DIR" ] || die "container output '$OUT_DIR' is not a directory"
[ -d "$OUT_ALL_DIR" ] || die "container arch:all output '$OUT_ALL_DIR' is not a directory"
if [ -n "$STUB_BUILD_DIR" ] && [ ! -d "$STUB_BUILD_DIR" ]; then
	die "BUILD_STACK_STUB_DIR='$STUB_BUILD_DIR' is set but not a directory"
fi

ARCH="${ARCH:-}"
if [ -z "$ARCH" ]; then
	[ -z "$STUB_BUILD_DIR" ] || die "ARCH is required with BUILD_STACK_STUB_DIR"
	ARCH="$(dpkg --print-architecture)"
fi

log()  { echo "  [build] $*"; }
step() { echo; echo "==== $* ===="; }

if [ "${#BUILD_SOURCE_KEYS[@]}" -eq 0 ]; then
	build_log "zero-build container role: no source selected; skipping all tooling and build setup"
	assert_merged_runtime_closure "$OUT_DIR"
	if [ "$ARCH" = amd64 ]; then assert_merged_indep_closure "$OUT_ALL_DIR"; fi
	exit 0
fi

if [ -n "$STUB_BUILD_DIR" ]; then
	echo "== stubbed in-container build (target=$ARCH) =="
	log "BUILD_STACK_STUB_DIR active: real apt and dpkg-buildpackage commands are disabled"
else
	echo "== in-container build (arch=$(dpkg --print-architecture), target=$ARCH, $(uname -m)) =="
	# Build-suite parity is a GATE, not a convention: a stack built against a different suite
	# than the device runs loads with a GLIBC_ symbol error no build step can observe.
	container_suite="$(. /etc/os-release 2>/dev/null && printf '%s' "${VERSION_CODENAME:-}")"
	[ -n "$container_suite" ] || refuse "container does not report VERSION_CODENAME; the build suite cannot be verified against TARGET_SUITE='$TARGET_SUITE'"
	[ "$container_suite" = "$TARGET_SUITE" ] ||
		refuse "build-suite drift: container is '$container_suite' but TARGET_SUITE is '$TARGET_SUITE'"
	log "build-suite parity OK: container suite '$container_suite' matches TARGET_SUITE"
fi

export DEBIAN_FRONTEND=noninteractive
if [ -n "$STUB_BUILD_DIR" ]; then
	NPROC=1
else
	NPROC="$(nproc)"
fi
export DEB_BUILD_OPTIONS="nocheck nodoc parallel=$NPROC"
export DEBEMAIL="ci@ceralive.tv"
export DEBFULLNAME="CeraLive CI"

if [ -z "$STUB_BUILD_DIR" ]; then
	# apt drops to `_apt`, which cannot read a file: repo under mktemp's 0700 directory.
	echo 'APT::Sandbox::User "root";' > /etc/apt/apt.conf.d/01-no-sandbox
	step "install build tooling"
	apt-get update -qq
	apt-get install -y -qq --no-install-recommends \
		build-essential dpkg-dev devscripts equivs \
		meson ninja-build pkgconf ca-certificates curl xz-utils bzip2 >/dev/null
	DPKGBP_VER="$(dpkg-buildpackage --version 2>/dev/null | sed -n '1p' || true)"
	log "toolchain ready: $DPKGBP_VER"
else
	step "install build tooling (stubbed)"
	log "toolchain stub ready"
fi

WORK="$(mktemp -d "${TMPDIR:-/tmp}/mmbuild.XXXXXX")"
cleanup() { rm -rf "$WORK"; }
trap cleanup EXIT
PKGW="$WORK/pkg"
cp -a "$PKG_MOUNT" "$PKGW"
REPO="$WORK/repo"
mkdir -p "$REPO"
: >"$REPO/Packages"

if [ -z "$STUB_BUILD_DIR" ]; then
	echo "deb [trusted=yes] file:$REPO ./" > /etc/apt/sources.list.d/local-mm.list
	cat > /etc/apt/preferences.d/local-mm.pref <<'EOF'
Package: *
Pin: origin ""
Pin-Priority: 1001
EOF
	apt-get update -qq
fi

refresh_repo() {
	if [ -n "$STUB_BUILD_DIR" ]; then
		find "$REPO" -maxdepth 1 -type f -name '*.deb' -printf '%f\n' | LC_ALL=C sort >"$REPO/Packages"
	else
		(cd "$REPO" && dpkg-scanpackages -m . /dev/null >Packages 2>/dev/null)
		apt-get update -qq
	fi
}

seed_carried_source() { # <source-key>
	local source_name="$1" package source_set count=0
	local matches=()
	source_set="$(expected_source_set "$source_name" "$PKGW/ci/expected-packages.txt")"
	[ -n "$source_set" ] || die "source '$source_name' has no [$source_name all-artifact] block in '$PKGW/ci/expected-packages.txt'"

	while IFS= read -r package; do
		[ -n "$package" ] || continue
		shopt -s nullglob
		matches=("$OUT_DIR/${package}_"*.deb)
		shopt -u nullglob
		if [ "${#matches[@]}" -eq 0 ]; then
			refuse "skipped source '$source_name' carried package '$package' is missing from '$OUT_DIR'; build-deps must never fall back to the stock suite"
		fi
		if [ "${#matches[@]}" -gt 1 ]; then
			refuse "skipped source '$source_name' carried package '$package' has ${#matches[@]} staged debs in '$OUT_DIR'; the local repo seed requires exactly one version"
		fi
		cp "${matches[0]}" "$REPO/"
		count=$((count + 1))
	done <<<"$source_set"
	if stack_builds_indep "$source_name"; then
		source_set="$(expected_source_set "$source_name" "$PKGW/ci/expected-packages.txt" indep-artifact)"
		[ -n "$source_set" ] || die "source '$source_name' has no [$source_name indep-artifact] block in '$PKGW/ci/expected-packages.txt'"
		while IFS= read -r package; do
			[ -n "$package" ] || continue
			shopt -s nullglob
			matches=("$OUT_ALL_DIR/${package}_"*_all.deb)
			shopt -u nullglob
			[ "${#matches[@]}" -eq 1 ] ||
				refuse "skipped source '$source_name' carried arch:all package '$package' has ${#matches[@]} staged debs in '$OUT_ALL_DIR' (exactly one required)"
			cp "${matches[0]}" "$REPO/"
			count=$((count + 1))
		done <<<"$source_set"
	fi
	log "seed $source_name: copied $count carried deb(s) into the local apt repo"
}

step "seed local apt repo with carried debs for skipped sources"
seeded_sources=0
for dir in "${BUILD_ORDER[@]}"; do
	key="$(pin_key "$dir")"
	if ! is_selected "$key"; then
		seed_carried_source "$key"
		seeded_sources=$((seeded_sources + 1))
	fi
done
if [ "$seeded_sources" -gt 0 ]; then
	refresh_repo
	log "carried-deb seed complete before first BUILD; Pin-Priority 1001 local repo contains every skipped source"
else
	log "no skipped source; local apt repo starts empty and will be populated in bootstrap order"
fi

INJECT_ARG="${RELEASE_VERSION:-}"
[ -n "$INJECT_ARG" ] || INJECT_ARG="--dev"
for dir in "${BUILD_DIRS[@]}"; do
	key="$(pin_key "$dir")"
	step "inject version for $key ($INJECT_ARG)"
	(cd "$PKGW" && bash ci/inject-deb-version.sh --source "$key" "$INJECT_ARG")
done

pin_scalar() {
	awk -v src="$1" -v key="$2" '
		$0 ~ "^  " src ":[ \t]*$" { inblk=1; next }
		inblk && /^  [^ ]/ { inblk=0 }
		inblk && /^[^ ]/   { inblk=0 }
		inblk && $0 ~ "^    " key ":" {
			v=$0; sub("^    " key ":[ \t]*", "", v); gsub(/^"|"$/, "", v); print v; exit
		}
	' "$PKGW/upstream-pins.yaml"
}

build_one() {
	local dir="$1" key
	key="$(pin_key "$dir")"
	step "BUILD $dir  (pin key: $key)"

	if [ -n "$STUB_BUILD_DIR" ]; then
		local fixture="$STUB_BUILD_DIR/$key" file
		local fixture_debs=() fixture_changes=() fixture_buildinfo=()
		[ -d "$fixture" ] || die "stub build for source '$key' has no fixture directory '$fixture'"
		shopt -s nullglob
		fixture_debs=("$fixture"/*.deb)
		fixture_changes=("$fixture"/*.changes)
		fixture_buildinfo=("$fixture"/*.buildinfo)
		shopt -u nullglob
		[ "${#fixture_debs[@]}" -gt 0 ] || die "stub build for source '$key' contains no .deb"
		[ "${#fixture_changes[@]}" -gt 0 ] || die "stub build for source '$key' contains no .changes"
		for file in "${fixture_debs[@]}"; do
			case "$file" in
			*_all.deb) cp "$file" "$OUT_ALL_DIR/" ;;
			*) cp "$file" "$OUT_DIR/" ;;
			esac
			cp "$file" "$REPO/"
		done
		for file in "${fixture_changes[@]}"; do cp "$file" "$OUT_DIR/"; done
		for file in "${fixture_buildinfo[@]}"; do cp "$file" "$OUT_DIR/"; done
		refresh_repo
		log "$dir stub-built; fixture artifacts entered output + local repo"
		return 0
	fi

	local src ver upstream noepoch
	src="$(dpkg-parsechangelog -l "$PKGW/$dir/debian/changelog" -S Source)"
	ver="$(dpkg-parsechangelog -l "$PKGW/$dir/debian/changelog" -S Version)"
	noepoch="${ver#*:}"          # 2:2.10-24+ceralive.1 -> 2.10-24+ceralive.1
	upstream="${noepoch%-*}"     # drop the Debian revision -> 2.10
	log "source=$src version=$ver upstream=$upstream"

	local url name sha
	url="$(pin_scalar "$key" orig_tar_url)"
	name="$(pin_scalar "$key" orig_tar_name)"
	sha="$(pin_scalar "$key" orig_tar_sha256)"
	if [ -z "$url" ] || [ -z "$name" ] || [ -z "$sha" ]; then
		die "missing pin for source '$key'"
	fi
	log "orig: $name"
	curl -fsSL --retry 3 --retry-delay 2 -o "$WORK/$name" "$url"
	local got
	got="$(sha256sum "$WORK/$name" | awk '{print $1}')"
	[ "$got" = "$sha" ] || refuse "orig sha256 drift for '$name' (source '$key': pin $sha, got $got)"
	log "orig sha256 OK ($sha)"

	local bdir="$WORK/build"
	mkdir -p "$bdir"
	local tree="$bdir/${src}-${upstream}"
	rm -rf "$tree"
	mkdir -p "$tree"
	tar -xf "$WORK/$name" -C "$tree" --strip-components=1
	cp -a "$PKGW/$dir/debian" "$tree/debian"
	cp "$WORK/$name" "$bdir/${src}_${upstream}.orig.${name#*.orig.}"

	if [ "${TEST_BUILD:-0}" = 1 ] && [ -r "$PKGW/$dir/test-build.sh" ]; then
		log "TEST BUILD: running $dir/test-build.sh on the unpacked tree"
		bash "$PKGW/$dir/test-build.sh" "$tree"
	fi

	local profiles profile_args=()
	profiles="$(stack_build_profiles "$key")"
	if [ -n "$profiles" ]; then
		profile_args=(-P"${profiles// /,}")
		log "build profiles: $profiles"
	fi

	log "apt-get build-dep (Pin-Priority 1001 local repo supplies built + carried stack deps)"
	apt-get build-dep -y --no-install-recommends "${profile_args[@]}" "$tree" >/dev/null

	local gir_names
	gir_names="$(find "$REPO" -maxdepth 1 -name 'gir1.2-*.deb' -printf '%f\n' 2>/dev/null \
		| sed 's/_.*//' | sort -u | tr '\n' ' ')"
	if [ -n "${gir_names// /}" ]; then
		log "install local gir typelibs so dh_girepository resolves them: $gir_names"
		# shellcheck disable=SC2086  # package names are intentionally split for apt-get argv
		apt-get install -y --no-install-recommends $gir_names >/dev/null
	fi

	# arch:all binaries are built once, on amd64: `-b` there (arch + indep in one build), `-B`
	# everywhere else.
	local scope=-B
	if stack_builds_indep "$key" && [ "$ARCH" = amd64 ]; then scope=-b; fi
	local dbo="" word drop
	for word in $DEB_BUILD_OPTIONS; do
		for drop in $(stack_build_options_drop "$key"); do [ "$word" != "$drop" ] || continue 2; done
		dbo="${dbo:+$dbo }$word"
	done
	log "dpkg-buildpackage $scope ${profile_args[*]} (DEB_BUILD_OPTIONS='$dbo')"
	(cd "$tree" && DEB_BUILD_OPTIONS="$dbo" dpkg-buildpackage "$scope" "${profile_args[@]}" -us -uc)

	find "$bdir" -maxdepth 1 -name '*.changes' -exec cp -t "$OUT_DIR" {} + 2>/dev/null || true
	find "$bdir" -maxdepth 1 -name '*.buildinfo' -exec cp -t "$OUT_DIR" {} + 2>/dev/null || true
	find "$bdir" -maxdepth 1 -name '*_all.deb' -exec cp -t "$OUT_ALL_DIR" {} + 2>/dev/null || true
	find "$bdir" -maxdepth 1 -name '*.deb' ! -name '*_all.deb' -exec cp -t "$OUT_DIR" {} + 2>/dev/null || true
	find "$bdir" -maxdepth 1 -name '*.deb' -exec mv -t "$REPO" {} + 2>/dev/null || true
	rm -rf "$tree"

	refresh_repo
	local repo_debs=()
	shopt -s nullglob
	repo_debs=("$REPO"/*.deb)
	shopt -u nullglob
	log "$dir built; local repo now has ${#repo_debs[@]} .deb(s)"
}

for dir in "${BUILD_DIRS[@]}"; do build_one "$dir"; done

step "fresh-source package-set equality (selected sources only, from *.changes)"
bash "$PKGW/ci/check-package-sets.sh" "$OUT_DIR" "$PKGW/ci/expected-packages.txt"

step "merged runtime closure verification (freshly built + carried debs)"
assert_merged_runtime_closure "$OUT_DIR"
if [ "$ARCH" = amd64 ]; then assert_merged_indep_closure "$OUT_ALL_DIR"; fi

echo
echo "PASS [$ARCH]: ${#BUILD_SOURCE_KEYS[@]} selected source(s) built in bootstrap order; skipped-source debs seeded before BUILD; merged runtime closure complete."
