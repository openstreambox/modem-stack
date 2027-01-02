// A box with several modems on ONE ModemManager, and what each action does to them.
//
// REAL here: ModemManager's object model, method calls and signals (`FakeMmTransport`). A
// recovery step therefore has to reach a modem the way it does on a box: by an object path
// that changes every time the modem restarts.
//
// SIMULATED: time, USB, the data links, and how long each model is away. Those times were
// measured on a bench with a good signal. They decide WHEN something happens in here and
// promise nothing about a modem in the field.
//
// NOT COVERED: modems that disturb each other through a shared supply, a USB hub or the
// radio. No simulation shows that; it takes the hardware.

import { MODEM_IFACE } from '../../src/backend/constants';
import type { MethodCall, MethodReply } from '../../src/transport';
import { FakeMmTransport } from '../conformance';
import { modemPath } from '../fake-mm/object-model';
import { VirtualClock } from './virtual-clock';

/** How one modem model answers `Reset()`. Times count from the moment it leaves USB. */
export type ModemProfile =
	| { readonly model: string; readonly reset: 'unsupported' }
	| {
			readonly model: string;
			readonly reset: 'restarts';
			/** Driver bound again. ModemManager is taken to list it at that moment. */
			readonly listedAfterMs: number;
			/** Connected again and carrying data. */
			readonly connectedAfterMs: number;
	  };

export const RM520N_GL = {
	model: 'RM520N-GL',
	reset: 'restarts',
	listedAfterMs: 12_300,
	connectedAfterMs: 47_000,
} as const satisfies ModemProfile;

export const DW5821E = {
	model: 'DW5821e',
	reset: 'restarts',
	listedAfterMs: 10_300,
	connectedAfterMs: 29_000,
} as const satisfies ModemProfile;

/** ModemManager answers `Unsupported`, so no rung of the ladder can restart this one. */
export const FM350_GL = { model: 'FM350-GL', reset: 'unsupported' } as const satisfies ModemProfile;

/** Where a modem sits. A labelled slot and a plain USB port get different stable keys. */
export type Port = { readonly slotUid: string } | { readonly physdev: string };

/** What a broken modem does about a reset. */
export type Fault =
	| { readonly kind: 'cured-by-reset' }
	/** Works after the reset, then breaks again. */
	| { readonly kind: 'cured-for'; readonly ms: number }
	| { readonly kind: 'still-broken-after-reset' }
	| { readonly kind: 'gone-after-reset' }
	/** Answers no call at all; each one runs into the D-Bus timeout. */
	| { readonly kind: 'silent' };

export interface Action {
	readonly at: number;
	readonly what: 'reconnect' | 'disable' | 'enable' | 'reset';
}

/** A stretch without data. `to` is missing while it lasts. */
export interface Outage {
	readonly from: number;
	to?: number;
	readonly cause: 'fault' | Action['what'] | 'modemmanager-restart';
}

export const CALL_TIMEOUT_MS = 25_000;
const RECONNECT_MS = 3_000;
/** NetworkManager trying to connect a modem that cannot, until it gives up. */
const FAILED_CONNECT_MS = 10_000;

/** `MMModemState` codes. */
const FAILED = -1;
const DISABLED = 3;
const REGISTERED = 8;
const CONNECTED = 11;

export class SimulatedModem {
	/** Everything that was done TO this modem, whoever asked for it. */
	readonly actions: Action[] = [];
	readonly outages: Outage[] = [];
	readonly stableKey: string;
	index: number | undefined;
	state = CONNECTED;
	fault: Fault | undefined;
	/** Bumped by every event, so that a superseded timer finds out and does nothing. */
	generation = 0;
	#open: Outage | undefined;

	constructor(
		readonly profile: ModemProfile,
		readonly port: Port,
		readonly serial: number,
	) {
		this.stableKey = 'slotUid' in port ? `slot:${port.slotUid}` : `physdev:${port.physdev}`;
	}

	get carriesData(): boolean {
		return this.#open === undefined;
	}

