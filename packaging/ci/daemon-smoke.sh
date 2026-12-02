#!/usr/bin/env bash
# daemon-smoke.sh <amd64|arm64> — start the rebuilt ModemManager, wpa_supplicant and
# NetworkManager on a real system bus and prove they are working daemons, not just installable
# file sets.
#
# Inside a throwaway `debian:$TARGET_SUITE` container (default trixie) it installs system
# D-Bus + polkit + the suite's stock NetworkManager, then the build output over it (the rebuilt
# network-manager and wpasupplicant replace stock as a plain upgrade), then:
#   * starts a system dbus-daemon and the daemons on it;
#   * `busctl introspect` the MM service at its root path -> the ObjectManager interface;
#   * `mmcli --version` reports the PINNED ModemManager upstream version (read-pin.sh, never
#     hardcoded — it tracks upstream-pins.yaml automatically across bumps);
#   * the udev-rules + FCC-unlock dispatcher directories exist at their install paths;
#   * the GIR typelib (gir1.2-modemmanager-1.0) and the Vala .vapi (libmm-glib-dev) are present;
#   * network-manager and wpasupplicant are the rebuilt `+ceralive` versions on the pinned base;
#   * wpa_supplicant (D-Bus control interface) owns fi.w1.wpa_supplicant1 and exports its root
#     object, and `wpa_supplicant -v` reports the pinned upstream version;
#   * NetworkManager owns org.freedesktop.NetworkManager and `nmcli --version` reports the
#     pinned upstream version.
#
# There is no modem or Wi-Fi hardware in CI, so the daemons start with zero devices — their root
# objects are still exported, which is exactly what the smoke asserts. amd64 only by default
# (apt-install + daemon start under arm64 QEMU is too slow for a runner; arm64 daemon smoke
# is a bench/HIL item, see cli/ A6.1).
#
# EXIT  0 smoke green. 2 usage/env. non-zero = a smoke failure.
set -euo pipefail

