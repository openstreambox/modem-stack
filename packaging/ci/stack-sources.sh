#!/usr/bin/env bash
# stack-sources.sh — SOURCED library: the one list of upstream sources this pipeline rebuilds,
# and the per-source facts every script needs about them.
#
# Before this file each script carried its own copy of "the four sources" (build order, recipe
# directory, version suffix). Adding a source meant finding every copy; missing one failed
# silently (a source the detector never verdicts is never rebuilt). The scripts now read the list
# from here, and upstream-pins.yaml must name exactly these sources (detect-changed-sources.sh
# fails closed otherwise).
#
# SOURCES (pin keys, in the mandatory bootstrap order)
#   libqrtr-glib -> libmbim -> libqmi -> modemmanager   the ModemManager stack
#   network-manager                                     after modemmanager (libmm-glib-dev)
#   wpa                                                 independent of the rest
#
# SUFFIX MODES (docs/VERSIONING.md)
#   below-upstream  `<debian-version>~ceralive.N`. The four ModemManager-stack sources. Sorts
#                   below the same Debian version; above stock because the pinned upstream is
#                   newer than the suite's.
#   above-stock     `<debian-version>+ceralive.N`. network-manager and wpa, which rebuild the
#                   suite's OWN revision with a patch series and replace packages the image
#                   already installs, so the rebuild must sort above that exact stock version
#                   (stock -> ours is a plain upgrade). A Debian update (`+deb13uN`) sorts above
#                   ours and is rebuilt as `<that version>+ceralive.N`.
#
# ARCHITECTURE-INDEPENDENT BINARIES
#   network-manager also builds `Architecture: all` packages. Those are built once, on amd64,
#   into build/all/ (the companion's directory) and listed in expected-packages.txt under
#   `[<source> indep-artifact]`.
#
# TEST BUILDS
#   A source with a `<recipe>/test-build.sh` hook can be built as a test build
#   (`TEST_BUILD=1 build-stack.sh <arch>`): the hook switches on test-only code, and the version
#   gains `~osbtest1`, which the release scripts refuse.
#
# USAGE   . "$(dirname "${BASH_SOURCE[0]}")/stack-sources.sh"

# shellcheck disable=SC2034  # read by the scripts that source this file
STACK_SOURCES=(libqrtr-glib libmbim libqmi modemmanager network-manager wpa)

# The RUNTIME CLOSURE: the binaries a device installs, i.e. every binary of these sources except
# development, documentation, introspection and debug-symbol packages. The arch-dependent ones
# are built per architecture; the arch-independent ones once, on amd64, into build/all/. The
# companion (ceralive-modem-support) is a separate arch:all runtime package, not listed here.
# shellcheck disable=SC2034
STACK_RUNTIME_PKGS=(libmbim-glib4 libmbim-proxy libmbim-utils libmm-glib0 libqmi-glib5 \
	libqmi-proxy libqmi-utils libqrtr-glib0 modemmanager \
	libnm0 network-manager \
	eapoltest hostapd wpasupplicant)
# shellcheck disable=SC2034
STACK_RUNTIME_INDEP_PKGS=(network-manager-config-connectivity-debian network-manager-l10n)

# The version label a test build appends; the release scripts refuse any .deb that carries it.
# shellcheck disable=SC2034
STACK_TEST_LABEL="osbtest"

stack_is_source() { # <pin-key>
	local s
	for s in "${STACK_SOURCES[@]}"; do [ "$s" = "$1" ] && return 0; done
	return 1
}

# Pin key -> checked-in recipe directory under packaging/. Only ModemManager differs.
stack_recipe_dir() { case "$1" in modemmanager) echo ModemManager ;; *) echo "$1" ;; esac; }

# Recipe directory -> pin key.
stack_pin_key() { case "$1" in ModemManager) echo modemmanager ;; *) echo "$1" ;; esac; }

stack_suffix_mode() { # <pin-key> -> below-upstream | above-stock
	case "$1" in
	network-manager | wpa) echo above-stock ;;
	*) echo below-upstream ;;
	esac
}

# The character that joins the Debian version and the ceralive suffix: `~` or `+`.
stack_suffix_sep() {
	case "$(stack_suffix_mode "$1")" in above-stock) echo '+' ;; *) echo '~' ;; esac
}

stack_builds_indep() { # <pin-key> -> 0 when the source also builds Architecture: all binaries
	case "$1" in network-manager) return 0 ;; *) return 1 ;; esac
}

stack_build_profiles() { # <pin-key> -> DEB_BUILD_PROFILES for the source (may be empty)
	case "$1" in wpa) echo "noudeb pkg.wpa.nogui" ;; *) echo "" ;; esac
}

# DEB_BUILD_OPTIONS words a source cannot build with (build-stack.sh sets `nocheck nodoc`).
# wpa: debian/rules' execute_after_dh_installexamples runs `sed -i` over the installed example
# sources, which `nodoc` leaves uninstalled, so the build fails; wpa is built with its docs, as
# Debian builds it.
stack_build_options_drop() { # <pin-key> -> space-separated option words to remove (may be empty)
	case "$1" in wpa) echo "nodoc" ;; *) echo "" ;; esac
}

stack_freshness_mode() { # <pin-key> -> tags | suite
	case "$1" in network-manager | wpa) echo suite ;; *) echo tags ;; esac
}

# The Debian version without any ceralive suffix: `1.24.2-2~ceralive.3` -> `1.24.2-2`,
# `2:2.10-24+deb13u1+ceralive.2` -> `2:2.10-24+deb13u1`.
stack_version_base() {
	local v="$1"
	v="${v%%~ceralive*}"
	v="${v%%+ceralive*}"
	printf '%s\n' "$v"
}

# The ceralive suffix of a version, including its separator, or nothing.
stack_version_suffix() {
	local v="$1" base
	base="$(stack_version_base "$v")"
	printf '%s\n' "${v#"$base"}"
}

# A Debian version with its epoch removed, as dpkg spells it in a .deb file name.
stack_version_no_epoch() { printf '%s\n' "${1#*:}"; }

# 0 when a version or file name carries the test-build label.
stack_is_test_build_version() { case "$1" in *"~$STACK_TEST_LABEL"*) return 0 ;; esac; return 1; }
