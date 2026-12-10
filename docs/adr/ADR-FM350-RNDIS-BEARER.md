# ADR — FM350-GL RNDIS bearer gap, and the decision to forward-port the BELABOX plugin

**Status:** ACCEPTED FOR A PINNED DOWNSTREAM CARRY; USB-CARRIER BEARER VALIDATED. The project
owner approved the three-patch ModemManager 1.24.2 forward-port on 2026-08-22. A corrected
forward-port established an RNDIS bearer and carried HTTPS traffic on the carrier-mounted unit
on 2026-08-23. This validates that topology and firmware; it is not a PCIe support claim.
**Date:** 2026-08-22
**Deciders:** modem-stack maintainers; CeraLive project owner as second maintainer (approved
2026-08-22; see §7).
**Supersedes:** nothing. **Amends:** [`docs/FM350-DECISION.md`](../FM350-DECISION.md) by adding
the bearer-layer analysis that record deliberately left open.

---

## 1. What this ADR is for

[`POLICY.md`](../../POLICY.md) §1 requires an exact defect rationale, a statement of why a
rebuild cannot close it, a filed upstream merge request, and second-maintainer sign-off before
carrying a quilt patch. This document is the architecture record for exactly one series: the
seven BELABOX `fm350gl` commits that add and repair a Fibocom FM350-GL plugin.

The project owner's dated review in §7 satisfies the second-maintainer requirement and
explicitly approves proceeding with plan todo 16. The upstream merge request is still drafted
but not filed, and §7 continues to state that honestly: no MR URL exists. The owner approved
the local carry despite that open filing action; this record does not relabel requirement (c)
as met or invent an upstream outcome.

---

## 2. The defect, measured on the board

The bench Fibocom FM350-GL registers on the network and attaches to the packet service, and
then cannot open a data session. Every bearer attempt fails identically:

```
MM: [modem10] simple connect state (6/10): register
MM: [modem10] simple connect state (7/10): wait to get packet service state attached
MM: [modem10] simple connect state (8/10): bearer
MM: [modem10] simple connect state (9/10): connect
MM: [modem10/bearer7] connection attempt #1 failed: 0,NONE
NM: modem-broadband[ttyUSB12]: failed to connect modem: Operation not supported: 0,NONE

mmcli -b 7 -> connection error name: org.freedesktop.ModemManager1.Error.MobileEquipment.NotSupported
              apn: internet.movistar.com.co · ip type: ipv4
```

Everything upstream of the dial is healthy. `+CEREG: 0,1` confirms EPS registration,
`+COPS: 0,0,"Movistar",7` confirms E-UTRAN, MM reports `registered · home · packet service
attached · signal 60%`, and the APN resolved correctly. The RNDIS network interface
`enx000011121314` comes up `UP,LOWER_UP` with an IPv6 link-local address and **no IPv4**.

Board: `ceralive2`, RK3588, kernel `7.1.7-ceralive-rk3588`, packaged ModemManager
`1.24.2-2~ceralive0.2.0`.