# ==========================================================================================
# HOST ROLE — launch the container.
# ==========================================================================================
if [ "${IN_CONTAINER:-0}" != "1" ]; then
	ARCH="${1:-amd64}"
	case "$ARCH" in
		amd64) PLATFORM="linux/amd64" ;;
		arm64) PLATFORM="linux/arm64" ;;
		*) echo "usage: daemon-smoke.sh <amd64|arm64>" >&2; exit 2 ;;
	esac
	HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
	PKG_ROOT="$(cd "$HERE/.." && pwd)"
	BUILD_DIR="${BUILD_DIR:-$PKG_ROOT/build/$ARCH}"
	# network-manager's Architecture: all binaries (built once, amd64 run).
	ALL_DIR="${ALL_DIR:-$PKG_ROOT/build/all}"

	TARGET_SUITE="${TARGET_SUITE:-trixie}"
	SMOKE_IMAGE="${SMOKE_IMAGE:-debian:$TARGET_SUITE}"

	command -v docker >/dev/null 2>&1 || { echo "smoke: docker not found" >&2; exit 2; }
	ls "$BUILD_DIR"/*.deb >/dev/null 2>&1 || {
		echo "smoke: no .deb in $BUILD_DIR — run ci/build-stack.sh $ARCH first" >&2; exit 2; }
	[ -d "$ALL_DIR" ] || { echo "smoke: no arch:all dir $ALL_DIR — run ci/build-stack.sh amd64 first" >&2; exit 2; }

	echo "======================================================================"
	echo "daemon smoke   arch=$ARCH"
	echo "  build dir: $BUILD_DIR"
	echo "  image:     $SMOKE_IMAGE"
	echo "======================================================================"

	# --privileged is NOT required: a plain container can run its own dbus-daemon + MM.
	docker run --rm --platform "$PLATFORM" \
		-e IN_CONTAINER=1 -e ARCH="$ARCH" \
		-v "$PKG_ROOT":/pkg:ro \
		-v "$BUILD_DIR":/debs:ro \
		-v "$ALL_DIR":/debs-all:ro \
		"$SMOKE_IMAGE" \
		bash /pkg/ci/daemon-smoke.sh "$ARCH"

	echo
	echo "======================================================================"
	echo "DAEMON SMOKE PASS [$ARCH]"
	echo "======================================================================"
	exit 0
fi

# ==========================================================================================
# CONTAINER ROLE — install, start the daemon, assert.
# ==========================================================================================
ARCH="${ARCH:-$(dpkg --print-architecture)}"
export DEBIAN_FRONTEND=noninteractive
case "$ARCH" in amd64) MA=x86_64-linux-gnu ;; arm64) MA=aarch64-linux-gnu ;; *) MA="$(dpkg --print-architecture)-linux-gnu" ;; esac

echo
echo "== in-container daemon smoke (arch=$(dpkg --print-architecture), multiarch=$MA) =="

echo 'APT::Sandbox::User "root";' > /etc/apt/apt.conf.d/01-no-sandbox
apt-get update -qq

# System bus (dbus), busctl (systemd), polkit, NetworkManager, mmcli deps, and dpkg-dev
# (dpkg-scanpackages for the local repo). --no-install-recommends keeps NM from pulling stock
# modemmanager back in as a recommend.
echo "-- installing system D-Bus + polkit + NetworkManager + tooling --"
apt-get install -y -qq --no-install-recommends \
	dbus systemd polkitd network-manager wpasupplicant \
	dpkg-dev iproute2 udev ca-certificates >/tmp/base.log 2>&1 || { sed 's/^/    /' /tmp/base.log; echo "FAIL: base install"; exit 1; }

NM_STOCK_VER="$(dpkg-query -W -f='${Version}' network-manager 2>/dev/null || echo '?')"
WPA_STOCK_VER="$(dpkg-query -W -f='${Version}' wpasupplicant 2>/dev/null || echo '?')"
echo "-- stock NetworkManager installed: $NM_STOCK_VER (wpasupplicant $WPA_STOCK_VER)"

# Local repo of the built stack, pinned above the suite archive (coherent ceralive set wins).
# network-manager's arch:all binaries come from /debs-all (the companion there is not needed).
REPO=/tmp/localrepo
rm -rf "$REPO"; mkdir -p "$REPO"; cp /debs/*.deb "$REPO/"
for f in /debs-all/network-manager-*_all.deb; do [ -e "$f" ] && cp "$f" "$REPO/"; done
( cd "$REPO" && dpkg-scanpackages -m . /dev/null > Packages 2>/dev/null )
echo "deb [trusted=yes] file:$REPO ./" > /etc/apt/sources.list.d/local-mm.list
printf 'Package: *\nPin: origin ""\nPin-Priority: 1001\n' > /etc/apt/preferences.d/local-mm.pref
apt-get update -qq

echo "-- installing rebuilt MM 1.24 runtime + GIR + dev (for typelib/.vapi) --"
apt-get install -y -qq --allow-downgrades \
	modemmanager libmm-glib0 libmbim-glib4 libmbim-proxy libmbim-utils \
	libqmi-glib5 libqmi-proxy libqmi-utils libqrtr-glib0 \
	gir1.2-modemmanager-1.0 libmm-glib-dev >/tmp/mm.log 2>&1 || { sed 's/^/    /' /tmp/mm.log; echo "FAIL: MM install"; exit 1; }
echo "-- modemmanager installed: $(dpkg-query -W -f='${Version}' modemmanager)"

# The rebuilt network-manager and wpasupplicant replace stock as a plain upgrade: no
# --allow-downgrades (their `+ceralive.N` suffix sorts above the suite revision they rebuild).
echo "-- upgrading to the rebuilt network-manager + wpasupplicant (no --allow-downgrades) --"
apt-get install -y -qq --no-install-recommends network-manager libnm0 wpasupplicant \
	>/tmp/nm.log 2>&1 || { sed 's/^/    /' /tmp/nm.log; echo "FAIL: network-manager/wpasupplicant upgrade"; exit 1; }
NM_VER="$(dpkg-query -W -f='${Version}' network-manager 2>/dev/null || echo '?')"
WPA_VER="$(dpkg-query -W -f='${Version}' wpasupplicant 2>/dev/null || echo '?')"
echo "-- network-manager installed: $NM_VER, wpasupplicant installed: $WPA_VER"

fail=0
ok()   { echo "  ok: $*"; }
bad()  { echo "  FAIL: $*"; fail=1; }

# ---- start a system D-Bus, then the ModemManager daemon on it ----------------------------
echo
echo "==== starting system D-Bus + ModemManager daemon ===="
mkdir -p /run/dbus
dbus-uuidgen --ensure=/etc/machine-id
dbus-daemon --system --fork
sleep 1
[ -S /run/dbus/system_bus_socket ] && ok "system bus socket up" || bad "no system bus socket"

# polkit is installed (plan: "polkit installed"); start it too for realism (best-effort).
if [ -x /usr/lib/polkit-1/polkitd ]; then /usr/lib/polkit-1/polkitd --no-debug >/tmp/polkitd.log 2>&1 & sleep 1; ok "polkitd started (pid $!)"; fi

# Resolve the unique owner without activation. Use that same connection for the smoke probe
# so a replacement daemon cannot answer if the process we launched goes away.
wait_for_bus_owner() { # <well-known-name> <expected-pid> <attempts>
	local name="$1" pid="$2" attempts="$3" reply owner i
	for ((i=0; i<attempts; i++)); do
		if reply="$(busctl --system call org.freedesktop.DBus /org/freedesktop/DBus \
			org.freedesktop.DBus GetNameOwner s "$name" 2>/dev/null)" &&
			[[ "$reply" == 's ":'*'"' ]]; then
			owner="${reply#s \"}"
			owner="${owner%\"}"
			if reply="$(busctl --system call org.freedesktop.DBus /org/freedesktop/DBus \
				org.freedesktop.DBus GetConnectionUnixProcessID s "$owner" 2>/dev/null)" &&
				[ "$reply" = "u $pid" ]; then
				printf '%s\n' "$owner"
				return 0
			fi
		fi
		kill -0 "$pid" 2>/dev/null || break
		sleep 0.5
	done
	return 1
}

# MM daemon in the background; poll until it owns its well-known name (<= ~15s).
/usr/sbin/ModemManager --debug >/tmp/mm-daemon.log 2>&1 &
MM_PID=$!
if MM_OWNER="$(wait_for_bus_owner org.freedesktop.ModemManager1 "$MM_PID" 30)"; then
	ok "ModemManager owns org.freedesktop.ModemManager1 (pid $MM_PID)"
else
	tail -40 "/tmp/mm-daemon.log" | sed 's/^/    /'
	bad "org.freedesktop.ModemManager1 was never owned by the launched ModemManager (pid $MM_PID)"
fi

# ---- ASSERTION 1: busctl introspect shows ObjectManager at the root path ------------------
echo
echo "==== busctl introspect (root ObjectManager) ===="
if [ -n "$MM_OWNER" ]; then
	INTRO="$(busctl --system introspect "$MM_OWNER" /org/freedesktop/ModemManager1 2>/tmp/introspect.err || true)"
	echo "$INTRO" | sed 's/^/    /'
	if echo "$INTRO" | grep -q 'org.freedesktop.DBus.ObjectManager'; then ok "root path exposes org.freedesktop.DBus.ObjectManager"; else sed 's/^/    /' /tmp/introspect.err; bad "ObjectManager interface not found at root"; fi
fi

# ---- ASSERTION 2: mmcli --version reports the PINNED upstream version --------------------
echo
echo "==== mmcli --version ===="
# Derived from upstream-pins.yaml (never hardcoded): the mounted /pkg tree carries read-pin.sh.
MM_TAG="$(bash "$(dirname "${BASH_SOURCE[0]}")/read-pin.sh" modemmanager upstream_tag)"
MM_TAG_RE="${MM_TAG//./\\.}"
MMCLI_V="$(mmcli --version 2>&1 | head -1)"
echo "    $MMCLI_V  (expecting pinned upstream $MM_TAG)"
echo "$MMCLI_V" | grep -qE "(^|[^0-9.])${MM_TAG_RE}([^0-9]|\$)" && ok "mmcli reports $MM_TAG" || bad "mmcli version is not $MM_TAG"

# ---- ASSERTION 3: udev-rules + FCC-unlock dispatcher directories at install paths --------
echo
echo "==== udev / FCC-unlock install paths ===="
ls /usr/lib/udev/rules.d/77-mm-*.rules >/dev/null 2>&1 && ok "udev rules present (/usr/lib/udev/rules.d/77-mm-*.rules)" || bad "udev rules missing"
[ -d /etc/ModemManager/fcc-unlock.d ]                && ok "FCC-unlock dispatcher dir (/etc/ModemManager/fcc-unlock.d)" || bad "FCC-unlock dispatcher dir missing"
[ -d /usr/share/ModemManager/fcc-unlock.available.d ] && ok "FCC-unlock available dir (/usr/share/ModemManager/fcc-unlock.available.d)" || bad "FCC-unlock available dir missing"

# ---- ASSERTION 4: GIR typelib + Vala .vapi are FUNCTIONAL, not merely present -------------
# A presence-only stat of the .typelib / .gir / .vapi would still pass if the GI
# adaptation emitted a typelib PyGObject cannot load or a .vapi valac cannot compile against.
# Exercise both for real instead — either failure invalidates the GI-1.74 adaptation.
echo
echo "==== GIR / Vala FUNCTIONAL checks (typelib import + Vala compile-link) ===="
echo "-- typelib multiarch dir: /usr/lib/${MA}/girepository-1.0 --"
echo "-- installing python3-gi + valac + build-essential + pkg-config --"
apt-get install -y -qq python3-gi valac build-essential pkg-config >/tmp/gi-tooling.log 2>&1 \
	|| { sed 's/^/    /' /tmp/gi-tooling.log; bad "GI tooling install failed"; }

# (i) Typelib functional import: PyGObject loads ModemManager-1.0.typelib and resolves a REAL
#     enum member. The GI Python form is the enum member ModemManager.ModemCapability.LTE, NOT a
#     flat MODEM_CAPABILITY_LTE constant (that flat form does not exist under GI's Python bindings).
if GI_OUT="$(python3 -c 'import gi; gi.require_version("ModemManager", "1.0"); from gi.repository import ModemManager; print(ModemManager.ModemCapability.LTE)' 2>/tmp/gi-py.err)"; then
	ok "typelib import via PyGObject works: ModemManager.ModemCapability.LTE = ${GI_OUT}"
else
	sed 's/^/    /' /tmp/gi-py.err; bad "typelib functional import failed (PyGObject could not load ModemManager-1.0.typelib)"
fi

# (ii) Vala compile+link that GENUINELY uses the library: it references the enum member
#      MM.ModemCapability.LTE and calls the real libmm-glib function build_string_from_mask() —
#      a genuine undefined symbol resolved from libmm-glib.so at link time, so a no-symbol
#      program cannot false-pass. valac -C emits C from the .vapi; cc compiles+links it with the
#      mm-glib pkg-config flags. (Running the binary is a bonus — it needs no D-Bus here.)
VALA_DIR="$(mktemp -d)"
cat > "$VALA_DIR/mini.vala" <<'EOF'
void main () {
	var cap = MM.ModemCapability.LTE;
	string s = cap.build_string_from_mask ();
	stdout.printf ("MM.ModemCapability.LTE=%d mask=%s\n", (int) cap, s);
}
EOF
if ( cd "$VALA_DIR" && valac -C --pkg libmm-glib mini.vala ) >/tmp/valac.log 2>&1 && [ -f "$VALA_DIR/mini.c" ]; then
	read -ra MM_PC < <(pkg-config --cflags --libs mm-glib) || true
	if ( cd "$VALA_DIR" && cc mini.c "${MM_PC[@]}" -o mini ) >/tmp/cc.log 2>&1; then
		ok "Vala compile+link against libmm-glib succeeded (valac -C + cc \$(pkg-config mm-glib)); ran: $("$VALA_DIR/mini" 2>/dev/null || echo '<link OK>')"
	else
		sed 's/^/    /' /tmp/cc.log; bad "Vala C compile+link against libmm-glib failed"
	fi
else
	sed 's/^/    /' /tmp/valac.log; bad "valac could not compile the Vala program against libmm-glib (.vapi absent or GI adaptation broken)"
fi
rm -rf "$VALA_DIR"

# ---- ASSERTION 5: the rebuilt network-manager and wpasupplicant are installed --------------
echo
echo "==== rebuilt network-manager + wpasupplicant versions ===="
# shellcheck source=stack-sources.sh
. "$(dirname "${BASH_SOURCE[0]}")/stack-sources.sh"
READ_PIN="$(dirname "${BASH_SOURCE[0]}")/read-pin.sh"
NM_BASE="$(bash "$READ_PIN" network-manager --base-version)"
WPA_BASE="$(bash "$READ_PIN" wpa --base-version)"
case "$NM_VER" in "${NM_BASE}+ceralive"*) ok "network-manager $NM_STOCK_VER -> $NM_VER" ;; *) bad "network-manager is $NM_VER, expected ${NM_BASE}+ceralive*" ;; esac
case "$WPA_VER" in "${WPA_BASE}+ceralive"*) ok "wpasupplicant $WPA_STOCK_VER -> $WPA_VER" ;; *) bad "wpasupplicant is $WPA_VER, expected ${WPA_BASE}+ceralive*" ;; esac

# ---- ASSERTION 6: wpa_supplicant runs its D-Bus control interface ---------------------------
echo
echo "==== wpa_supplicant (D-Bus control interface) ===="
WPA_UPSTREAM="$(bash "$READ_PIN" wpa upstream_tag)"   # hostap_2_10
WPA_UPSTREAM="${WPA_UPSTREAM#hostap_}"; WPA_UPSTREAM="${WPA_UPSTREAM//_/.}"
WPA_V="$(wpa_supplicant -v 2>&1 | head -1)"
echo "    $WPA_V  (expecting pinned upstream $WPA_UPSTREAM)"
case "$WPA_V" in *"v${WPA_UPSTREAM}"*) ok "wpa_supplicant reports v$WPA_UPSTREAM" ;; *) bad "wpa_supplicant version is not $WPA_UPSTREAM" ;; esac
/usr/sbin/wpa_supplicant -u -s -O DIR=/run/wpa_supplicant,GROUP=netdev >/tmp/wpa-daemon.log 2>&1 &
WPA_PID=$!
if WPA_OWNER="$(wait_for_bus_owner fi.w1.wpa_supplicant1 "$WPA_PID" 30)"; then
	ok "wpa_supplicant owns fi.w1.wpa_supplicant1 (pid $WPA_PID)"
else
	tail -40 "/tmp/wpa-daemon.log" | sed 's/^/    /'
	bad "fi.w1.wpa_supplicant1 was never owned by the launched wpa_supplicant (pid $WPA_PID)"
fi
if [ -n "$WPA_OWNER" ]; then
	INTRO="$(busctl --system introspect "$WPA_OWNER" /fi/w1/wpa_supplicant1 2>/tmp/wpa-introspect.err || true)"
	if echo "$INTRO" | grep -q 'fi.w1.wpa_supplicant1'; then ok "/fi/w1/wpa_supplicant1 exports fi.w1.wpa_supplicant1"; else sed 's/^/    /' /tmp/wpa-introspect.err; bad "wpa_supplicant root interface not found"; fi
fi

# ---- ASSERTION 7: NetworkManager starts and reports the pinned version ---------------------
echo
echo "==== NetworkManager daemon ===="
NM_TAG="$(bash "$READ_PIN" network-manager upstream_tag)"
NMCLI_V="$(nmcli --version 2>&1 | head -1)"
echo "    $NMCLI_V  (expecting pinned upstream $NM_TAG)"
echo "$NMCLI_V" | grep -qE "(^|[^0-9.])${NM_TAG//./\\.}([^0-9]|\$)" && ok "nmcli reports $NM_TAG" || bad "nmcli version is not $NM_TAG"
mkdir -p /run/NetworkManager /var/lib/NetworkManager
/usr/sbin/NetworkManager --no-daemon --log-level=INFO >/tmp/nm-daemon.log 2>&1 &
NM_PID=$!
if NM_OWNER="$(wait_for_bus_owner org.freedesktop.NetworkManager "$NM_PID" 40)"; then
	ok "NetworkManager owns org.freedesktop.NetworkManager (pid $NM_PID)"
else
	tail -40 "/tmp/nm-daemon.log" | sed 's/^/    /'
	bad "org.freedesktop.NetworkManager was never owned by the launched NetworkManager (pid $NM_PID)"
fi
if [ -n "$NM_OWNER" ]; then
	NM_RUN_V="$(busctl --system get-property "$NM_OWNER" /org/freedesktop/NetworkManager org.freedesktop.NetworkManager Version 2>/dev/null || true)"
	echo "    D-Bus Version property: $NM_RUN_V"
	case "$NM_RUN_V" in *"\"${NM_TAG}"*) ok "running NetworkManager reports $NM_TAG over D-Bus" ;; *) bad "running NetworkManager Version is '$NM_RUN_V', expected $NM_TAG" ;; esac
fi

# ---- teardown ----------------------------------------------------------------------------
kill "$MM_PID" 2>/dev/null || true
kill "${NM_PID:-}" 2>/dev/null || true
kill "${WPA_PID:-}" 2>/dev/null || true

echo
if [ "$fail" -eq 0 ]; then
	echo "IN-CONTAINER DAEMON SMOKE PASS [$ARCH]  (NetworkManager $NM_VER, wpasupplicant $WPA_VER)"
else
	echo "IN-CONTAINER DAEMON SMOKE FAIL [$ARCH]" >&2
	exit 1
fi
