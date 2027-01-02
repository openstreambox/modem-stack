// Recovery budget — the bounded-attempts / cooldown / loop-stop circuit breaker.
//
// A permanently-broken modem must not be recovered forever. The budget caps how many
// attempts may fire within a cooldown window; once the cap is spent it latches the
// modem `degraded` (the loop-stop), and no further attempt is allowed until an
// explicit reset. A recovery that succeeds keeps its attempt count until the modem
// stays healthy for `stabilityWindowMs`, so a modem that briefly reconnects and
// breaks again still trips the loop-stop. This module is a PURE reducer: it owns no
// clock and mutates nothing — the caller supplies `now` and stores the returned next
// state.

import type { EpochMillis } from '../domain';

/**
 * Recovery budget. `maxAttempts` recovery attempts are allowed before the loop-stop
 * engages; two attempts sooner than `cooldownMs` apart are refused (cooldown).
 * After a successful recovery, the attempt count clears once the modem stays healthy
 * for `stabilityWindowMs` (defaults to 10 minutes; set to 0 to clear immediately).
 */
export interface RecoveryBudget {
	readonly maxAttempts: number;
	readonly cooldownMs: number;
	readonly stabilityWindowMs?: number;
}

const DEFAULT_STABILITY_WINDOW_MS = 10 * 60_000;

/** The Phase-A default: two attempts, 30s cooldown, 10m stability window. */
export const DEFAULT_RECOVERY_BUDGET: RecoveryBudget = {
	maxAttempts: 2,
	cooldownMs: 30_000,
	stabilityWindowMs: DEFAULT_STABILITY_WINDOW_MS,
};

/**
 * Per-modem budget bookkeeping. `degraded` is a LATCH: once the loop-stop fires it
 * stays set until an explicit `markRecovered`, so a flapping modem is left degraded
 * rather than retried forever. `recoveredAt` records when the last successful
 * recovery happened so its attempts only clear after `stabilityWindowMs`.
 */
export interface RecoveryBudgetState {
	readonly attempts: number;
	readonly degraded: boolean;
	readonly lastAttemptAt?: EpochMillis;
	readonly recoveredAt?: EpochMillis;
}

/** A fresh, un-attempted budget state. */
export const INITIAL_BUDGET_STATE: RecoveryBudgetState = {
	attempts: 0,
	degraded: false,
};

/** The verdict on whether a recovery attempt may proceed, plus the next state. */
export type BudgetDecision =
	| { readonly kind: 'proceed'; readonly state: RecoveryBudgetState }
	| {
			readonly kind: 'cooldown';
			readonly state: RecoveryBudgetState;
			readonly retryAfter: EpochMillis;
	  }
	| { readonly kind: 'loop-stop'; readonly state: RecoveryBudgetState };

function resolveStabilityWindowMs(budget: RecoveryBudget): number {
	return budget.stabilityWindowMs ?? DEFAULT_STABILITY_WINDOW_MS;
}

/**
 * Expire a pending post-recovery attempt count once the modem has remained healthy
 * for at least `stabilityWindowMs`. Never clears a latched `degraded` state or
 * attempts that never recovered.
 */
export function settleRecovery(
	state: RecoveryBudgetState,
	budget: RecoveryBudget,
	now: EpochMillis,
): RecoveryBudgetState {
	if (state.degraded || state.recoveredAt === undefined) {
		return state;
	}
	if (now - state.recoveredAt >= resolveStabilityWindowMs(budget)) {
		return INITIAL_BUDGET_STATE;
	}
	return state;
}

/**
 * Record that a recovery attempt restored health at `now`. Keeps the current attempt
 * count until `stabilityWindowMs` elapses without another fault (or clears at once
 * when `stabilityWindowMs <= 0`).
 */
export function recordRecovery(
	state: RecoveryBudgetState,
	budget: RecoveryBudget,
	now: EpochMillis,
): RecoveryBudgetState {
	if (state.degraded) {
		return state;
	}
	if (resolveStabilityWindowMs(budget) <= 0) {
		return INITIAL_BUDGET_STATE;
	}
	return { ...state, degraded: false, recoveredAt: now };
}

/**
 * Decide whether a recovery attempt may proceed at `now`, returning the NEXT state:
 *   - already `degraded`            → loop-stop (latched; zero further attempts)
 *   - sustained health past window  → prior recovered attempts expire first
 *   - within `cooldownMs` of last   → cooldown  (refused; attempts NOT incremented)
 *   - budget already spent          → loop-stop (latch `degraded`)
 *   - otherwise                     → proceed   (attempts + 1; stamp `lastAttemptAt`)
 */
export function beginAttempt(
	state: RecoveryBudgetState,
	budget: RecoveryBudget,
	now: EpochMillis,
): BudgetDecision {
	const current = settleRecovery(state, budget, now);
	if (current.degraded) {
		return { kind: 'loop-stop', state: current };
	}
	if (current.lastAttemptAt !== undefined && now - current.lastAttemptAt < budget.cooldownMs) {
		const retryAfter = (current.lastAttemptAt + budget.cooldownMs) as EpochMillis;
		return { kind: 'cooldown', state: current, retryAfter };
	}
	if (current.attempts >= budget.maxAttempts) {
		return {
			kind: 'loop-stop',
			state: {
				attempts: current.attempts,
				degraded: true,
				...(current.lastAttemptAt !== undefined ? { lastAttemptAt: current.lastAttemptAt } : {}),
			},
		};
	}
	return {
		kind: 'proceed',
		state: { attempts: current.attempts + 1, degraded: false, lastAttemptAt: now },
	};
}

/** Explicitly clear the counter and the degraded latch. */
export function markRecovered(): RecoveryBudgetState {
	return INITIAL_BUDGET_STATE;
}
