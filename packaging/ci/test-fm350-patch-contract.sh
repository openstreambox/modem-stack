#!/usr/bin/env bash
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PATCH="$HERE/../ModemManager/debian/patches/0001-fm350gl-forward-port-rndis-bearer-and-modes.patch"
CREG_PATCH_NAME="0004-modem-helpers-accept-two-digit-act-in-creg.patch"
CREG_PATCH="$HERE/../ModemManager/debian/patches/$CREG_PATCH_NAME"
SERIES="$HERE/../ModemManager/debian/patches/series"
REATTACH_PATCH_NAME="0005-fm350gl-cycle-the-radio-after-cme-5847-on-the-attach-context.patch"
REATTACH_PATCH="$HERE/../ModemManager/debian/patches/$REATTACH_PATCH_NAME"
ATTACH_SET_PATCH_NAME="0006-fm350gl-cycle-the-radio-after-the-attach-context-is-written-while-detached.patch"
ATTACH_SET_PATCH="$HERE/../ModemManager/debian/patches/$ATTACH_SET_PATCH_NAME"
REGISTER_PATCH_NAME="0007-fm350gl-skip-cops-0-when-already-automatic.patch"
REGISTER_PATCH="$HERE/../ModemManager/debian/patches/$REGISTER_PATCH_NAME"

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

grep -Fxq "$ATTACH_SET_PATCH_NAME" "$SERIES" ||
	fail 'series lost the radio cycle after the FM350 attach context is written while detached'
[ -f "$ATTACH_SET_PATCH" ] || fail "missing $ATTACH_SET_PATCH_NAME"
attach_set_line=$(grep -Fxn "$ATTACH_SET_PATCH_NAME" "$SERIES" | cut -d: -f1)
[ "$attach_set_line" -gt "$reattach_line" ] ||
	fail "$ATTACH_SET_PATCH_NAME must apply after $REATTACH_PATCH_NAME, whose radio cycle it reuses"
# The module's own attach reading decides, under the operation lock, and a connecting bearer is never cycled.
grep -Fq '+                              "+CGATT?",' "$ATTACH_SET_PATCH" ||
	fail 'FM350 attach-context cycle no longer reads +CGATT? before touching the radio'
grep -Fq '+    mm_base_modem_operation_lock (MM_BASE_MODEM (self),' "$ATTACH_SET_PATCH" ||
	fail 'FM350 attach-context cycle no longer takes the operation lock'
grep -Fq '+    if (connected_bearers > 0 || connecting_bearers > 0)' "$ATTACH_SET_PATCH" ||
	fail 'FM350 attach-context cycle may run under a connected or connecting bearer'
if grep -Eq '^\+.*"\+CFUN=(15|1,1)"' "$ATTACH_SET_PATCH"; then
	fail 'FM350 attach-context cycle restarts the module instead of cycling the radio'
fi
# Only a reply read as detached cycles the radio; no answer or an unreadable one leaves it alone.
grep -Fq '+        return attached ? MM_FM350GL_ATTACH_CHECK_ATTACHED : MM_FM350GL_ATTACH_CHECK_CYCLE;' "$ATTACH_SET_PATCH" ||
	fail 'FM350 attach-context cycle no longer cycles only on a +CGATT? reply read as detached'
grep -Fq '+    return timed_out ? MM_FM350GL_ATTACH_CHECK_NO_ANSWER : MM_FM350GL_ATTACH_CHECK_UNREADABLE;' "$ATTACH_SET_PATCH" ||
	fail 'FM350 attach-context cycle may cycle the radio on no answer or an unreadable one'
# Connection attempts don't take the operation lock: the bearers are counted again right before +CFUN=4.
awk '/^\+attach_check_ready \(/ { f = 1 } f && /attach_set_blocker \(self\)/ { b = 1 } f && b && /"\+CFUN=4"/ { ok = 1; exit } END { exit !ok }' "$ATTACH_SET_PATCH" ||
	fail 'FM350 attach-context cycle no longer rechecks the bearers right before +CFUN=4'
# The caller tells a silent module from a detached one from a refused write by these tags.
for tag in 'fm350gl attach check: no answer: ' 'fm350gl attach check: detached: ' 'fm350gl attach check: not checked: '; do
	grep -Fq "\"$tag\"" "$ATTACH_SET_PATCH" || fail "FM350 attach-context store lost its error tag '$tag'"
done
for t in test_attach_set_never_under_a_bearer test_attach_set_only_on_the_attach_context test_cgatt_response_invalid \
	test_attach_check_cycles_only_when_read_detached; do
	grep -Fq "$t);" "$ATTACH_SET_PATCH" || fail "attach-context patch lost its test $t"
done

grep -Fxq "$REGISTER_PATCH_NAME" "$SERIES" ||
	fail 'series lost the skip of +COPS=0 when the FM350 already selects automatically'
[ -f "$REGISTER_PATCH" ] || fail "missing $REGISTER_PATCH_NAME"
register_line=$(grep -Fxn "$REGISTER_PATCH_NAME" "$SERIES" | cut -d: -f1)
[ "$register_line" -gt "$attach_set_line" ] ||
	fail "$REGISTER_PATCH_NAME must apply after $ATTACH_SET_PATCH_NAME"
# Only a +COPS? read as mode 0 skips; a manual operator, any other mode and a failed read chain to the generic code.
grep -Fq '+    iface->register_in_network = modem_3gpp_register_in_network;' "$REGISTER_PATCH" ||
	fail 'FM350 plugin no longer overrides register_in_network'
