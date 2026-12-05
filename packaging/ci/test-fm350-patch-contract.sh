#!/usr/bin/env bash
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PATCH="$HERE/../ModemManager/debian/patches/0001-fm350gl-forward-port-rndis-bearer-and-modes.patch"
CREG_PATCH_NAME="0004-modem-helpers-accept-two-digit-act-in-creg.patch"
CREG_PATCH="$HERE/../ModemManager/debian/patches/$CREG_PATCH_NAME"
SERIES="$HERE/../ModemManager/debian/patches/series"
REATTACH_PATCH_NAME="0005-fm350gl-cycle-the-radio-after-cme-5847-on-the-attach-context.patch"
REATTACH_PATCH="$HERE/../ModemManager/debian/patches/$REATTACH_PATCH_NAME"
RESTART_PATCH_NAME="0006-fm350gl-retry-the-radio-on-later-when-it-stays-off.patch"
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
	fail 'series lost the later radio-on tries for an FM350 radio that stays off after the cycle'
[ -f "$RESTART_PATCH" ] || fail "missing $RESTART_PATCH_NAME"
later_lock_ready=$(awk '/^\+later_lock_ready \(/,/^\+}/' "$RESTART_PATCH")
modem_disable=$(awk '/^\+modem_disable \(/,/^\+}/' "$RESTART_PATCH")
restart_line=$(grep -Fxn "$RESTART_PATCH_NAME" "$SERIES" | cut -d: -f1)
[ "$restart_line" -gt "$reattach_line" ] ||
	fail "$RESTART_PATCH_NAME must apply after $REATTACH_PATCH_NAME"
# Three later tries at 30 s, 2 min and 10 min, reset by a successful activation.
grep -Fq '+#define MM_FM350GL_RADIO_ON_LATER_TRIES 3' "$RESTART_PATCH" ||
	fail 'FM350 later radio-on tries are no longer capped at 3'
grep -Fq '+    static const guint delays[MM_FM350GL_RADIO_ON_LATER_TRIES] = { 30, 120, 600 };' "$RESTART_PATCH" ||
	fail 'FM350 later radio-on schedule is no longer 30 s, 2 min and 10 min'
grep -Fq '+    self->reattach_later_tries = 0;' "$RESTART_PATCH" ||
	fail 'FM350 later radio-on count is no longer reset by a successful activation'
grep -Fq '+    delay = mm_fm350gl_radio_on_later_delay (self->reattach_later_tries);' "$RESTART_PATCH" ||
	fail 'FM350 later radio-on schedule no longer follows the tries already run'
printf '%s\n' "$later_lock_ready" | grep -Fq '+    self->reattach_later_tries++;' ||
	fail 'FM350 later radio-on tries are no longer counted when they run, so they would never run out'
# A try that may have left a confirmed-low radio on marks it for a disable before registration.
printf '%s\n' "$later_lock_ready" | grep -Fq '+    self->reattach_in_later = TRUE;' ||
	fail 'FM350 later radio-on try no longer marks itself as a later try'
# Only a confirmed-low try can mark the radio. Keep the registration latch separate from the
# pre-read, and mark on ambiguous results before a queued operation takes the lock.
cfun_check_ready=$(awk '/^@@ / { in_check = ($0 ~ / cfun_check_ready \(/) } in_check' "$RESTART_PATCH")
for want in '+    if (self->reattach_in_later && self->reattach_try_from_low &&' \
	'+        !self->reattach_try_saw_registration && !self->reattach_cancelled &&' \
	'+        (state == 1 || error || self->reattach_try_write_failed))' \
	'+        self->reattach_try_needs_restore = TRUE;'; do
	printf '%s\n' "$cfun_check_ready" | grep -Fxq "$want" ||
		fail "FM350 later try no longer marks a confirmed-low radio before unlocking: $want"
done
for latch in reattach_try_from_low reattach_try_saw_registration; do
	printf '%s\n' "$later_lock_ready" | grep -Fxq "+    self->$latch = FALSE;" ||
		fail "FM350 later radio-on try no longer resets $latch"
done
printf '%s\n' "$later_lock_ready" | grep -Fq '+                              (GAsyncReadyCallback) later_cfun_ready,' ||
	fail 'FM350 later radio-on try no longer reads +CFUN? before its +CFUN=1'
