#!/usr/bin/env bash
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PATCH="$HERE/../ModemManager/debian/patches/0001-fm350gl-forward-port-rndis-bearer-and-modes.patch"
CREG_PATCH_NAME="0004-modem-helpers-accept-two-digit-act-in-creg.patch"
CREG_PATCH="$HERE/../ModemManager/debian/patches/$CREG_PATCH_NAME"
SERIES="$HERE/../ModemManager/debian/patches/series"
REATTACH_PATCH_NAME="0005-fm350gl-cycle-the-radio-after-cme-5847-on-the-attach-context.patch"
REATTACH_PATCH="$HERE/../ModemManager/debian/patches/$REATTACH_PATCH_NAME"
RESTART_PATCH_NAME="0006-fm350gl-disable-and-enable-once-when-the-radio-stays-off.patch"
RESTART_PATCH="$HERE/../ModemManager/debian/patches/$RESTART_PATCH_NAME"

fail() {
	printf 'FAIL: %s\n' "$1" >&2
	exit 1
}

grep -Fq '+enabling_modem_init (MMBroadbandModem' "$PATCH" ||
	fail 'FM350 patch does not override the first-enable modem initialization'
grep -Fq '+                                   "Z0",' "$PATCH" ||
	fail 'FM350 first-enable override does not send the hardware-proven Z0 command'
grep -Fq '+    broadband_modem_class->enabling_modem_init = enabling_modem_init;' "$PATCH" ||
	fail 'FM350 class does not install the first-enable override'

if grep -Fq '+                                   "Z",' "$PATCH"; then
	fail 'FM350 override regressed to Z, which this firmware rejects with CME 59'
fi

grep -Fq '+    info = mm_fm350gl_parse_cgcontrdp_response (response, ctx->cid, &error);' "$PATCH" ||
	fail 'FM350 bearer does not parse +CGCONTRDP with its own lenient parser'
if grep -Fq '+    if (!response || !mm_3gpp_parse_cgcontrdp_response' "$PATCH"; then
	fail 'FM350 bearer regressed to the generic +CGCONTRDP parser, which rejects an empty bearer id'
fi
grep -Fq '+    g_test_add_func ("/MM/fm350gl/cgcontrdp/tmobile", test_cgcontrdp_tmobile);' "$PATCH" ||
	fail 'FM350 patch lost the empty-bearer-id +CGCONTRDP regression test'

grep -Fxq "$CREG_PATCH_NAME" "$SERIES" ||
	fail 'series lost the two-digit AcT +CREG/+CGREG/+CEREG fix the FM350 needs on 5G SA'
[ -f "$CREG_PATCH" ] || fail "missing $CREG_PATCH_NAME"
# The AcT capture of each of these patterns must accept 10 to 13 (11 = NR on a 5GCN), and only
# those: an open-ended [0-9]+ reads padded cell ids and unquoted RACs as an AcT.
for idx in 5 6 7 9 10 11; do
	line=$(grep -E "^\+    \[$idx\] = " "$CREG_PATCH") ||
		fail "registration patch no longer rewrites creg_regex[$idx]"
	case "$line" in
	*'1[0-3]'*) ;;
	*) fail "creg_regex[$idx] in the registration patch does not accept AcT 10 to 13" ;;
	esac
	case "$line" in
	*'[0-9]+'*) fail "creg_regex[$idx] in the registration patch takes an open-ended number" ;;
	esac
done
for t in test_creg_5gsa_registered_after_enable_sequence test_creg_5gsa_radio_on_sequence \
	test_creg_5gsa_urcs_both_orders test_creg_two_digit_act_no_collision; do
	grep -Fq "+    g_test_suite_add (suite, TESTCASE ($t, reg_data));" "$CREG_PATCH" ||
		fail "registration patch lost its replay test $t"
done

grep -Fxq "$REATTACH_PATCH_NAME" "$SERIES" ||
	fail 'series lost the radio cycle that recovers the FM350 from CME 5847 on the attach context'
