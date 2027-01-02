// The part of a host application that decides WHEN to ask for a recovery and HOW a step
// reaches its modem. The library leaves both to the caller, so this is a reference for the
// tests and not shipped code.
//
// Everything it is built from is the real thing: the observer, the identity ladder, the
// fault attribution, the recovery ladder with its budget, and the per-modem queue.

import { MODEM_IFACE } from '../../src/backend/constants';
import {
	modemIdentityFactsFromTree,
	resolveModemIdentities,
} from '../../src/backend/identity-ladder';
import type { LifecycleInterlock } from '../../src/backend/lifecycle-interlock';
import { pathsWithInterface } from '../../src/backend/managed-objects';
import { ModemActor } from '../../src/backend/modem-actor';
import {
	createMmDbusObserver,
	type EpochRefreshEvent,
	type MmDbusObserver,
} from '../../src/backend/observer';
import { attributeSnapshot } from '../../src/backend/recovery-attribution';
import {
	RecoveryLadder,
	type RecoveryOutcomeKind,
	type RecoveryStepContext,
	type RecoverySteps,
	type StepOutcome,
} from '../../src/backend/recovery-ladder';
import { type CellularSnapshot, epochMillis } from '../../src/domain';
import type { SimulatedBox } from './simulated-box';

/** How often the host looks at its modems. */
const TICK_MS = 1_000;
/** How long the reset step waits for the modem before it reports a failure. */
export const RETURN_BOUND_MS = 150_000;

export interface RecoveryRun {
	readonly stableKey: string;
	readonly startedAt: number;
	readonly endedAt: number;
	readonly kind: RecoveryOutcomeKind | 'threw';
}

export interface RecoveryHostOptions {
	readonly interlock?: LifecycleInterlock;
	/** Replace single steps, to see what one bad step does to the other modems. */
	readonly steps?: Partial<RecoverySteps>;
	/**
	 * How a step finds its modem. `stable-key` looks the path up at the moment of the call.
	 * `requested-path` trusts the path from the request and exists to show why not to.
	 */
	readonly addressBy?: 'stable-key' | 'requested-path';
}

export class RecoveryHost {
	readonly ladder: RecoveryLadder;
	/** Every run that got past the "is it the modem's fault" gate and was not on cooldown. */
	readonly runs: RecoveryRun[] = [];
	readonly #box: SimulatedBox;
	readonly #observer: MmDbusObserver;
	readonly #addressBy: 'stable-key' | 'requested-path';
	readonly #running = new Set<string>();
	#rows: readonly CellularSnapshot[] = [];
	#pathByKey = new Map<string, string>();
	#keyByPath = new Map<string, string>();

	constructor(box: SimulatedBox, options: RecoveryHostOptions = {}) {
		this.#box = box;
		this.#addressBy = options.addressBy ?? 'stable-key';
		this.#observer = createMmDbusObserver({
			transport: box,
			onEpochRefresh: (event) => this.#learnPaths(event),
		});
		this.ladder = new RecoveryLadder({
			actor: new ModemActor(),
			steps: { ...this.#steps(), ...options.steps },
			...(options.interlock !== undefined ? { interlock: options.interlock } : {}),
		});
	}

	async start(): Promise<void> {
		this.#observer.observe((list) => {
			this.#rows = list.rows;
		});
		this.#rows = (await this.#observer.start()).rows;
		this.#tick();
	}

	#tick(): void {
		for (const row of this.#rows) {
			const stableKey = this.#keyByPath.get(row.identity.runtimePath);
			if (stableKey === undefined || this.#running.has(stableKey)) continue;
			void this.#consider(stableKey, row);
		}
		this.#box.clock.after(TICK_MS, () => this.#tick());
	}

	/** Ask about EVERY modem. Leaving the healthy ones alone is the ladder's job. */
	async #consider(stableKey: string, row: CellularSnapshot): Promise<void> {
		const startedAt = this.#box.clock.now;
		this.#running.add(stableKey);
		let kind: RecoveryRun['kind'];
		try {
			const outcome = await this.ladder.run(
				{ enabled: true },
				{
					stableKey,
					modem: row.identity.runtimePath,
					attribution: attributeSnapshot(row),
					now: epochMillis(startedAt),
					probeHealthy: () => Promise.resolve(this.#isConnected(stableKey)),
				},
			);
			kind = outcome.kind;
		} catch {
			kind = 'threw';
		}
		this.#running.delete(stableKey);
		if (kind === 'not-attributed' || kind === 'cooldown') return;
		this.runs.push({ stableKey, startedAt, endedAt: this.#box.clock.now, kind });
	}

	#steps(): RecoverySteps {
		return {
			nmCycle: async ({ stableKey }) => {
				const modem = this.#box.modems.find((each) => each.stableKey === stableKey);
				return modem !== undefined && (await this.#box.reconnect(modem))
					? applied('reconnected')
					: failed('could not connect');
			},
			mmCycle: (context) =>
				this.#acting(context, async (path) => {
					await this.#call(path, 'Enable', false);
					await this.#call(path, 'Enable', true);
					return applied('disabled and enabled');
				}),
			reset: (context) =>
				this.#acting(context, async (path) => {
					await this.#call(path, 'Reset');
					return (await this.#connectedWithin(context.stableKey, RETURN_BOUND_MS))
						? applied('restarted and connected again')
						: failed(`not connected within ${RETURN_BOUND_MS} ms`);
				}),
		};
	}

	async #acting(
		context: RecoveryStepContext,
		act: (path: string) => Promise<StepOutcome>,
	): Promise<StepOutcome> {
		const path =
			this.#addressBy === 'requested-path' ? context.modem : this.#pathByKey.get(context.stableKey);
		if (path === undefined) return failed('the modem is not listed');
		try {
			return await act(path);
		} catch (error) {
			return failed(String(error));
		}
	}

	async #call(path: string, member: 'Enable' | 'Reset', enable?: boolean): Promise<void> {
		await this.#box.callMethod({
			destination: 'org.freedesktop.ModemManager1',
			path,
			interface: MODEM_IFACE,
			member,
			...(enable !== undefined ? { signature: 'b', args: [enable] } : {}),
		});
	}

	async #connectedWithin(stableKey: string, boundMs: number): Promise<boolean> {
		const deadline = this.#box.clock.now + boundMs;
		while (this.#box.clock.now < deadline) {
			await this.#box.clock.sleep(TICK_MS);
			if (this.#isConnected(stableKey)) return true;
		}
		return false;
	}

	#isConnected(stableKey: string): boolean {
		const path = this.#pathByKey.get(stableKey);
		return this.#rows.some(
			(row) => row.identity.runtimePath === path && row.mmState === 'connected',
		);
	}

	#learnPaths({ tree }: EpochRefreshEvent): void {
		const paths = pathsWithInterface(tree, MODEM_IFACE);
		const identities = resolveModemIdentities(
			paths.map((path) => modemIdentityFactsFromTree(tree, path)),
		);
		this.#pathByKey = new Map(
			identities.map(({ stableKey, identity }) => [stableKey, identity.runtimePath]),
		);
		this.#keyByPath = new Map([...this.#pathByKey].map(([key, path]) => [path, key]));
	}
}

const applied = (reason: string): StepOutcome => ({ status: 'applied', reason });
const failed = (reason: string): StepOutcome => ({ status: 'failed', reason });
