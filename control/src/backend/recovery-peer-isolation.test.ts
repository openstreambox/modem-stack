// Recovering one modem must leave the others alone.
//
// The ladder's own tests look at one modem at a time. Here three share one ModemManager,
// the real observer watches them, and a host loop asks for a recovery once a second. A
// healthy modem passes when three things hold over the whole run: its link never went
// down, nothing was ever done to it, and its retry budget is untouched.
//
// "the checks can fail" turns this around with two recoveries that DO hit the neighbours.
// Should those ever pass unnoticed, the zeros in the other tests prove nothing.

import { describe, expect, test } from 'bun:test';
import {
	DW5821E,
	FM350_GL,
	RETURN_BOUND_MS,
	RecoveryHost,
	type RecoveryHostOptions,
	RM520N_GL,
	SimulatedBox,
	type SimulatedModem,
} from '../../test-support/recovery-fleet';
import type { LifecycleInterlock } from './lifecycle-interlock';
import { DEFAULT_RECOVERY_BUDGET, INITIAL_BUDGET_STATE } from './recovery-budget';

const SECOND = 1_000;
const MINUTE = 60 * SECOND;
const HOUR = 60 * MINUTE;

interface Modems {
	readonly rm520: SimulatedModem;
	readonly dell: SimulatedModem;
	readonly fm350: SimulatedModem;
}

interface Bench extends Modems {
	readonly box: SimulatedBox;
	readonly host: RecoveryHost;
}

/** Three healthy modems on one box, ten seconds in. */
async function threeModems(
	options: (modems: Modems, box: SimulatedBox) => RecoveryHostOptions = () => ({}),
): Promise<Bench> {
	const box = new SimulatedBox();
	const modems = {
		rm520: box.plugIn(RM520N_GL, { physdev: '/sys/devices/test/usb2/2-1' }),
		dell: box.plugIn(DW5821E, { slotUid: 'slot-internal' }),
		fm350: box.plugIn(FM350_GL, { physdev: '/sys/devices/test/usb2/2-2' }),
	};
	const host = new RecoveryHost(box, options(modems, box));
	await host.start();
	await box.clock.advance(10 * SECOND);
	return { box, host, ...modems };
}

const done = (modem: SimulatedModem): string[] => modem.actions.map(({ what }) => what);
const resets = (modem: SimulatedModem): number[] =>
	modem.actions.filter(({ what }) => what === 'reset').map(({ at }) => at);
const endings = (host: RecoveryHost, modem: SimulatedModem): string[] =>
	host.runs.filter(({ stableKey }) => stableKey === modem.stableKey).map(({ kind }) => kind);

function expectUntouched(host: RecoveryHost, ...healthy: readonly SimulatedModem[]): void {
	for (const modem of healthy) {
		expect({
			model: modem.profile.model,
			outages: modem.outages,
			actions: modem.actions,
			budget: host.ladder.budgetStateFor(modem.stableKey),
		}).toEqual({
			model: modem.profile.model,
			outages: [],
			actions: [],
			budget: INITIAL_BUDGET_STATE,
		});
	}
}

describe('a reset cures the broken modem', () => {
	test.each([
		['RM520N-GL', 'rm520', RM520N_GL.connectedAfterMs],
		['DW5821e', 'dell', DW5821E.connectedAfterMs],
	] as const)(
		'%s: one reset, back under a new path, no peer notices',
		async (_model, name, awayMs) => {
			const bench = await threeModems();
			const broken = bench[name];
			const pathBefore = broken.index;

			bench.box.break(broken, { kind: 'cured-by-reset' });
			await bench.box.clock.advance(HOUR);

			expect(done(broken)).toEqual(['reconnect', 'disable', 'reset']);
			expect(endings(bench.host, broken)).toEqual(['recovered']);
			expect(broken.index).not.toBe(pathBefore);
			expect(broken.outages).toHaveLength(1);
			expect(broken.outages[0]?.to).toBe((resets(broken)[0] ?? Number.NaN) + awayMs);
			expect(bench.host.ladder.budgetStateFor(broken.stableKey)).toEqual(INITIAL_BUDGET_STATE);
			const peers = [bench.rm520, bench.dell, bench.fm350].filter((modem) => modem !== broken);
			expectUntouched(bench.host, ...peers);
		},
	);
});