[ -f "$REATTACH_PATCH" ] || fail "missing $REATTACH_PATCH_NAME"
creg_line=$(grep -Fxn "$CREG_PATCH_NAME" "$SERIES" | cut -d: -f1)
reattach_line=$(grep -Fxn "$REATTACH_PATCH_NAME" "$SERIES" | cut -d: -f1)
[ "$reattach_line" -gt "$creg_line" ] ||
	fail "$REATTACH_PATCH_NAME must apply after the registration fix"
# The refused activation is reported to the modem, which decides; the attempt still fails.
grep -Fq '+        if (mm_fm350gl_error_is_attach_refusal (error) && MM_IS_BROADBAND_MODEM_FM350GL (modem))' "$REATTACH_PATCH" ||
	fail 'FM350 bearer does not report a CME 5847 refusal to the modem'
grep -Fq '+            mm_broadband_modem_fm350gl_attach_activated (MM_BROADBAND_MODEM_FM350GL (modem));' "$REATTACH_PATCH" ||
	fail 'FM350 bearer does not reset the radio-cycle count after a successful activation'
# Bounds: two cycles per run of refusals, ten minutes apart.
grep -Fq '+#define MM_FM350GL_REATTACH_MAX_CYCLES    2' "$REATTACH_PATCH" ||
	fail 'FM350 radio-cycle cap is no longer 2'
grep -Fq '+#define MM_FM350GL_REATTACH_COOLDOWN_SECS 600' "$REATTACH_PATCH" ||
	fail 'FM350 radio-cycle cooldown is no longer 600 s'
# A radio cycle, not a module restart: raw CFUN=4 and CFUN=1 (the managed power-up would trust
# its cached "on" and skip the command), verified with +CFUN?, all inside one locked operation.
# A radio that stays off gets its observed power state published for the next enable; no retry loop outside
# the lock, no re-probe (it can race an inhibition), never CFUN=15 or 1,1.
grep -Fq '+                              "+CFUN=4",' "$REATTACH_PATCH" ||
	fail 'FM350 re-attach no longer turns the radio off with +CFUN=4'
grep -Fq '+                              "+CFUN=1",' "$REATTACH_PATCH" ||
	fail 'FM350 re-attach no longer turns the radio on with +CFUN=1'
if grep -Fq '+    mm_iface_modem_set_power_state' "$REATTACH_PATCH"; then
	fail 'FM350 re-attach powers up through the cached power state, which can skip +CFUN=1'
fi
grep -Fq '+                              "+CFUN?",' "$REATTACH_PATCH" ||
	fail 'FM350 re-attach no longer verifies that the radio is back on'
grep -Fq '+    mm_base_modem_operation_lock (MM_BASE_MODEM (self),' "$REATTACH_PATCH" ||
	fail 'FM350 re-attach no longer holds the modem operation lock'
grep -Fq '+        mm_gdbus_modem_set_power_state (skeleton, state);' "$REATTACH_PATCH" ||
	fail 'FM350 re-attach no longer publishes the observed power state when the radio stays off'
grep -Fq '+            mm_modem_3gpp_registration_state_is_registered (registration));' "$REATTACH_PATCH" ||
	fail 'FM350 re-attach no longer requires a registered modem'
grep -Fq '+#define CFUN_TIMEOUT_SECS         5' "$REATTACH_PATCH" ||
	fail 'FM350 re-attach command timeout changed; keep the lock within mmcli'"'"'s 30 s'
grep -Fq '+#define RADIO_ON_TRIES            2' "$REATTACH_PATCH" ||
	fail 'FM350 re-attach radio-on tries changed; keep the lock within mmcli'"'"'s 30 s'
if grep -Fq 'restore_cb' "$REATTACH_PATCH"; then
	fail 'FM350 re-attach runs a radio restore outside the cycle, which can undo a disable'
fi
grep -Fq '+    cancellable = mm_base_modem_peek_cancellable (MM_BASE_MODEM (self));' "$REATTACH_PATCH" ||
	fail 'FM350 re-attach no longer stops when the modem is being removed'
