# POLICY — modem-stack

Binding engineering policy for this repository. Changes to this file are architecture
decisions and require review.

## 1. No-fork gate (packaging)

`packaging/` produces **trixie rebuilds** of ModemManager, libmbim, libqmi, and
libqrtr-glib — trixie being the suite the device image runs. It is a **repackaging** effort,
**not a source fork**.

- **The first packaging release carries ZERO quilt patches.** Every source is rebuilt
  from its pinned, provenance-verified upstream release and its pinned Debian packaging
  tag, unmodified. `debian/patches/` is empty (or absent) for all four sources at the
  first release.
- **Adding a quilt patch later is an architecture gate.** A patch may only be introduced
  through an explicit architecture decision that records, in the PR:
  1. **Rationale** — the exact defect or gap the patch closes, and why a rebuild alone
     cannot.
  2. **Upstream MR** — a link to the merge request filed against the relevant upstream
     project (ModemManager / libmbim / libqmi / libqrtr-glib on freedesktop GitLab, or
     the Debian package on salsa). Carrying a patch downstream without having offered it
     upstream is not permitted.
  3. **Review** — sign-off from a second maintainer on this file's terms.
- Until all three exist, the patch does not land. A rebuild that needs a patch to build
  at all is a STOP-and-surface event, not a silent local fix.

**Narrow approved exception — FM350-GL, 2026-08-22.** The CeraLive project owner reviewed
[`ADR-FM350-RNDIS-BEARER.md`](docs/adr/ADR-FM350-RNDIS-BEARER.md) as the second maintainer and
approved its exact three-patch BELABOX-derived ModemManager 1.24.2 carry while the upstream
merge-request draft remains unfiled. Requirement 2 above is therefore still honestly
**not met**; the dated owner decision is an explicit exception for this series, not a claim
that an MR exists and not a general waiver of the upstream-first gate. Every patch must retain
the BELABOX author, originating commit SHA(s), rationale, and `Forwarded: no` status. The
series is hardware-verified on the carrier-mediated USB topology and must be retired when
upstream ships equivalent support.

**Fork release-line waiver, registration parser, 2026-11-25.** The openstreambox release line
(`osb/release/*`) also carries `0004-modem-helpers-accept-two-digit-act-in-creg.patch`: the
generic `+CREG`/`+CGREG`/`+CEREG` patterns accept the two-digit AcT values 10 to 13, without
which a modem that registers on 5G SA after ModemManager's registration attempt (the FM350-GL)
stays at `searching`. It is a second, separate waiver of §1, held by the openstreambox fork and
limited to its release line; it is not part of the CeraLive owner exception above, and `main`
does not carry it. Against §1: requirement 1 is the rationale in the ADR, section 2.4;
requirement 2 is **not met** (not offered upstream yet; the patch records `Forwarded: no`);
requirement 3 is an independent review of the change, with the fork owner's merge into the
release line as the sign-off. Until that merge the patch is not carried. It is retired when
upstream ModemManager accepts two-digit AcT values in these patterns.

**Fork release-line waiver, attach-context radio cycle, 2026-11-30.** The openstreambox
release line also carries `0005-fm350gl-cycle-the-radio-after-cme-5847-on-the-attach-context.patch`.
When the FM350-GL refuses activation of its attach context with `+CME ERROR: 5847`, the
plugin cycles the radio once (`+CFUN=4`, `+CFUN=1`), within the bounds in the ADR. Without
the patch, such a modem stays registered without data until it restarts. It is a third,
separate waiver of §1, held by the openstreambox fork and limited to its release line, on
the same terms as the `0004` waiver. Requirement 1 is the rationale in the ADR, section 2.5.
Requirement 2 is **not met** (not offered upstream yet; the patch records `Forwarded: no`).
Requirement 3 is an independent review, with the fork owner's merge into the release line
as the sign-off. It is retired when upstream ModemManager or the module firmware handles
the refusal.