describe('a reset does not help', () => {
	test('FM350-GL refuses the reset: two attempts, then degraded and left alone', async () => {
		const { box, host, fm350, rm520, dell } = await threeModems();

		box.break(fm350, { kind: 'cured-by-reset' });
		await box.clock.advance(HOUR);

		const [first, second, ...more] = resets(fm350);
		expect(more).toEqual([]);
		expect((second ?? 0) - (first ?? 0)).toBeGreaterThanOrEqual(DEFAULT_RECOVERY_BUDGET.cooldownMs);
		expect(host.ladder.budgetStateFor(fm350.stableKey).degraded).toBe(true);
		expectUntouched(host, rm520, dell);
	});

	test('a new path after each restart does not buy new attempts', async () => {
		const { box, host, rm520, dell, fm350 } = await threeModems();

		box.break(rm520, { kind: 'still-broken-after-reset' });
		await box.clock.advance(HOUR);

		expect(rm520.index).toBe(4);
		expect(resets(rm520)).toHaveLength(DEFAULT_RECOVERY_BUDGET.maxAttempts);
		expect(host.ladder.budgetStateFor(rm520.stableKey).degraded).toBe(true);
		expectUntouched(host, dell, fm350);
	});

	test('a modem that never returns is waited for once and then not touched again', async () => {
		const { box, host, rm520, dell, fm350 } = await threeModems();

		box.break(rm520, { kind: 'gone-after-reset' });
		await box.clock.advance(HOUR);

		expect(resets(rm520)).toHaveLength(1);
		const [run, ...more] = host.runs;
		expect(more).toEqual([]);
		expect(run?.kind).toBe('exhausted');
		expect(run?.endedAt).toBe((resets(rm520)[0] ?? Number.NaN) + RETURN_BOUND_MS);
		expectUntouched(host, dell, fm350);
	});

	test('a modem that answers no call costs two attempts, not an endless wait', async () => {
		const { box, host, rm520, dell, fm350 } = await threeModems();

		box.break(rm520, { kind: 'silent' });
		await box.clock.advance(HOUR);

		expect(resets(rm520)).toHaveLength(DEFAULT_RECOVERY_BUDGET.maxAttempts);
		expect(host.ladder.budgetStateFor(rm520.stableKey).degraded).toBe(true);
		expectUntouched(host, dell, fm350);
	});
});

describe('two modems break', () => {
	test('in the same second: both restart side by side, the third carries on', async () => {
		const { box, host, rm520, dell, fm350 } = await threeModems();

		box.break(rm520, { kind: 'cured-by-reset' });
		box.break(dell, { kind: 'cured-by-reset' });
		await box.clock.advance(HOUR);

		expect(resets(rm520)).toEqual(resets(dell));
		expect(resets(dell)).toHaveLength(1);
		expect(endings(host, rm520)).toEqual(['recovered']);
		expect(endings(host, dell)).toEqual(['recovered']);
		// The Dell is back first: it did not queue behind the slower modem.
		expect(dell.outages[0]?.to).toBeLessThan(rm520.outages[0]?.to ?? 0);
		expectUntouched(host, fm350);
	});

	test('one of them silent: the other recovers exactly as if it were alone', async () => {
		const alone = await threeModems();
		alone.box.break(alone.dell, { kind: 'cured-by-reset' });
		await alone.box.clock.advance(HOUR);

		const { box, host, rm520, dell, fm350 } = await threeModems();
		box.break(rm520, { kind: 'silent' });
		box.break(dell, { kind: 'cured-by-reset' });
		await box.clock.advance(HOUR);

		expect(dell.actions).toEqual(alone.dell.actions);
		expect(dell.outages).toEqual(alone.dell.outages);
		expect(dell.carriesData).toBe(true);
		expectUntouched(host, fm350);
	});

	test('a step that never finishes holds up its own modem only', async () => {
		const { box, host, rm520, dell, fm350 } = await threeModems((modems, simulated) => ({
			steps: {
				nmCycle: async ({ stableKey }) => {
					if (stableKey === modems.rm520.stableKey) return new Promise(() => undefined);
					await simulated.reconnect(modems.dell);
					return { status: 'failed', reason: 'could not connect' };
				},
			},
		}));

		box.break(rm520, { kind: 'cured-by-reset' });
		box.break(dell, { kind: 'cured-by-reset' });
		await box.clock.advance(HOUR);

		expect(rm520.actions).toEqual([]);
		expect(endings(host, rm520)).toEqual([]);
		expect(endings(host, dell)).toEqual(['recovered']);
		expectUntouched(host, fm350);
	});

	test('a step that throws ends its own run only, and still counts as an attempt', async () => {
		const { box, host, rm520, dell, fm350 } = await threeModems((modems, simulated) => ({
			steps: {
				nmCycle: async ({ stableKey }) => {
					if (stableKey === modems.rm520.stableKey) throw new Error('nmcli is missing');
					await simulated.reconnect(modems.dell);
					return { status: 'failed', reason: 'could not connect' };
				},
			},
		}));

		box.break(rm520, { kind: 'cured-by-reset' });
		box.break(dell, { kind: 'cured-by-reset' });
		await box.clock.advance(HOUR);

		const ends = endings(host, rm520);
		expect(ends.filter((kind) => kind === 'threw')).toHaveLength(
			DEFAULT_RECOVERY_BUDGET.maxAttempts,
		);
		expect(new Set(ends.slice(DEFAULT_RECOVERY_BUDGET.maxAttempts))).toEqual(
			new Set(['loop-stop']),
		);
		expect(endings(host, dell)).toEqual(['recovered']);
		expectUntouched(host, fm350);
	});
});

