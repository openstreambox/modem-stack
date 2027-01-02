// Several modems on one box, for tests about what a recovery does to the OTHER modems.
//
// Unpublished, like the rest of `test-support/`.

export {
	RETURN_BOUND_MS,
	RecoveryHost,
	type RecoveryHostOptions,
	type RecoveryRun,
} from './recovery-host';
export {
	type Action,
	CALL_TIMEOUT_MS,
	DW5821E,
	type Fault,
	FM350_GL,
	type ModemProfile,
	type Outage,
	type Port,
	RM520N_GL,
	SimulatedBox,
	SimulatedModem,
} from './simulated-box';