later_cfun_ready=$(awk '/^\+later_cfun_ready \(/,/^\+}/' "$RESTART_PATCH")
printf '%s\n' "$later_cfun_ready" | grep -Fxq '+        state = G_MAXUINT;' ||
	fail 'FM350 later try treats a failed pre-read as a known state'
printf '%s\n' "$later_cfun_ready" | grep -A5 -F '+    if (state == 1) {' | tr -d '\n' |
	grep -Fq '+        reattach_finish (self);+        return;' ||
	fail 'FM350 later radio-on try no longer stops when the radio already reads on'
printf '%s\n' "$later_cfun_ready" | grep -Fq '+    self->reattach_try_from_low = (state == 4);' ||
	fail 'FM350 later radio-on try no longer requires +CFUN: 4 before it can mark the radio'
# The module reports only +CREG: 4 at +CFUN=4, so the cached PS and EPS registration still read
# home. With the radio confirmed low the try publishes every domain as unknown before its +CFUN=1,
# so a registration after the radio-on is a change that clears the mark and the disable reads it.
printf '%s\n' "$later_cfun_ready" | grep -A1 -Fx '+    if (self->reattach_try_from_low)' | tail -1 |
	grep -Fxq '+        registration_unknown_while_low (self);' ||
	fail 'FM350 later try keeps the registration from before the cycle, so the disable can skip the restore'
registration_unknown=$(awk '/^\+registration_unknown_while_low \(/,/^\+}/' "$RESTART_PATCH")
for domain in cs ps eps 5gs; do
	printf '%s\n' "$registration_unknown" |
		grep -Eq "^\+    mm_iface_modem_3gpp_update_${domain}_registration_state +\(modem_3gpp, MM_MODEM_3GPP_REGISTRATION_STATE_UNKNOWN, TRUE\);\$" ||
		fail "FM350 later try no longer publishes the $domain registration as unknown while the radio is low"
done
last_update=$(printf '%s\n' "$registration_unknown" | grep -n '_registration_state  *(modem_3gpp, MM_MODEM_3GPP_REGISTRATION_STATE_UNKNOWN, TRUE);$' | tail -1 | cut -d: -f1 || :)
apply_lines=$(printf '%s\n' "$registration_unknown" | grep -nFx '+    mm_iface_modem_3gpp_apply_deferred_registration_state (modem_3gpp);' | cut -d: -f1 || :)
[ "$(printf '%s\n' "$apply_lines" | grep -c .)" = 1 ] && [ "$apply_lines" -gt "${last_update:-0}" ] ||
	fail 'FM350 later try no longer applies the unknown registration once, after all four domains'
reset_line=$(printf '%s\n' "$later_cfun_ready" | grep -nFx '+    if (self->reattach_try_from_low)' | cut -d: -f1 || :)
radio_on_line=$(printf '%s\n' "$later_cfun_ready" | grep -nFx '+    radio_on (self);' | cut -d: -f1 || :)
[ -n "$reset_line" ] && [ -n "$radio_on_line" ] && [ "$reset_line" -lt "$radio_on_line" ] ||
	fail 'FM350 later try no longer publishes the unknown registration before its radio-on'
grep -B2 -F '+    self->reattach_in_later = FALSE;' "$RESTART_PATCH" | grep -Fq 'reattach_finish (MMBroadbandModemFm350gl *self)' ||
	fail 'FM350 cycle end no longer clears the later-try state, so a normal cycle could mark the radio'
grep -Fq '+    gssize operation_id = self->reattach_operation_id;' "$RESTART_PATCH" &&
	grep -A1 -F '         self->reattach_operation_id = -1;' "$RESTART_PATCH" |
	grep -Fq '+        mm_base_modem_operation_unlock (MM_BASE_MODEM (self), operation_id);' ||
	fail 'FM350 plugin no longer clears its lock id before it hands the lock back'
registration_changed=$(awk '/^\+registration_changed \(/,/^\+}/' "$RESTART_PATCH")
for want in '    self->reattach_try_saw_registration = TRUE;' '    self->reattach_try_needs_restore = FALSE;'; do
	printf '%s\n' "$registration_changed" | grep -Fxq "+$want" ||
		fail "FM350 registration no longer clears the radio-on mark: $want"
done
printf '%s\n' "$registration_changed" | grep -A1 -Fx '+    if (!registered (self))' |
	tail -1 | grep -Fxq '+        return;' ||
	fail 'FM350 registration callback no longer leaves the restore mark on unregistered updates'