if grep -Fq '+    mm_base_modem_set_reprobe' "$REATTACH_PATCH"; then
	fail 'FM350 re-attach re-probes the modem, which can race an inhibition'
fi
if grep -Eq '^\+.*"\+CFUN=(15|1,1)"' "$REATTACH_PATCH"; then
	fail 'FM350 re-attach restarts the module instead of cycling the radio'
fi
for t in test_attach_refusal_from_modem_reply test_reattach_never_drops_a_connected_bearer \
	test_reattach_cooldown_and_cap test_reattach_only_on_the_attach_context; do
	grep -Fq "$t);" "$REATTACH_PATCH" || fail "radio-cycle patch lost its test $t"
done

grep -Fxq "$RESTART_PATCH_NAME" "$SERIES" ||
	fail 'series lost the restart that powers the FM350 radio up when it stays off after the cycle'
[ -f "$RESTART_PATCH" ] || fail "missing $RESTART_PATCH_NAME"
restart_line=$(grep -Fxn "$RESTART_PATCH_NAME" "$SERIES" | cut -d: -f1)
[ "$restart_line" -gt "$reattach_line" ] ||
	fail "$RESTART_PATCH_NAME must apply after $REATTACH_PATCH_NAME"
# One restart between successful activations, reset by one.
grep -Fq '+#define MM_FM350GL_REATTACH_MAX_RESTARTS  1' "$RESTART_PATCH" ||
	fail 'FM350 restart cap is no longer 1'
grep -Fq '+    self->reattach_restarts = 0;' "$RESTART_PATCH" ||
	fail 'FM350 restart count is no longer reset by a successful activation'
# The cycle still releases its lock (27 s bound); the restart takes it again and runs
# ModemManager's own disable and enable on the held lock, never a raw command or a re-probe.
grep -Fq '+                                  "fm350gl modem restart",' "$RESTART_PATCH" ||
	fail 'FM350 restart no longer takes the modem operation lock'
for op in disable enable; do
	grep -A1 -F "+    mm_base_modem_$op (MM_BASE_MODEM (self)," "$RESTART_PATCH" |
		grep -Fq 'MM_BASE_MODEM_OPERATION_LOCK_ALREADY_ACQUIRED' ||
		fail "FM350 restart no longer runs the $op on the lock it holds"
done
# Any disable since the cycle cancels the restart, also when a failed Bearer.Connect lifted the
# state back to enabled.
grep -Fq '+    base_modem_class->disable = modem_disable;' "$RESTART_PATCH" ||
	fail 'FM350 restart no longer notices a disable made since the cycle'
grep -Fq '+                                           !self->reattach_disable_seen,' "$RESTART_PATCH" ||
	fail 'FM350 restart no longer skips a modem disabled since the cycle'
if grep -Fq '+    mm_base_modem_set_reprobe' "$RESTART_PATCH"; then
	fail 'FM350 restart re-probes the modem, which can race an inhibition'
fi
if grep -Eq '^\+.*"\+CFUN=(15|1,1)"' "$RESTART_PATCH"; then
	fail 'FM350 restart restarts the module instead of the modem object'
fi
for t in test_restart_runs_once_when_enabled test_restart_never_after_a_disable \
	test_restart_never_drops_a_connected_bearer test_power_state_from_cfun; do
	grep -Fq "$t);" "$RESTART_PATCH" || fail "restart patch lost its test $t"
done

printf 'PASS: FM350 patch preserves the hardware-required Z0 first-enable override\n'

printf 'PASS: FM350 patch keeps the lenient +CGCONTRDP parser and its regression test\n'

printf 'PASS: series keeps the two-digit AcT registration fix, its replay and collision tests\n'

printf 'PASS: series keeps the bounded radio cycle after CME 5847 on the attach context, and its tests\n'

printf 'PASS: series keeps the one-time disable and enable when the radio stays off, and its tests\n'
