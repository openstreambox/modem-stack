// Time that only moves when a test moves it.
//
// A modem takes ten to ninety seconds to restart and a retry budget is judged over an
// hour. Waiting for either in a test would be slow, and a result that depends on how busy
// the machine is proves nothing. Everything in this harness that waits, waits on this clock.

interface Timer {
	readonly at: number;
	readonly order: number;
	readonly run: () => void;
}

/** Let every promise that can settle now settle. Nothing here uses a real timer. */
const settle = (): Promise<void> => new Promise((resolve) => setImmediate(resolve));

export class VirtualClock {
	#now = 0;
	#order = 0;
	#timers: Timer[] = [];

	/** Milliseconds since the simulation began. */
	get now(): number {
		return this.#now;
	}

	/** Run `run` after `delayMs`. Timers due at the same moment run in the order they were set. */
	after(delayMs: number, run: () => void): void {
		this.#order += 1;
		this.#timers.push({ at: this.#now + delayMs, order: this.#order, run });
	}

	sleep(delayMs: number): Promise<void> {
		return new Promise((resolve) => {
			this.after(delayMs, resolve);
		});
	}

	/** Move time forward, settling all pending work at every moment something is due. */
	async advance(byMs: number): Promise<void> {
		const end = this.#now + byMs;
		await settle();
		for (let timer = this.#takeDue(end); timer !== undefined; timer = this.#takeDue(end)) {
			this.#now = timer.at;
			timer.run();
			await settle();
		}
		this.#now = end;
	}

	#takeDue(end: number): Timer | undefined {
		let next: Timer | undefined;
		for (const timer of this.#timers) {
			if (timer.at > end) continue;
			if (
				next === undefined ||
				timer.at < next.at ||
				(timer.at === next.at && timer.order < next.order)
			) {
				next = timer;
			}
		}
		if (next !== undefined) {
			const taken = next;
			this.#timers = this.#timers.filter((timer) => timer !== taken);
		}
		return next;
	}
}