grep -Fxq '+    return mm_modem_3gpp_registration_state_is_registered (registration);' "$RESTART_PATCH" ||
	fail 'FM350 registration check no longer reads the 3GPP registration'
grep -Fq '+    g_signal_connect (self, "notify::" MM_IFACE_MODEM_3GPP_REGISTRATION_STATE,' "$RESTART_PATCH" ||
	fail 'FM350 plugin no longer watches the registration for the radio-on mark'
grep -A1 -F '+    self->reattach_later_tries = 0;' "$RESTART_PATCH" |
	grep -Fq '+    self->reattach_try_needs_restore = FALSE;' ||
	fail 'FM350 radio-on mark is no longer cleared by an activation'
grep -A1 -F '         self->reattach_deferrals = 0;' "$RESTART_PATCH" |
	grep -Fq '+        self->reattach_try_needs_restore = FALSE;' ||
	fail 'FM350 radio-on mark is no longer cleared when a new cycle starts'
printf '%s\n' "$modem_disable" | grep -Fq '+    if (!fm350->reattach_try_needs_restore || registered (fm350)) {' ||
	fail 'FM350 disable no longer restores low only for a radio-on mark on an unregistered modem'
[ "$(printf '%s\n' "$modem_disable" | grep -Fc 'fm350->reattach_try_needs_restore = FALSE;')" -eq 2 ] ||
	fail 'FM350 disable no longer clears the radio-on mark on both paths'
printf '%s\n' "$modem_disable" | grep -Fq '+                              "+CFUN=4",' ||
	fail 'FM350 disable after a try no longer puts the radio back to low power'
[ "$(grep -c -F '"+CFUN=4",' "$RESTART_PATCH")" -eq 1 ] ||
	fail 'FM350 later radio-on patch sends +CFUN=4 outside the restore for a disable'
low_ready=$(awk '/^\+disable_after_radio_low_ready \(/,/^\+}/' "$RESTART_PATCH")
check_ready=$(awk '/^\+disable_after_radio_check_ready \(/,/^\+}/' "$RESTART_PATCH")
printf '%s\n' "$low_ready" | grep -Fq '+                              (GAsyncReadyCallback) disable_after_radio_check_ready,' ||
	fail 'FM350 disable after a try no longer reads the radio back after +CFUN=4'
printf '%s\n' "$check_ready" | grep -Fq '+        publish_power_state (MM_BROADBAND_MODEM_FM350GL (self), mm_fm350gl_power_state_from_cfun (state));' ||
	fail 'FM350 disable after a try no longer publishes the radio state it read'
printf '%s\n' "$check_ready" | grep -Fxq '+        publish_power_state (MM_BROADBAND_MODEM_FM350GL (self), MM_MODEM_POWER_STATE_UNKNOWN);' ||
	fail 'FM350 disable keeps a stale power state if the restore readback fails'
printf '%s\n' "$check_ready" | awk '
	$0 == "+    MM_BASE_MODEM_CLASS (mm_broadband_modem_fm350gl_parent_class)->disable (self, ctx->cancellable, ctx->callback, ctx->user_data);" {
		found = (previous == "+    }")
	}
	$0 != "+" { previous = $0 }
	END { exit !found }
' ||
	fail 'FM350 disable after a try no longer completes the disable'
if printf '%s\n%s\n' "$low_ready" "$check_ready" | grep -Eq '^\+.*[^_[:alnum:]]return[^_[:alnum:]]'; then
	fail 'FM350 disable after a try can return without completing the disable'
fi
# The cycle's lock is released before the wait (27 s bound), and each try takes it again.
grep -A1 -F '+    schedule (self, delay, (GSourceFunc) later_cb);' "$RESTART_PATCH" |
	grep -Fq '+    unlock (self);' ||
	fail 'FM350 radio cycle no longer releases the lock before the later tries'
grep -B1 -F '+                                  "fm350gl radio-on retry",' "$RESTART_PATCH" |
	grep -Fq 'MM_BASE_MODEM_OPERATION_PRIORITY_DEFAULT,' ||
	fail 'FM350 later radio-on tries no longer take the modem operation lock at default priority'
# Once the lock is held the try checks again (a disable may have taken the lock first) and stands
# down after an activation.
for want in '    why = later_blocker (self);' '    if (self->reattach_cancelled) {'; do
	printf '%s\n' "$later_lock_ready" | grep -Fq "+$want" ||
		fail "FM350 later radio-on try no longer checks again once it holds the lock: $want"