Evidence:
[`session-amendment-fm350-no-connection.md`](#8-evidence-index) §3, and the modes/state dump
`test-results/modem-phase-b/65/mmcli-dump.txt:64-66`, which is where the coarse
`allowed: 2g, 3g, 4g, 5g; preferred: none` capability line lives.

### 2.1 Why the dial fails — the mechanism, not the symptom

The device enumerates over USB as `0e8d:7127`: ten interfaces, `rndis_host` ×2 plus `option`
×7 plus one unbound ADB interface, `bNumConfigurations = 1`. There is **no MBIM function and
no QMI function**, so ModemManager finds no `cdc_mbim` or `qmi_wwan` port, matches no vendor
plugin's id table, and falls back to `plugin: generic`.

The generic broadband bearer's `dial_3gpp` in ModemManager 1.24.2 builds exactly one command
(`src/mm-broadband-bearer.c:565`):

```c
    command = g_strdup_printf ("ATD*99***%d#", cid);
```

That is a PPP-over-serial dial. The FM350-GL in an RNDIS composition does not implement it —
its data plane is the RNDIS network interface, and the context is brought up with
`+CGACT=1,<cid>` while addressing and DNS are read back with `+CGCONTRDP` / `+CGPADDR`. The
modem answers the `ATD` with a bare `0,NONE`, which MM surfaces as
`MobileEquipment.NotSupported`.

So the failure is not a misconfiguration, a SIM problem, an APN problem, or a NetworkManager
problem. ModemManager is dialing a modem over a mechanism that modem does not have, because
nothing in the shipped source tree knows this device.

### 2.2 Follow-up: the forward-port's first-enable regression

The first hardware build of the forward-port failed before the bearer path: ModemManager's
generic first-enable hook sent `ATZ`, and firmware `81600.0000.00.19.17.10` returned
`+CME ERROR: 59`. Port assignment was tested first and ruled out. In mode 41, ttyUSB12 on USB
interface 6 was the only option port that answered `AT`, `ATI`, `AT+CGMM`, and `AT+CGMR`; the
other six tty ports were silent or echo-only. Stock v0.2.0 also failed a fresh enable on the
same tty with the same error, so neither the `fm350gl` plugin flags nor its udev primary-port
row created the failure.

The missing behavior was in BELABOX's original modem subclass: its
`enabling_modem_init` class override sends `Z0` (wire command `ATZ0`) instead of the core's
`Z` (`ATZ`). The CeraLive re-implementation had omitted that override. A direct same-port
toggle confirmed causality: `ATZ` returned CME 59 after both 2 seconds and 32 seconds, while
`ATZ0` returned `OK`. Restoring the override made the first enable succeed; registration moved
to `home`, packet service to `attached`, and the plugin activated context 0 with `+CGACT`.

### 2.3 Follow-up: the forward-port's `+CGCONTRDP` regression (2026-11-23)

On T-Mobile US (firmware `81600.0000.00.29.18.01`, mode 41) every connection failed. The first
attempt activated context 0 and read its address with `+CGPADDR`, then failed with
"Couldn't match +CGCONTRDP response". The module answers with an empty bearer id and one line
per IP family, the IPv6 line in dotted decimal:

```
+CGCONTRDP: 0,,"wholesale","","","<v4 dns1>","<v4 dns2>","","",0,,1436,,,,,,,1,1,0,"1",0,65535
+CGCONTRDP: 0,,"wholesale","","","<v6 dns1>","<v6 dns2>","","",0,,1436,,,,,,,1,1,0,"1",0,65535
```

The forward-port had switched to the generic `mm_3gpp_parse_cgcontrdp_response`, whose pattern
requires a number in the bearer id field; BELABOX's original bearer split the line on commas
and tolerated it. Context 0 is the attach bearer and ModemManager does not deactivate it, so
every later attempt rewrote its PDP type and sent `+CGACT=1,0` again, which the module refused
with `+CME ERROR: 5847`. Deactivating context 0 is not an option: ModemManager skips the
initial EPS bearer, and an earlier manual `+CGACT=0,1` on this module was refused with
`+CME ERROR: 4106`.

The carried `fm350gl` bearer now parses `+CGCONTRDP` itself: lines are matched by cid,
classified by the family of their first address, quoted fields may hold commas (`"1,7"`
on Verizon), and the older layout with the subnet mask in a field of its own is recognised when
that field is a contiguous non-zero mask. IPv4 DNS comes from the IPv4 line, IPv6 DNS from the
IPv6 line, and the MTU field is applied when present. A malformed line is skipped, so it can't
hide a good line for the other family. An answer without a usable line only logs a warning,
because `+CGPADDR` already supplied the address: the IPv4 configuration falls back to a /32 with
the address as gateway and no DNS. An error answer, cancellation or timeout still fails the
connection, as before. This restores what BELABOX's bearer did; with it the first attempt
succeeds, so the 5847 retry loop doesn't start.

Not changed: a later `+CGACT=1,0` on the still-active attach bearer may still be refused with
5847, for example on a reconnect after a disconnect that couldn't deactivate it. Whether that
happens with an unchanged profile is untested; it needs a hardware check before any handling is
added, and reusing an active context safely needs more than the module reports (`+CGACT?` shows
the cid active, not which APN session it carries).

The change is folded into patch 0001, so the series stays at three patches. Unit tests cover the
T-Mobile and Verizon answers as captured (documentation-range addresses), the older subnet
layout including a short mask, a bare address followed by a gateway, and a malformed line next
to a good one. Hardware confirmation on T-Mobile is pending.

### 2.4 Follow-up: registration on 5G SA is missed after a replug (2026-11-25)

After a replug on T-Mobile US 5G SA (n41, firmware `81600.0000.00.29.18.01`) the module
registered (`AT+CEREG?` read `2,1,…,11`, `+COPS` AcT 11), but ModemManager reported
`searching` for four minutes and sent no registration query in a 50 s debug capture. One
`mmcli -m <n> --3gpp-register-home` made it read the registration, and the bearer connected
16 s later.

The cause is in the generic layer, not in the `fm350gl` plugin, which overrides no 3GPP
registration step. The parser defect is confirmed from source and recorded answers; how it
played out in the field is inferred, because the capture holds no URC from the module:

- The firmware reports 5GS registration through the legacy `+CREG`, `+CGREG` and `+CEREG`
  with AcT 11 (NR connected to a 5GCN). Recorded answers, with synthetic TAC and cell id:
  `+CREG: 2,1,"1F00","12345A00B",11`, `+CGREG: 2,1,"1F00","12345A00B",11,"FF"`,
  `+CEREG: 2,1,"1F00","12345A00B",11`. While searching it answers
  `+CEREG: 2,2,"FFFF","0FFFFFFF",0`.
- In `src/mm-modem-helpers.c` (`creg_regex[]`, entries 5, 6, 7, 9, 10 and 11) every pattern
  that captures an AcT field accepts one digit only. So the searching answers (AcT 0) parse and
  the registered ones (AcT 11) match nothing, URCs included. The only registered line that
  parses is the solicited `+CGREG` with its trailing RAC, which falls through to the six-field
  pattern 8; that is why any fresh poll (the nudge, or another one-shot check such as enabling
  3GPP location) reads the modem as registered. The AcT-to-access-technology mapping already
  handles 10 to 13. Upstream main has the same one-digit AcT in these patterns.
- `+C5GREG` is not used for this module: 1.24.2's generic code enables only `+CREG`, `+CGREG`
  and `+CEREG` reports, and since the module lists no 5G mode in `AT+WS46=?`
  (`12,22,25,28,29,30,31`) it gets no 5GNR capability, so 5GS registration is never polled
  either. That is harmless here because the firmware mirrors the registration into the legacy
  reports.
- `src/mm-iface-modem-3gpp.c` starts periodic registration checks only when setting up or
  enabling unsolicited registration reports fails. They succeed on this module. Without them,
  the registration is read again only by event-driven checks: a registration attempt (every
  3 s, bounded, 60 s for a register request) or a one-shot check such as enabling 3GPP
  location. Nothing schedules one while the modem sits at `searching`, so once the attempt
  has ended the dropped URCs are the only signal, and a module that registers after that
  stays at `searching` until something triggers a check.

Patch `0004` accepts AcT 10 to 13, unpadded, in those six fields, and only where the line
has no competing reading: the AT port tries URC patterns in reverse order (handlers are
prepended) and responses in forward order, so a padded `<stat>`, a padded or two-digit cell id
or an unquoted RAC could otherwise pass for an AcT. In patterns 5, 9 and 10 the field after
`<stat>` must not be a (padded) digit; in pattern 7 the `<ci>` must not be a value 0 to 13. It also reads the `+CREG`/`+CGREG` `<lac>` as a TAC on NR,
so the three reports agree on the location. Tests in `src/tests/test-modem-helpers.c` cover the
module's layouts solicited and unsolicited, AcT 10 and 13, the radio-on sequence
(`2,4` → `2,2` → `2,1,…,11`), a searching-then-URC sequence (a plausible model of the field
event, built from the recorded answers in their 27.007 unsolicited form) and five layouts a
looser pattern misreads, each in both orders. Over the strings in the 1.24.2 tests plus a
generated set of about 52,000 `+CREG`/`+CGREG`/`+CEREG` lines (padded and unpadded fields, 4- to
6-field layouts), each parsed as response and as URC in both orders, no line that parsed
before changes its result, the set of order-dependent lines is the same as before, and every
newly parsed line carries an unpadded 10 to 13. There is
no hardware confirmation yet. Until a build with `0004` runs on a box, the field fallback stays
the `--3gpp-register-home` nudge above.

### 2.5 Follow-up: activation of the attach context refused with CME 5847 (2026-11-30)

On some starts the module registers and attaches, but every `+CGACT=1,0` the bearer sends
is refused with `+CME ERROR: 5847` (ModemManager logs "Unknown mobile equipment error:
5847"). Nothing in ModemManager or NetworkManager breaks the loop: the state lasts for
minutes, or until the module restarts. Bench measurements on one unit (firmware
`81600.0000.00.29.22.19`, USB mode 41, plugin with patches `0001`–`0004`):

- **After a USB re-enumeration without a module restart** (a hub port cycle), 4 of 4
  starts got stuck. The module keeps the attach context of its previous session, and the
  bearer re-activates it on cid 0. `+CGATT=0`/`+CGATT=1` didn't clear it (1 of 1), nor did
  a ModemManager disconnect and reconnect.
- **On one network the attach landed on the IMS APN** after every module start (11 of 11
  that day; `+CGCONTRDP: 0,…,"ims.mnc…"`), most likely because the attach went out with an
  empty or stale APN in cid 0, and every activation of cid 0 for the internet APN was
  refused. The same unit on two other networks connected by itself after 55 of 56 and 28 of
  28 module starts (the one miss was an unrelated module self-reset).
- **A radio off/on clears both:** `+CFUN=4` followed by `+CFUN=1` on the module's AT port,
  with ModemManager running. In a strict trial (fresh start, 5847 confirmed, then the cycle)
  it cleared 3 of 3 re-enumeration cases, with data about 50 s after the cycle. In the IMS
  case it cleared 9 of 9 (one connect attempt first, so the attempt defines cid 0 with
  the profile's APN, then the cycle; the attach then moved to the internet APN). A later
  session on the IMS network needed the cycle after 3 of 4 starts. The FCC unlock state
  survives the cycle (`AT+GTFCCEFFSTATUS?` stays `2,1`). A module restart (`+CFUN=15`)
  doesn't help in the IMS case, because the next attach is the same.
- **What the stuck state looks like, read with the modem inhibited:** `+CGDCONT: 0,"IP","<internet
  APN>"` (the failed attempt wrote it), but `+CGCONTRDP=0` still reports the IMS APN for the
  live context, and `+CGACT?` lists nothing. ModemManager had read cid 0 with an empty APN when
  the module started. `+CGACT=0,0` is refused (`+CME ERROR: 54015`), so the attach context
  can't be released host-side, and an inhibit with a re-probe doesn't clear it either. On one
  start these three were tried in that order, and only the radio cycle cleared it; the modem
  was connected 6 s later.

What 5847 means isn't documented. The reading that fits every case: the module won't
activate its attach context for the host while that context is held from an attach the
host didn't set up (a stale host session, or an attach made with a different APN). A
re-attach with the context as the failed attempt left it defined removes the conflict.

Why the plugin does it, and how:

- At `0005`, ModemManager's own operations couldn't cycle the radio on this plugin.
  The plugin had no `modem_power_down` hook. `mmcli --disable`/`--enable` skipped
  `+CFUN=4` (`0006` adds one case, below), and an initial EPS bearer update from ON
  stopped at its power-down step. On the bench a
  disable/enable cleared the state once, right after the profile's APN had been changed, and
  didn't on two other starts; a power-state low/on was refused (low) and didn't help. A
  host-side tool would have to inhibit the modem to reach the AT port, which drops and
  re-probes it, and that comes close to the re-enumeration that causes the state.
- The radio can't go off during the failing attempt: when registration drops while a
  bearer is connecting, ModemManager force-disconnects it. So the attempt fails as before
  (the caller sees the same 5847), and 2 s later the modem takes its operation lock and
  sends `+CFUN=4`, then `+CFUN=1`; `+CFUN?` must then read 1. Both are raw commands:
  ModemManager's power-up for this plugin is the same plain `+CFUN=1`, but it trusts its
  cached "on" when its own state read fails, and the raw radio-off never changed that
  cache. The next connection attempt then
  meets a fresh attach.
- Bounds: only for a refusal of the modem's attach (initial EPS) context; never while a
  bearer of the modem is connected, and not while one is still connecting (it waits up to
  20 s, also when it finds one only once the lock is held, then gives up until the next
  refusal); only on a modem that is enabled, valid and registered (a disable resets the
  registration, so a cycle still queued then does nothing); one
  cycle at a time; at most two cycles, 600 s apart, between successful activations. The
  count starts again with each new modem object (a module start or a re-enumeration).
- Ordering: the operation lock makes enable, disable, inhibition and removal wait for the
  cycle or abort it while it is queued, and the state is checked again once the lock is
  held. A successful activation before the radio goes off cancels the cycle. Connection
  attempts don't take the lock; one that starts during the cycle is cut off by the
  registration loss, as it would be by any radio change.
- Turning the radio back on: `+CFUN=1` is sent even if `+CFUN=4` failed, and is tried twice,
  2 s apart, still inside the same locked operation, so nothing else can interleave. With
  5 s per command the lock is held for at most 27 s, so a disable queued behind it finishes
  within mmcli's default 30 s. If `+CFUN?` still doesn't read 1, the plugin publishes the
  power state it observed (low on `+CFUN: 4`, off on 0, unknown when it couldn't read it) and
  releases the lock. An enabled modem ignores Enable and refuses SetPowerState(ON), so patch
  `0006` then tries the radio-on again later (below), each try under the lock and ended by
  any disable; nothing runs outside the lock that could undo a later disable.
  On the bench `+CFUN=1` always succeeded at the first try, and the whole cycle (`+CFUN=4`,
  `+CFUN=1`, `+CFUN?`) answered within the same second in the ModemManager log, 3 of 3,
  well inside the 5 s per command. There is no re-probe, which could race an inhibition.
  Everything stops once the modem is being removed (its cancellable) or disposed, and the
  lock is always released. Each step is logged at message level.
- FCC lock: the radio-on is a plain `+CFUN=1`, as ModemManager's own power-up is for this
  plugin; the FCC unlock path isn't involved. On the bench unit the unlock state survived the
  cycle. The units this targets run with the FCC lock mode off (`AT+GTFCCLOCKMODE?` reads 0);
  on a unit with the lock active and unlocked per start, the cycle relies on that measured
  retention.
- Known limit: a user's `mmcli --disable` queued behind the cycle waits for it (at most
  27 s, more if a network scan already holds the AT port), so mmcli's own 30 s client
  timeout can expire first. ModemManager still completes the disable. A scan alone has the
  same effect today.
- A modem in this state has no connected bearer, so the cycle drops no traffic.

Tests in `src/plugins/fm350gl/tests/` cover recognising the refusal from a module reply
(through ModemManager's serial parser, against neighbouring codes, a named code and other
error domains) and the decision: attach context only, never with a connected bearer, one
at a time, the cooldown (including a clock that went backwards) and the cap.
`test-fm350-patch-contract.sh` guards the series entry, the bearer hook, the bounds and
that the cycle is `+CFUN=4`/`+CFUN=1`, never a module restart.

Not measured yet: a build with this patch on hardware; firmware `29.18.01`; refusals on US
networks with a correct APN, where 5847 has also been seen.

**When the radio stays off (patch `0006`, 2026-12-01).** With `0005` alone, two failed
`+CFUN=1` after the cycle leave the modem enabled with the radio off, and nothing in
ModemManager leaves that state: Enable on an enabled modem returns success without a command
(`mm-broadband-modem.c`, enable on `ENABLED`), and SetPowerState(ON) is refused outside the
disabled and failed states (`mm-iface-modem.c`).

The plugin therefore tries the radio-on again later, while the modem stays enabled:

- After the second failed try it publishes the observed power state and releases the lock as
  before, so the 27 s bound and the operations queued behind the cycle are unchanged.
- 30 s, 2 min and 10 min after each failure it takes the lock again (default priority),
  reads `+CFUN?` (a radio that already reads on needs nothing more, for example when the
  cycle's own `+CFUN=1` took effect after its timeout), sends one `+CFUN=1` and checks
  `+CFUN?`; each try is at most 15 s of command time under the lock. On 1 it publishes on and
  stops. At most three tries between successful activations; a successful
  activation meanwhile ends them, also one that lands while a try holds the lock (that
  try then schedules no further one).
- Before each try it checks that the modem is valid, at least enabled, not being removed, and
  not disabled since the cycle. The last is tracked by the plugin's `disable` class method,
  because a failed `Bearer.Connect` on a disabled modem lifts its state to enabled without an
  enable (the subsystem-state floor), and a try must not undo that disable. The same method
  drops a try that is still waiting, so it can't hold back a new cycle after the next
  enable. A low-power request disables the modem through the same method.
- A try drops nothing: no bearer can be connected while the radio is off, and `+CFUN=1` on a
  radio that is already on changes nothing.
- After the last try the modem stays enabled without radio until a disable and enable or a
  module restart, the end state of `0005`.
- A failed later `+CFUN=1` may still take effect, so the try reads back `+CFUN?` under the
  same lock. If the first read returned 4, a confirmed or ambiguous radio-on result leaves
  a restore mark. A confirmed registration during the try, including during the pre-read,
  rules out the mark even if registration is subsequently lost. Successful activation
  also rules it out. A registration, activation or new cycle clears an existing mark.
- Before that `+CFUN=1`, a try that read `+CFUN: 4` publishes the CS, PS, EPS and 5GS
  registration as unknown, the state the module reports with the radio low. The module
  answers `+CFUN=4` with a `+CREG: 4` report only, with no `+CGREG` or `+CEREG`, so
  ModemManager's consolidated registration otherwise stays `home` from before the cycle. A
  registration after the radio-on then changes nothing, no notification clears the mark, and
  the disable reads the stale `home` and skips the restore. The bench found this (below).
  Publishing unknown has the core's usual effects of losing registration: the modem moves
  from registered to enabled, operator and location are cleared, packet service reads
  detached, and a bearer still connecting is cancelled with an unregistered reason instead
  of its own error. With the radio confirmed low that attempt could not succeed anyway.
- ModemManager publishes a new `home` only after it has reloaded the operator code and
  name. A disable in the moment between the module's registration report and that reload
  still sees the try's mark and restores low on a module that did register. The modem then
  ends disabled at low power, which is what the disable asked for, and the next enable
  powers the radio up. The per-domain states are private to the core, so the plugin can't
  see that registration any earlier.
- A disable while that mark is set restores low with `+CFUN=4` and publishes the readback,
  or unknown if it fails. The disable always completes through the parent implementation.
  When the restore succeeds, NetworkManager's WWAN-off (disable, then low power) can read
  `+CFUN: 4` and succeed. After registration, a disable leaves the radio as it is.
- Each try counts once it runs, so a disable that drops a waiting try doesn't use it up.
- Known limit through `0006`: the plugin has no power-down, so SetPowerState(LOW) is refused
  while the radio is on, and WWAN-off leaves the radio of an FM350 on, as it does today on
  every FM350 whose radio is on. A direct low-power request (without a disable before it)
  right after a try is refused the same way. A power-down was tried in this change and
  taken out again: real low power also reaches the initial EPS bearer setter
  and ModemManager's unverified power-up, where one failed `+CFUN?` or `+CFUN=1` can leave a
  working modem enabled with the radio off. That needs its own change, with a verified
  power-up and a bench proof.

Patch `0007` handles the host's disable-then-LOW sequence. On a disabled FM350 it
sends `+CFUN=4` and checks for `+CFUN: 4`. Power-up sends `+CFUN=1` and checks for
`+CFUN: 1`, with at most two attempts. If neither confirms ON, enable returns the
error and the modem stays disabled so the next enable can retry. A failed read
cannot fall back to the cached power state, and an unverified write clears it.
The initial EPS bearer setter can update settings at verified LOW. A modem that
is enabled or in OFF can't make a temporary transition to LOW. The plugin checks
the modem state immediately before dispatch, since a bearer can connect during
the wait between power updates. A direct D-Bus LOW request while enabled can
still trigger the core's automatic disable even when LOW is refused. The existing
attach-context recovery keeps its own radio cycle and operation lock.

Two alternatives were tried in the harness below and rejected. A managed disable alone
(`mm_base_modem_disable` on the held lock) lets the next enable power the radio up, but only
if something enables the modem again: NetworkManager's Simple.Connect does for a profile
with autoconnect, a host that dials only registered modems never does. A managed disable and
enable recovers without the host, but shows the modem as disabled for a few seconds;
NetworkManager skips a radio-off request (WWAN off) while the modem is disabling or disabled
and doesn't send it again, so the enable would power the radio up against it. The enable
would also have sent the same `+CFUN=1`.

Evidence without hardware: the real 1.24.2 daemon with `0001`-`0006`, the fm350gl modem
class created through ModemManager's test profile on a simulated AT port with fault
injection, driven with `mmcli`. The harness lets a virtual port be a net port (the FM350
bearer needs one); that change stays in the harness. Each run: enable, a connection refused
with `+CME ERROR: 5847` on cid 0, the cycle with both `+CFUN=1` failing, then:

| Run | Fault or action | Result |
|---|---|---|
| `0005` alone | none | Enabled, unregistered, power state unknown. A user Enable returns success in 3 ms with no command; the next connection fails. |
| later try 1 | none | 30 s later `+CFUN=1`, `+CFUN?` 1; registered; the next connection succeeds. |
| later try 2 | try 1 fails too | 120 s after that `+CFUN=1` works; connected. |
| slow module | both cycle tries time out | Cycle lock held 12 s; later try 1 recovers. |
| all tries fail | every `+CFUN=1` answers ERROR | Tries at 30 s, 2 min and 10 min; then enabled, power state unknown (the failed command left nothing to read); nothing more. |
| host disable | `mmcli -d` 1 s after the cycle | Disabled; the waiting try is dropped at once; no `+CFUN=1` afterwards. |
| disable, then enable | `mmcli -e` 35 s later | The user's enable powers the radio up; connected. |
| disable, then `Bearer.Connect` | direct bearer connect after the disable | State floor lifts the modem to enabled; the try still stands down, no `+CFUN=1`. |
| WWAN-off during a slow try | `+CFUN=1` answers after 4 s; disable, then low power, queued behind it | The try turns the radio on; the disable puts it back to `+CFUN=4` first; low power then succeeds; disabled, power state low. |
| disable during a slow try | as above, `mmcli -d` only, `mmcli -e` 13 s later | `+CFUN=4` before the disable; the enable sends `+CFUN=1`; connected. |
| enable, then WWAN-off, during a slow try | a redundant `mmcli -e` queued first, then disable and low power | The enable returns; the disable still puts the radio back to `+CFUN=4`; low power succeeds. |
| disable after registration | `mmcli -d` 11 s after the try recovered | Plain disable, radio left on, as on any FM350. |
| late radio-on | both cycle `+CFUN=1` time out but take effect 6 s later | The try reads `+CFUN: 1` and sends nothing; a later disable is plain. |
| WWAN-off, healthy modem | no fault; disable, then low power | Disabled, low power refused, radio on: the known limit, as without this patch. |

Unit tests cover the try schedule and the `+CFUN?` to power-state mapping.
`test-fm350-patch-contract.sh` guards the series entry and order, the schedule and its
count, the lock released between tries, the check under the lock before each try, the
default lock priority, that the plugin issues no disable or enable of its own, the disable
tracking (set, reset before the unlock, read, the waiting try dropped, and the parent
disable still called), the restore to low for a disable before the module registered after
a try (the mark set only from a confirmed low and before the unlock, cleared by
registration, activation, a new cycle and the disable, the readback published, the disable
always completed), the `+CFUN?` read before each try and its use, and the end of the tries
on an activation, and the registration published as unknown before a try's radio-on from a
confirmed low. The plugin clears its own lock id before it hands the lock back, so an
operation that runs inside that handoff (a disable queued behind the cycle) sees the lock
as released and drops the waiting try at once.

**Bench, 5 December 2026.** On an FM350-GL (firmware `81600.0000.00.29.22.19`) on a
German carrier, a module-only USB unbind and bind brought an IMS attach and
`+CME ERROR: 5847` on the first dial in every run. A test-only hook withheld the cycle's
`+CFUN=1` N times. Five cases: no injection (N=0); later try 1 recovers (N=2); try 1 fails
too and try 2 recovers (N=3); a host disable right after the cycle (N=2); and a disable,
then low power, right after a later try's radio-on (N=2). With the earlier patch the first
four passed and the last passed 1 of 4: `+CFUN=4` had produced only `+CREG: 4`, the
consolidated registration still read `home`, and the disable skipped the restore. The run
that passed had a host connection attempt read the registration in that window. The
simulated AT port now answers `+CFUN=4` the same way. Against it the earlier patch fails
that case and the current one passes, as do the cases in the table above and the three
fault cases of the later write (a write that times out, a failed final `+CFUN?` read and a
failed restore read). On the board the current patch passed the last case 5 of 5 (the
registration read `unknown` at the radio-on, the disable restored `+CFUN=4`, low power
succeeded) and each other case once; a later try that recovered cleared its mark on
registration and needed no restore.

---

## 3. Upstream 1.24 does not cover this device (POLICY §1.1 — "why a rebuild cannot")

This is the load-bearing finding, and it is the answer to "just rebuild a newer
ModemManager." A newer ModemManager does not help, because upstream's FM350 support is for a
different bus, a different driver, and a different control protocol.

**Upstream FM350 support is `src/plugins/mtk/`, and it is MBIM-over-t7xx-PCIe.** It arrived in
upstream commit `11a1720daffb01f71ff4f6bd3d762cc06013ad96` — *"mtk: add FM350 specific MBIM
implementation"*, Aleksander Morgado, 2023-11-06 — released in ModemManager 1.24.0, whose
`NEWS` entry reads:

```
   ** mtk: new plugin with MBIM support for t7xx devices (eg FM350, L850, etc)
```

The device path into that code is **triple-gated**, and the bench unit fails all three gates.
From `src/plugins/mtk/mm-plugin-mtk.c` at tag `1.24.2`:

```c
    static const gchar *subsystems[] = { "wwan", "net", NULL };
    static const gchar *drivers[] = { "mtk_t7xx", NULL };
```

```c
#if defined WITH_MBIM
    if (mm_port_probe_list_has_mbim_port (probes)) {
        /* FM350 support with Fibocom-specific changes */
        if (vendor == 0x14c3 && product == 0x4d75) {
```

| Gate | Upstream requires | Bench unit is | Reached? |
|------|-------------------|---------------|----------|
| Kernel driver | `mtk_t7xx` (PCIe WWAN) | `rndis_host` + `option` (USB) | no |
| Port probe | an MBIM port present | no MBIM function in the composition | no |
| Identity | PCI `0x14c3:0x4d75` | USB `0e8d:7127` | no |

The mtk plugin declares no `MM_PLUGIN_ALLOWED_VENDOR_IDS` at all — it matches purely by PCIe
driver and subsystem, so the USB vendor id `0e8d` is not merely absent from a table, there is
no table for it to be absent from. `mtk_t7xx` is not loaded on this board and
`/sys/class/wwan/` does not exist.

**There is no `fm350gl` plugin anywhere upstream.** A directory listing of `src/plugins/` at
tag `1.24.2` and on current `main` contains no `fm350gl`; a search of upstream history finds
no commit adding one. The FM350's USB/RNDIS composition is unsupported by ModemManager today
and by every released version of it.

**Therefore a rebuild cannot close this gap.** Rebuilding 1.24.2, or 1.26 when it exists, or
`main`, produces the identical `ATD*99***1#` and the identical `0,NONE`. The missing code has
never been written upstream. That is precisely the condition POLICY §1.2.1 describes as a gap
a rebuild alone cannot close.

### 3.1 The alternatives, and why each is closed

Both non-patch escape routes were tested on hardware and both are closed.

- **Switch the composition to MBIM so an existing plugin binds — CLOSED.**
  `AT+GTUSBMODE=40` was sent on the real unit on 2026-08-19 with explicit authorization, and
  it was reverted the same session. It is accepted, non-volatile, and applied only on
  `AT+CFUN=1,1`. It works, and it does not help: mode 40 re-enumerates as `0e8d:7126` with
  eight interfaces instead of ten, and it is **still RNDIS** — no MBIM, no QMI. The delta is
  two fewer vendor COM ports and the ADB interface moving from slot 5 to slot 3. Downstream,
  mode 40 is identical: `plugin: generic`, the same `MobileEquipment.NotSupported: 0,NONE`,
  no IPv4, the same coarse mode line — plus a `NETDEV WATCHDOG: transmit queue 0 timed out`
  regression the mode-41 composition does not produce. `AT+GTUSBMODE=?` answers `(40,41)`, so
  the whole domain is enumerated and **both members are RNDIS**. There is no MBIM composition
  to switch to on firmware `81600.0000.00.19.17.10`. The board was returned to mode 41 /
  `0e8d:7127` and verified byte-for-byte at baseline.
- **A vendor "just dial the RNDIS session" AT escape hatch — ABSENT.** `+GTRNDIS`,
  `+GTAUTOCONNECT`, `+GTIPPASSTHROUGH`, `+GTDATAMODE` and `+GTFLAGS` all answer
  `+CME ERROR: 100` on this firmware.
- **A firmware update adding an MBIM composition — UNTESTED, and not a packaging decision.**
  It is the only route that could make the device reachable by existing upstream code. It is
  recorded here as an open option, not as a plan.

### 3.2 The second, related gap this evidence characterises

While the AT port was open, a read-only sweep found that the hardware **does** expose granular
RAT and band selection:

```
AT+GTACT?   -> +GTACT: 4,3,,1,2,4,5,8,101,102,...,166
AT+GTACT=?  -> +GTACT: (1,2,4,10,14,16,17,20),(2,3,6),(2,3,6),(),(1,2,4,5,8),(101,...,171),(),(),(501,...,5079)
AT+WS46?    -> 31
AT+WS46=?   -> (12,22,25,28,29,30,31)
```

ModemManager reports one flattened `allowed: 2g, 3g, 4g, 5g; preferred: none` combination and
`supported-bands: --` (`test-results/modem-phase-b/65/mmcli-dump.txt:64-66`) because the
`generic` plugin does not know `+GTACT`. This is a **plugin-coverage gap, not a hardware
limit**, and it has the same root cause as §2.1: no plugin claims the device. The carried
series includes BELABOX's `+GTACT` RAT-mode read/write handling and its two mode correctness
fixes, but deliberately does not carry the fork's band parser/writer. Granular band support
therefore remains outside this decision. The carrier-mode mode catalog and current-mode read
were observed during the hardware drill; granular band handling remains absent by design.

---

## 4. The candidate patch series — per-commit upstream-status table

The BELABOX ModemManager fork (`github.com/BELABOX/modemmanager`) carries seven commits that
add and then fix an `fm350gl` plugin for exactly this composition. Its plugin matches
`{0x0e8d, 0x7126}` and `{0x0e8d, 0x7127}` on the `tty` + `net` subsystems — both of the bench
unit's observed identities — and its bearer replaces the `ATD` dial with `+CGACT=1,<cid>`,
reading addressing back with `+CGCONTRDP` / `+CGPADDR` and returning the RNDIS net port as the
data port. That is the mechanism §2.1 says is missing.

The series is based on upstream `616df80418612fa9e0f78d34049767e118d60204` (2023-10-17,
pre-1.24), so every commit needs rebasing onto 1.24.2 rather than applying as-is.

**Authorship and credit are unambiguous:** these are BELABOX-authored fixes by `rationalsa
<belaboxproject@gmail.com>`. CeraLive is only forward-porting and re-implementing that work
against the refactored 1.24.2 APIs. Every quilt header names the exact BELABOX SHA or SHAs it
derives from and states that the content is not CeraLive-originated.

| # | SHA (full) | Subject | Files | Upstream status | Verdict |
|---|-----------|---------|-------|-----------------|---------|
| 1 | `da01610c46c581b0c6f2acd0ac50f5bba666efdf` | `FM350GL: backport FM350GL patch` | new `src/plugins/fm350gl/` (7 files, +1697), `meson.build`, `meson_options.txt`, `src/plugins/meson.build`, `src/plugins/mm-builtin-plugins.c` | **NOT UPSTREAM.** No `fm350gl` plugin exists at `1.24.2` or on `main`. The commit message cites upstream issue [#899](https://gitlab.freedesktop.org/mobile-broadband/ModemManager/-/issues/899) as the origin of the code; no merge request carrying it has landed. | **REQUIRED.** This includes the modem subclass's `enabling_modem_init` override (`Z0`, not core `Z`); omitting it was the hardware-confirmed forward-port regression. Everything else in the table is a bug fix on top of it. |
| 2 | `b4377c5028a0de4435b86f7aad9114e9443d69e4` | `fm350gl: disable CPOL command that crashes the modem` | `src/plugins/fm350gl/77-mm-fm350gl.rules` (+3) | **MECHANISM IS UPSTREAM; THIS DATA ROW IS NOT.** `ID_MM_PREFERRED_NETWORKS_CPOL_DISABLED` is a first-class upstream udev tag, consumed at `src/mm-base-sim.c:1066` and already used by the huawei, sierra, simtech and telit rules files on `main`. No rule tags `0e8d:712[6-7]`. | **REQUIRED, and the most independently landable row.** It is three lines of device data using an upstream-blessed tag. It needs a rules file to live in, though, and upstream has none for this device — so in practice it lands with commit 1. |
| 3 | `419dc598d3f2c11f479dacdc2f6ef0e787e6ea3b` | `fm350gl: delay initialization to avoid crashing on AT+GCMR` | `src/plugins/fm350gl/mm-broadband-modem-fm350gl.c` (+40) | **NOT UPSTREAM** (depends on commit 1). | **REQUIRED but WEAKEST.** It is a fixed 4000 ms sleep before `load_current_capabilities`, chosen by the author as "2500 ms observed worst case, doubled out of caution." A hardcoded settle delay is the row most likely to draw upstream review objections, and it is the row a reviewer should scrutinise hardest. Dropping it risks crashing the modem at probe; keeping it costs four seconds on every FM350 enumeration. |
| 4 | `90bcd376405906d3a94b0c239689eef1a3899ed2` | `fm350gl: fix DNS parsing for IP4-only networks` | `src/plugins/fm350gl/mm-broadband-bearer-fm350gl.c` (+12/−32) | **NOT UPSTREAM** (depends on commit 1). | **REQUIRED.** The original code demanded ≥30 `+CGCONTRDP` fields and hard-failed an IPv4-only reply; this relaxes the floor to 7 and reads the IPv6 DNS pair only when present. The bench SIM is on an IPv4 APN (`internet.movistar.com.co`, `ip type: ipv4`), so without this the bearer would fail even after commit 1. |
| 5 | `9e2bc4992a251b02f75280a2d2b1020227d2bfe8` | `fm350gl: fix modem_set_current_modes_finish()` | `src/plugins/fm350gl/mm-broadband-modem-fm350gl.c` (+1/−1) | **NOT UPSTREAM** (depends on commit 1). | **REQUIRED.** One-line correctness fix in the same file. Fold into commit 1 when forward-porting; there is no reason to carry it separately. |
| 6 | `43e09a768e3855f3afb93e517902c1e0e25ed676` | `fm350gl: update +COPS handler to match nonstandard fm350gl format` | `src/mm-modem-helpers.c` (+8/−2) | **NOT UPSTREAM, AND STILL OPEN.** Verified directly: the regex at `1.24.2:src/mm-modem-helpers.c:1277` and at `main:src/mm-modem-helpers.c:1296` are byte-identical and neither tolerates the extra field. | **REQUIRED, and the ONLY row that is genuinely standalone.** It touches shared core code, not the plugin, so it can be offered upstream on its own merit and does not depend on commit 1. The FM350 emits an extra unknown value between the operator code and the access technology (`+COPS: (2,"","EE","23430","609C",7)`); the patch makes that group optional and shifts the access-tech capture from 5 to 6. Upstream has a test file for exactly this parser (`src/tests/test-modem-helpers.c`), so a test case is cheap and should accompany it. |
| 7 | `9716d38b6a81a79b47a16ea96c27164219de6739` | `fm350gl: fix load_current_modes_finish() for 4G-only mode` | `src/plugins/fm350gl/mm-broadband-modem-fm350gl.c` (+6) | **NOT UPSTREAM** (depends on commit 1). | **REQUIRED.** Same file as 3 and 5. Fold into commit 1 when forward-porting. |

Independent verdict summary: seven commits, **zero already upstream**, one (`43e09a76`)
standalone-landable, one (`b4377c50`) using an upstream mechanism but with no upstream file to
land in, and five inseparable from the plugin itself.

The forward-port now lands as three logical quilt patches: the 1.24-native RNDIS bearer plus
`+GTACT` mode implementation (folding BELABOX commits 1, 3, 4, 5 and 7), the CPOL crash guard
(commit 2), and the shared `+COPS` parser quirk with its regression test (commit 6). The
separate `.patch` under `debian/tests/` remains an autopkgtest fixture from Debian packaging,
not a source patch and not a member of this series.

---

## 5. Forward-port plan

The implementation below was approved by the project owner on 2026-08-22. Requirement (c)
remains open exactly as §7 records; the approval expressly allows this downstream carry to
proceed without pretending the draft has been filed.

1. **Re-implement on 1.24.2.** The series is based on pre-1.24 `616df804`. The port uses
   1.24's `GTask` completion/error flow, current `MMIfaceModemInterface`, Meson plugin map and
   built-in plugin registry rather than textually transplanting the old implementation.
   BELABOX commits 3, 4, 5 and 7 are folded into the plugin patch; commits 2 and 6 remain
   separate because they are device data and a shared-core parser fix respectively.
2. **Split the offer.** File `43e09a76` (the `+COPS` quirk) as its own upstream merge request
   with a test case in `src/tests/test-modem-helpers.c`. It stands on its own, it is small,
   and it is the row most likely to be accepted quickly. File the plugin as a second merge
   request against upstream issue #899.
3. **Keep the unfiled upstream offer visible.** The full MR text stays in
   `FM350-UPSTREAM-MR-DRAFT.md`; there is no URL to put in a `Bug:` field yet. Each patch says
   `Forwarded: no` with that reason. Filing the standalone `+COPS` fix and the plugin offer
   remains follow-up work, not a fact this carry may manufacture.
4. **Carry exactly three pinned patches.** `packaging/ModemManager/debian/patches/series`
   lists one patch per logical change. Every DEP-3-style header names this ADR, exact BELABOX
   origin SHA(s), BELABOX authorship, rationale and the honest upstream-status verdict. This
   first non-empty source series also updates `README.md`, `packaging/README.md`,
   `packaging/SUITE-ADAPTATIONS.md`, `AGENTS.md` and `POLICY.md` in the same change under
   Rule A.
5. **Prove it on the board before claiming it.** The acceptance test is not "it builds." It is:
   the FM350 binds the `fm350gl` plugin instead of `generic`, the bearer connects, and
   `enx000011121314` carries a real IPv4 address and routes. Anything short of that is an
   unproven patch, and this repository does not claim unproven things.
6. **Re-verify on every upstream bump.** A carried patch is a merge liability against
   ModemManager's device database — that is exactly what `POLICY.md` §3 warns about. Each
   `upstream-pins.yaml` bump must re-apply and re-test the series, and the series is retired
   the moment upstream ships equivalent support.

**Scope note.** The series carries `+GTACT` RAT-mode read/write because the two BELABOX mode
fixes are explicitly in scope. It does not carry the fork's band parser/writer, does not claim
full granular band support. The 2026-08-23 follow-up closes the USB-carrier bearer result
only; PCIe production-topology validation remains separate.

---

## 6. Decision

Carry the minimum BELABOX-derived RNDIS bearer and mode series on the pinned ModemManager
1.24.2 source, while keeping the unfiled upstream offer and PCIe validation open.

Concretely: the FM350-GL's USB/RNDIS composition is unsupported by ModemManager and cannot be
made supported by rebuilding, by a composition switch, or by a vendor AT command. The BELABOX
`fm350gl` series is the only known working fix. The project owner reviewed this evidence and
approved the downstream forward-port on 2026-08-22. The implementation remains BELABOX's
work in origin and credit; CeraLive's role is the 1.24.2 re-implementation and pinned carry.
The corrected series has now proved plugin binding, data-session activation, routable IPv4,
and interface-bound HTTPS on the USB-carrier topology. That result does not clear the separate
production PCIe gate.

---

## 7. POLICY.md §1 gate — each requirement, answered

`POLICY.md` §1 names four review facts. Three are now met; upstream filing remains open.

| # | POLICY requirement | Status | Evidence |
|---|--------------------|--------|----------|
| a | **Rationale** — the exact defect or gap the patch closes | **MET** | §2 (board-measured `MobileEquipment.NotSupported: Operation not supported: 0,NONE`, with the registration and packet-attach context that rules out every upstream-of-the-dial cause) and §2.1 (the `ATD*99***%d#` mechanism at `1.24.2:src/mm-broadband-bearer.c:565` against an RNDIS-only composition). |
| b | **Why a rebuild cannot** close it | **MET** | §3. Upstream FM350 support is the `mtk` plugin, gated on the `mtk_t7xx` PCIe driver AND an MBIM port AND PCI `0x14c3:0x4d75`; the bench unit clears none of the three. No `fm350gl` plugin exists at `1.24.2` or on `main`. §3.1: the composition switch was tested on hardware (`AT+GTUSBMODE=40`) and reverted — both members of the `(40,41)` domain are RNDIS, so there is no MBIM composition to reach. |
| c | **Upstream MR** filed | **NOT MET — DRAFTED, NOT FILED.** | The full merge-request content (title, description, commit list, test plan) is written and ready at [`FM350-UPSTREAM-MR-DRAFT.md`](FM350-UPSTREAM-MR-DRAFT.md). It has **not** been submitted to `gitlab.freedesktop.org/mobile-broadband/ModemManager` because this repository's tooling holds no GitLab credentials for that instance and the host is behind an interactive anti-bot challenge. **No MR URL exists, and none is claimed here.** Filing requires an owner with GitLab write access; the URL is recorded in this table and in the draft the moment it does. |
| d | **Review** — second-maintainer sign-off | **MET — APPROVED 2026-08-22.** | ☑ **CeraLive project owner** reviewed this ADR, approved the BELABOX-derived three-patch carry, and authorized plan todo 16 to proceed. Verdict: **approved**. Identity: **project owner / repository owner**. Date: **2026-08-22**. |

Requirement (c) is still **NOT MET**: the MR is drafted but not filed. The project owner's
review and approval above explicitly authorizes the local carry to proceed under plan todo
16's human gate despite that open filing action. This is not a claim that an MR exists, and
the evidence for todo 16 must repeat the distinction.

### 7.1 Second-maintainer review record

| Date | Reviewer identity | Verdict | Scope |
|------|-------------------|---------|-------|
| 2026-08-22 | CeraLive project owner (repository owner; second maintainer) | **APPROVED** | Reviewed this ADR and approved carrying the three BELABOX-authored FM350 patches on ModemManager 1.24.2. Hardware validation and upstream MR filing remain open. |

---

## 8. Evidence index

| Source | What it carries |
|--------|-----------------|
| `.omo/notepads/modem-phase-c-quality/evidence/session-amendment-fm350-no-connection.md` | The 2026-08-19 board session that isolated the bearer failure: the `0,NONE` transcript, the RNDIS-composition diagnosis, and the finding that it is downstream of a separate (since-fixed) CeraUI hot-plug defect. |
| `.omo/notepads/modem-phase-c-quality/evidence/session-amendment-fm350-gtusbmode40.md` | The 2026-08-19 `AT+GTUSBMODE=40` hardware trial and revert: 18 raw artifacts, the mode-40/41 descriptor diff, the NV-persistence proof, the `+GTACT`/`+WS46` sweep, and the closure inventory. |
| `test-results/modem-phase-b/65/` | RB-16 re-run bundle (repo-local, gitignored). `mmcli-dump.txt:64-66` is the coarse supported/current-modes evidence cited in §3.2. |
| [`docs/FM350-DECISION.md`](../FM350-DECISION.md) | The prior record: the MM-source audit, Citation 6's USB observation, the adapter-mediated Branch-A closure, and the three-gate ledger this ADR does not touch. |
| [`docs/COMPOSITION-EVIDENCE.md`](../COMPOSITION-EVIDENCE.md) | The non-mutating 2026-08-18 composition capture, including `AT+GTUSBMODE?` → `41` and `=?` → `(40,41)`. |
| `github.com/BELABOX/modemmanager` | The seven commits in §4, read directly from the repository at the SHAs listed. |
| `github.com/linux-mobile-broadband/ModemManager` | Upstream, read at tag `1.24.2` and on `main` for every upstream-status claim in §3 and §4. |

---

## 9. What this ADR does NOT do

- It authorizes only the three pinned quilt patches described in §5; no additional BELABOX
  change or unrelated modem behavior is covered.
- It does not claim an upstream merge request exists.
- It records the project owner's second-maintainer review and approval dated 2026-08-22.
- It claims only the hardware result actually measured: the corrected patch binds `fm350gl`,
  connects the bearer, assigns IPv4, and carries traffic on the carrier-mounted USB unit.
- It changes [`docs/FM350-DECISION.md`](../FM350-DECISION.md)'s gate 3 only for the measured
  USB-carrier path; the documented-deferred PCIe conclusion and no-classifier-entry decision
  remain unchanged.
- It does not promote the FM350 in `docs/MODEM-SUPPORT-MATRIX.md`, and it adds no catalog or
  certification claim of any kind.
- It carries `+GTACT` RAT-mode handling but not the fork's granular band parser/writer (§3.2).