describe('a path that now names another modem', () => {
	test('ModemManager restarts mid-recovery: the reset still reaches the broken modem', async () => {
		const { box, host, rm520, dell, fm350 } = await threeModems();
		const pathInRequest = rm520.index;

		box.break(rm520, { kind: 'cured-by-reset' });
		await box.clock.advance(5 * SECOND);
		box.restartModemManager([dell, fm350, rm520]);
		expect(dell.index).toBe(pathInRequest);
		await box.clock.advance(HOUR);

		expect(done(rm520)).toEqual(['reconnect', 'disable', 'reset']);
		expect(endings(host, rm520)).toEqual(['recovered']);
		for (const peer of [dell, fm350]) {
			expect(peer.actions).toEqual([]);
			expect(peer.outages.map(({ cause }) => cause)).toEqual(['modemmanager-restart']);
		}
	});
});

describe('a modem that carries the stream', () => {
	const protect =
		(...keys: readonly string[]): LifecycleInterlock['canDisrupt'] =>
		({ stableKey }) =>
			Promise.resolve(
				keys.includes(stableKey) ? { allow: false, reason: 'carries the stream' } : { allow: true },
			);

	test('is not touched, and neither are the others', async () => {
		const { box, host, rm520, dell, fm350 } = await threeModems((modems) => ({
			interlock: { canDisrupt: protect(modems.rm520.stableKey) },
		}));

		box.break(rm520, { kind: 'cured-by-reset' });
		await box.clock.advance(HOUR);

		expect(rm520.actions).toEqual([]);
		expectUntouched(host, dell, fm350);
	});

	test('does not keep a broken modem beside it from being reset', async () => {
		const { box, host, rm520, dell, fm350 } = await threeModems((modems) => ({
			interlock: { canDisrupt: protect(modems.dell.stableKey, modems.fm350.stableKey) },
		}));

		box.break(rm520, { kind: 'cured-by-reset' });
		await box.clock.advance(HOUR);

		expect(endings(host, rm520)).toEqual(['recovered']);
		expectUntouched(host, dell, fm350);
	});
});

describe('the checks can fail', () => {
	test('restarting ModemManager to cure one modem takes every modem down', async () => {
		const { box, rm520, dell, fm350 } = await threeModems((_modems, simulated) => ({
			steps: {
				reset: async () => {
					simulated.restartModemManager(simulated.modems);
					return { status: 'applied', reason: 'restarted ModemManager' };
				},
			},
		}));

		box.break(rm520, { kind: 'cured-by-reset' });
		await box.clock.advance(MINUTE);

		expect(dell.outages.length).toBeGreaterThan(0);
		expect(fm350.outages.length).toBeGreaterThan(0);
	});

	test('trusting the path from the request hits the modem that has it now', async () => {
		const { box, rm520, dell, fm350 } = await threeModems(() => ({ addressBy: 'requested-path' }));

		box.break(rm520, { kind: 'cured-by-reset' });
		await box.clock.advance(5 * SECOND);
		box.restartModemManager([dell, fm350, rm520]);
		await box.clock.advance(MINUTE);

		expect(resets(dell)).toHaveLength(1);
		expect(dell.outages.map(({ cause }) => cause)).toContain('disable');
		expect(resets(rm520)).toEqual([]);
	});
});

describe('retry limit with flapping modems and interlocks', () => {
	test('a modem that keeps breaking again after a good reset is stopped too', async () => {
		const { box, host, rm520, dell, fm350 } = await threeModems();

		box.break(rm520, { kind: 'cured-for', ms: MINUTE });
		await box.clock.advance(HOUR);

		expect(resets(rm520)).toHaveLength(DEFAULT_RECOVERY_BUDGET.maxAttempts);
		expect(host.ladder.budgetStateFor(rm520.stableKey).degraded).toBe(true);
		expectUntouched(host, dell, fm350);
	});

	test('a run the interlock blocked does not use up an attempt', async () => {
		let streaming = true;
		const { box, host, rm520, dell, fm350 } = await threeModems(() => ({
			interlock: {
				canDisrupt: () =>
					Promise.resolve(
						streaming ? { allow: false, reason: 'carries the stream' } : { allow: true },
					),
			},
		}));

		box.break(rm520, { kind: 'cured-by-reset' });
		await box.clock.advance(5 * MINUTE);
		streaming = false;
		await box.clock.advance(HOUR);

		expect(rm520.carriesData).toBe(true);
		expect(resets(rm520)).toHaveLength(1);
		expect(host.ladder.budgetStateFor(rm520.stableKey)).toEqual(INITIAL_BUDGET_STATE);
		expectUntouched(host, dell, fm350);
	});
});

test('the same faults give the same log, twice', async () => {
	const log = async (): Promise<unknown> => {
		const { box, host, rm520, dell, fm350 } = await threeModems();
		box.break(rm520, { kind: 'cured-for', ms: 7 * SECOND });
		await box.clock.advance(3 * SECOND);
		box.break(fm350, { kind: 'silent' });
		await box.clock.advance(10 * MINUTE);
		return [host.runs, ...[rm520, dell, fm350].map(({ actions, outages }) => [actions, outages])];
	};
	expect(await log()).toEqual(await log());
});