done
grep -Fq '+    if (!mm_base_modem_get_valid (MM_BASE_MODEM (self)) || state < MM_MODEM_STATE_ENABLED)' "$RESTART_PATCH" ||
	fail 'FM350 later radio-on tries no longer require a valid, enabled modem'
# Any disable after the cycle ends the tries: set by every disable, cleared only when the tries are
# scheduled (before the unlock), checked before each try.
grep -Fq '+    base_modem_class->disable = modem_disable;' "$RESTART_PATCH" ||
	fail 'FM350 later radio-on tries no longer notice a disable'
grep -Fq '+    fm350->reattach_disable_seen = TRUE;' "$RESTART_PATCH" ||
	fail 'FM350 disable no longer marks the later radio-on tries as ended'
grep -A3 -F '+    self->reattach_disable_seen = FALSE;' "$RESTART_PATCH" |
	grep -Fq '+    unlock (self);' ||
	fail 'FM350 disable tracking is no longer reset before the cycle releases its lock'
grep -Fq '+    if (self->reattach_disable_seen)' "$RESTART_PATCH" ||
	fail 'FM350 later radio-on tries no longer stand down after a disable'
grep -Eq '^\+ +MM_BASE_MODEM_CLASS \(mm_broadband_modem_fm350gl_parent_class\)->disable \(self, cancellable, callback, user_data\);$' "$RESTART_PATCH" ||
	fail 'FM350 disable hook no longer chains up, so a disable would never complete'
# No state changes of its own: a managed disable and enable can override a host's radio-off.
if grep -Eq '^\+.*mm_base_modem_(disable|enable)[[:space:]]*\(' "$RESTART_PATCH" ||
	grep -E '^\+.*->[[:space:]]*(enable|disable)[[:space:]]*\(' "$RESTART_PATCH" |
	grep -Fv 'parent_class)->disable (self, cancellable, callback, user_data);' |
	grep -Fvq 'parent_class)->disable (self, ctx->cancellable, ctx->callback, ctx->user_data);'; then
	fail 'FM350 later radio-on tries disable or enable the modem, which can override a host radio-off'
fi
# A disable drops a try that is still waiting, so it can't hold back a new cycle after the next enable.
for want in '    if (fm350->reattach_pending && fm350->reattach_operation_id < 0 && fm350->reattach_source_id) {' \
	'        g_source_remove (fm350->reattach_source_id);' '        fm350->reattach_pending = FALSE;'; do
	printf '%s\n' "$modem_disable" | grep -Fq "+$want" ||
		fail "FM350 disable no longer drops a waiting radio-on try: $want"
done
# An activation ends the tries, also one that lands while a try holds the lock.
grep -A3 -F '+    } else if (self->reattach_pending) {' "$RESTART_PATCH" |
	grep -Fq '+        self->reattach_cancelled = TRUE;' ||
	fail 'FM350 activation during a held cycle or try no longer stops further tries'
grep -A1 -F '+    if (self->reattach_cancelled) {' "$RESTART_PATCH" |
	grep -Fq '+        mm_obj_msg (self, "radio not back on (%s); power state set to %s; no later try: "' ||
	fail 'FM350 radio-on no longer stands down after an activation during the operation'
if grep -Fq '+    mm_base_modem_set_reprobe' "$RESTART_PATCH"; then
	fail 'FM350 later radio-on tries re-probe the modem, which can race an inhibition'
fi
if grep -Eq '^\+.*"\+CFUN=(15|1,1)"' "$RESTART_PATCH"; then
	fail 'FM350 later radio-on tries restart the module'
fi
for t in test_radio_on_later_schedule test_power_state_from_cfun; do
	grep -Fq "$t);" "$RESTART_PATCH" || fail "later radio-on patch lost its test $t"
done

printf 'PASS: FM350 patch preserves the hardware-required Z0 first-enable override\n'

printf 'PASS: FM350 patch keeps the lenient +CGCONTRDP parser and its regression test\n'

printf 'PASS: series keeps the two-digit AcT registration fix, its replay and collision tests\n'

printf 'PASS: series keeps the bounded radio cycle after CME 5847 on the attach context, and its tests\n'

printf 'PASS: series keeps the later radio-on tries when the radio stays off, and its tests\n'