grep -Fq '+    return (mode == 0) ? MM_FM350GL_REGISTER_SKIP_COPS : MM_FM350GL_REGISTER_SEND_COPS;' "$REGISTER_PATCH" ||
	fail 'FM350 register skips +COPS=0 for a mode other than automatic'
grep -Fq '+    if (!cops_read_reply || !mm_fm350gl_parse_cops_mode (cops_read_reply, &mode, NULL))' "$REGISTER_PATCH" ||
	fail 'FM350 register may skip +COPS=0 when +COPS? could not be read'
# The parser takes exactly one +COPS: line, and it must start its line.
grep -Fq '+        if (!cops_tag_starts_line (reply, p)) {' "$REGISTER_PATCH" ||
	fail 'FM350 register may read a +COPS: inside other text as the mode'
grep -Fq '"more than one +COPS: line in the reply"' "$REGISTER_PATCH" ||
	fail 'FM350 register may take one of several +COPS: lines as the mode'
# The decision on the read and the dispatch after it are helpers the unit tests drive with a fake
# parent; the plugin supplies the moves and never branches on the decision itself.
grep -Fq '+    mm_fm350gl_register_start (operator_id, &register_ops, g_task_new (self, cancellable, callback, user_data));' "$REGISTER_PATCH" ||
	fail 'FM350 register_in_network no longer starts through the tested helper'
grep -Fq '+    mm_fm350gl_register_after_read (response, &register_ops, task);' "$REGISTER_PATCH" ||
	fail 'FM350 +COPS? callback no longer hands the reply to the tested helper'
for op in 'chain_parent = register_ops_chain_parent' 'read_mode    = register_ops_read_mode' \
	'skip         = register_ops_skip' 'log_decision = register_ops_log_decision'; do
	grep -Fq "+    .$op," "$REGISTER_PATCH" || fail "FM350 register moves no longer map .$op"
done
register_plugin=$(awk '/^diff --git / { f = ($3 == "a/src/plugins/fm350gl/mm-broadband-modem-fm350gl.c") } f' "$REGISTER_PATCH")
[ -n "$register_plugin" ] || fail 'register patch no longer changes the FM350 modem'
if printf '%s\n' "$register_plugin" | grep -Eq '^\+.*(MM_FM350GL_REGISTER_(SKIP|SEND)_COPS|mm_fm350gl_register_decide)'; then
	fail 'FM350 plugin branches on the register decision outside the helper the unit tests drive'
fi
register_helpers=$(awk '/^diff --git / { f = ($3 == "a/src/plugins/fm350gl/mm-modem-helpers-fm350gl.c") } f' "$REGISTER_PATCH")
[ -n "$register_helpers" ] || fail 'register patch no longer changes the FM350 helpers'
register_fn() {
	printf '%s\n' "$1" | awk -v fn="+$2 (" 'index($0, fn) == 1 { f = 1 } f { print } f && $0 == "+}" { exit }'
}
register_fn "$register_plugin" register_ops_skip | grep -Fq '+    g_task_return_boolean (task, TRUE);' ||
	fail 'FM350 skip move no longer reports the registration request done'
if register_fn "$register_plugin" register_ops_skip | grep -Eq 'register_in_network|mm_base_modem_at_command'; then
	fail 'FM350 skip move still sends a command'
fi
register_fn "$register_plugin" register_ops_chain_parent | grep -Fq '+    iface_modem_3gpp_parent->register_in_network (' ||
	fail 'FM350 chain move no longer calls the generic register_in_network'
register_fn "$register_plugin" register_ops_read_mode | grep -Fq '+                              "+COPS?",' ||
	fail 'FM350 read move no longer sends +COPS?'
register_fn "$register_helpers" mm_fm350gl_register_after_read |
	awk '/^\+    if \(decision == MM_FM350GL_REGISTER_SKIP_COPS\)$/ { getline; ok = ($0 == "+        ops->skip (user_data);") } END { exit !ok }' ||
	fail 'FM350 register skips +COPS=0 on a decision other than SKIP_COPS'
register_fn "$register_helpers" mm_fm350gl_register_start |
	awk '/^\+    if \(operator_id\)$/ { getline; ok = ($0 == "+        ops->chain_parent (operator_id, user_data);") } END { exit !ok }' ||
	fail 'FM350 register no longer passes a manual operator to the generic +COPS=1'
if grep -Eq '^\+.*"\+COPS=' "$REGISTER_PATCH"; then
	fail 'FM350 register sends its own +COPS set command instead of the generic one'
fi
for t in test_register_skips_cops_when_automatic test_register_sends_cops_when_manual \
	test_register_sends_cops_when_read_fails test_cops_mode_invalid test_cops_mode_line_anchored test_cops_mode_unreliable \
	test_register_flow_automatic_skips test_register_flow_other_mode_chains \
	test_register_flow_unreadable_chains test_register_flow_manual_operator; do
	grep -Fq "$t);" "$REGISTER_PATCH" || fail "register patch lost its test $t"
done

printf 'PASS: FM350 patch preserves the hardware-required Z0 first-enable override\n'

printf 'PASS: FM350 patch keeps the lenient +CGCONTRDP parser and its regression test\n'

printf 'PASS: series keeps the two-digit AcT registration fix, its replay and collision tests\n'

printf 'PASS: series keeps the bounded radio cycle after CME 5847 on the attach context, and its tests\n'

printf 'PASS: series keeps the radio cycle after the attach context is written while detached, and its tests\n'

printf 'PASS: series keeps the skip of +COPS=0 when the module already selects automatically, its tested dispatch and its tests\n'