**Fork release-line waiver, Wi-Fi BSSID reapply, 2026-12-01.** The openstreambox release line
also rebuilds two Debian sources outside the ModemManager stack, `network-manager` and `wpa`,
each at trixie's own revision with a quilt series in `packaging/<source>/debian/patches/`.
Their versions are `<trixie version>+ceralive.N`, so they replace the stock packages as a
plain upgrade (`docs/VERSIONING.md`). The network-manager series lets a reapply of
`802-11-wireless.bssid` move an activated station to the chosen BSS; the wpa series makes a
bssid write on a network cancel the connection work already queued for it. Backports record
their upstream commit. It is a fourth, separate
waiver of §1, held by the openstreambox fork and limited to its release line, on the same
terms as the `0004` and `0005` waivers. Requirement 1: a live Wi-Fi station cannot be moved
to a chosen BSS through NetworkManager's Reapply, and a bssid write does not cancel queued
connection work in wpa_supplicant, so a rebuild without the series cannot do it.
Requirement 2 is **not met**: the series are prepared for upstream (NetworkManager on
freedesktop GitLab, hostap on its mailing list) and not yet offered; each such patch records
`Forwarded: no`. Requirement 3 is an independent review, with the fork owner's merge into
the release line as the sign-off. Patches used only by test builds live in
`packaging/<source>/test-patches/`, are applied only under `TEST_BUILD=1`, and produce
`~osbtest` versions that every release script refuses (`packaging/README.md`, "Test builds").
The waiver is retired when upstream NetworkManager and wpa_supplicant ship equivalent
behaviour, at which point the sources return to stock or are dropped from the release line.
Rebuild a newer Debian security revision within 72 hours of its publication. The freshness
watch checks the trixie suites daily to leave time for pin verification, review and rebuild.

**Fork release-line waiver, Wi-Fi rejoin, 2026-12-24.** The network-manager series also carries
`0005-policy-keep-retrying-a-wifi-network-that-was-joined-before.patch` and the backport
`0006-libnm-core-let-a-wpa-psk-profile-match-a-wpa3-only-access-point.patch` (upstream 1.58.2).
It is a fifth, separate waiver of §1, held by the openstreambox fork and limited to its release
line, on the same terms as the Wi-Fi BSSID waiver. Requirement 1: without a secret agent,
NetworkManager takes one broken handshake for a missing password and never joins that network
again on its own, and it never joins a WPA3-only network again on its own when the profile says
`wpa-psk`; a rebuild without the patches cannot change either. The first patch counts the failure
as an ordinary autoconnect try when the profile connected before and still has its password;
802.1X accounts, SIM PINs and passwords that never worked stay blocked. Requirement 2 is
**not met** for `0005` (not offered upstream yet; the patch records `Forwarded: no`) and does not
apply to `0006`. Requirement 3 is an independent review, with the fork owner's merge into the
release line as the sign-off. `0005` is retired when upstream NetworkManager stops blocking such
a profile, `0006` with the first pinned NetworkManager that contains it.

## 2. Upstream-contribution-first

For anything that is genuinely a modem-support improvement — udev rules, ModemManager
plugins, device quirks, port-type hints — **the contribution goes upstream first**, except
for the dated FM350-GL owner exception and the openstreambox release-line waivers for patches
`0004` and `0005` and for the network-manager and wpa series, all recorded in §1.

- New device support, mode-switch quirks, and plugin changes are proposed to upstream
  ModemManager / the Debian packaging, not accreted as local carry.
- This repository's role is to **pin and rebuild** known-good upstream releases and to
  **package** them for the bench, not to become a divergent downstream distribution.
- If upstream declines or is slow, the decision to carry anything locally re-enters the
  no-fork gate in §1 (rationale + filed MR + review).

## 3. Why

ModemManager's value is its enormous, well-maintained device database and its plugin
ecosystem. Every downstream patch we carry is a merge liability against that database and
a step away from `apt`-clean rebuilds. Keeping the patch surface zero by default and narrowly
attributed, reviewed, tested, and retired when an exception is unavoidable is what lets the
bench track current ModemManager (1.24 and beyond) without inheriting a fork's maintenance
debt.

## 4. Scope boundary (Phase A → Phase B, version-gated at v1.0.0)

Sections 1–3 (no-fork gate, upstream-contribution-first) bind this repository permanently
and are unaffected by phase.

**Through the `0.x` line — including this repository's releases up to and including
`v0.2.0` — this repository was Phase A only:** standalone iteration, bench installs from
CI artifacts, no product wiring. That scope did not authorize any change to CeraUI, the
device image, or the apt distribution.

**Phase B adoption is authorized starting at the `v1.0.0` release tag, not before.** From
that tag forward, this repository's artifacts — `@ceralive/modem-control` and the packaged
ModemManager-stack `.deb`s — may be integrated into CeraUI, the device image, and the apt
distribution. `v1.0.0` is the version gate, not an integration itself: it marks the control
library's public API and the packaging contract stable enough to build on. Each downstream
integration (CeraUI adopting the npm package, `image-building-pipeline` installing the
`.deb`s, `apt-worker` serving them) remains its own explicit, reviewed change in the
receiving repository — this section lifts the standing prohibition, it does not pre-approve
any specific integration PR.