	linkDown(from: number, cause: Outage['cause']): void {
		if (this.#open !== undefined) return;
		this.#open = { from, cause };
		this.outages.push(this.#open);
	}

	linkUp(to: number): void {
		if (this.#open === undefined) return;
		this.#open.to = to;
		this.#open = undefined;
	}
}

export class SimulatedBox extends FakeMmTransport {
	readonly clock = new VirtualClock();
	readonly modems: SimulatedModem[] = [];
	#nextIndex = 0;
	#daemon = 42;

	plugIn(profile: ModemProfile, port: Port): SimulatedModem {
		const modem = new SimulatedModem(profile, port, this.modems.length);
		this.modems.push(modem);
		this.#list(modem, CONNECTED);
		return modem;
	}

	break(modem: SimulatedModem, fault: Fault): void {
		modem.generation += 1;
		modem.fault = fault;
		modem.linkDown(this.clock.now, 'fault');
		this.#report(modem, FAILED);
	}

	/**
	 * Restart the daemon. Every modem loses its connection, and the paths are handed out
	 * again from zero in the order the modems are found, so an old path can now name a
	 * different modem.
	 */
	restartModemManager(foundInOrder: readonly SimulatedModem[]): void {
		this.takeOverAs('');
		for (const modem of foundInOrder) this.#unlist(modem);
		this.#nextIndex = 0;
		for (const modem of foundInOrder) {
			modem.generation += 1;
			const broken = modem.fault !== undefined;
			this.#list(modem, broken ? FAILED : REGISTERED);
			modem.linkDown(this.clock.now, 'modemmanager-restart');
			if (!broken) this.#connectAfter(modem, RECONNECT_MS);
		}
		this.#daemon += 1;
		this.takeOverAs(`:1.${this.#daemon}`);
	}

	/** NetworkManager: take ONE modem's connection down and bring it up again. */
	async reconnect(modem: SimulatedModem): Promise<boolean> {
		this.#record(modem, 'reconnect');
		modem.linkDown(this.clock.now, 'reconnect');
		if (modem.fault !== undefined || modem.index === undefined) {
			await this.clock.sleep(FAILED_CONNECT_MS);
			return false;
		}
		this.#connectAfter(modem, RECONNECT_MS);
		await this.clock.sleep(RECONNECT_MS);
		return true;
	}

	override async callMethod(call: MethodCall): Promise<MethodReply> {
		const disruptive = call.member === 'Enable' || call.member === 'Reset';
		if (call.interface !== MODEM_IFACE || !disruptive) return super.callMethod(call);

		const modem = this.modems.find(
			(each) => each.index !== undefined && modemPath(each.index) === call.path,
		);
		if (modem === undefined) throw new Error(`UnknownObject: no modem at ${call.path}`);

		const enable = call.args?.[0] === true;
		this.#record(modem, call.member === 'Reset' ? 'reset' : enable ? 'enable' : 'disable');
		if (modem.fault?.kind === 'silent') {
			await this.clock.sleep(CALL_TIMEOUT_MS);
			throw new Error('Timeout: the modem did not answer');
		}
		if (call.member === 'Reset') this.#reset(modem);
		else this.#setEnabled(modem, enable);
		return { signature: '', body: [] };
	}

	#setEnabled(modem: SimulatedModem, enable: boolean): void {
		if (modem.fault !== undefined) throw new Error('WrongState: the modem is in failed state');
		if (enable) {
			this.#report(modem, REGISTERED);
			this.#connectAfter(modem, RECONNECT_MS);
			return;
		}
		modem.generation += 1;
		modem.linkDown(this.clock.now, 'disable');
		this.#report(modem, DISABLED);
	}

	#reset(modem: SimulatedModem): void {
		const { profile, fault } = modem;
		if (profile.reset === 'unsupported') throw new Error('Unsupported: operation not supported');

		modem.generation += 1;
		modem.linkDown(this.clock.now, 'reset');
		this.#unlist(modem);
		if (fault?.kind === 'gone-after-reset') return;

		const stillBroken = fault?.kind === 'still-broken-after-reset';
		if (!stillBroken) modem.fault = undefined;
		this.#afterUnlessSuperseded(modem, profile.listedAfterMs, () => {
			this.#list(modem, stillBroken ? FAILED : REGISTERED);
		});
		if (stillBroken) return;
		this.#connectAfter(modem, profile.connectedAfterMs);
		if (fault?.kind === 'cured-for') {
			this.#afterUnlessSuperseded(modem, profile.connectedAfterMs + fault.ms, () => {
				this.break(modem, fault);
			});
		}
	}

	#connectAfter(modem: SimulatedModem, delayMs: number): void {
		this.#afterUnlessSuperseded(modem, delayMs, () => {
			this.#report(modem, CONNECTED);
			modem.linkUp(this.clock.now);
		});
	}

	#afterUnlessSuperseded(modem: SimulatedModem, delayMs: number, run: () => void): void {
		const { generation } = modem;
		this.clock.after(delayMs, () => {
			if (modem.generation === generation) run();
		});
	}

	#record(modem: SimulatedModem, what: Action['what']): void {
		modem.actions.push({ at: this.clock.now, what });
	}

	#list(modem: SimulatedModem, state: number): void {
		modem.index = this.#nextIndex;
		this.#nextIndex += 1;
		this.#report(modem, state);
	}

	#unlist(modem: SimulatedModem): void {
		if (modem.index === undefined) return;
		this.removeModem(modem.index);
		modem.index = undefined;
	}

	/** Publish the modem under its current path, as ModemManager does for a new object. */
	#report(modem: SimulatedModem, state: number): void {
		modem.state = state;
		if (modem.index === undefined) return;
		const physdev =
			'physdev' in modem.port ? modem.port.physdev : `/sys/devices/test/${modem.port.slotUid}`;
		this.addModem({
			index: modem.index,
			model: modem.profile.model,
			equipmentId: `35000000000010${modem.serial}`,
			device: 'slotUid' in modem.port ? modem.port.slotUid : physdev,
			physdev,
			state,
			sims: [
				{
					index: modem.serial,
					iccid: `890000000000000010${modem.serial}`,
					imsi: `00101000000010${modem.serial}`,
				},
			],
		});
	}
}
