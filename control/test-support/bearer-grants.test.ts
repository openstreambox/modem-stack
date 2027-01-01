// What a mobile network grants, as ModemManager reports it: IPv6 only, asked for
// or not, and a new bearer with another prefix. The observer must keep the modem
// through all of it. Needs a session bus: `dbus-run-session -- bun test`.

import { afterEach, describe, expect, test } from 'bun:test';
import { createMmDbusObserver, type MmDbusObserver } from '../src/backend';
import type { ObservationList } from '../src/ports';
import { createDbusTransport, type DbusTransport, type DbusVariant } from '../src/transport';
import {
	BEARER_IFACE,
	type BearerSpec,
	bearerPath,
	FakeModemManager,
	fetchManagedObjects,
	findInterface,
	findObject,
	propValue,
} from './fake-mm';
import { hasSessionBus, sessionBusAddress, warnSkippedWithoutBus } from './session-bus';

warnSkippedWithoutBus('granted bearers');

const IPV6_ONLY: BearerSpec = {
	interface: 'wwan0',
	ipType: 2,
	ip6: {
		method: 2,
		address: '2001:db8:1::10',
		prefix: 64,
		gateway: '2001:db8:1::1',
		dns1: '2001:db8::53',
		mtu: 1436,
	},
};

describe.skipIf(!hasSessionBus())('granted bearers', () => {
	let fake: FakeModemManager;
	let transport: DbusTransport;
	let observer: MmDbusObserver;

	afterEach(async () => {
		await observer.stop();
		await transport.disconnect();
		await fake.stop();
	});

	async function connected(bearer: BearerSpec): Promise<ObservationList> {
		const busAddress = sessionBusAddress();
		const sims = [
			{ index: 0, iccid: '8900000000000000001', imsi: '001010000000001', active: true },
		];
		fake = await FakeModemManager.start({
			busAddress,
			modems: [{ index: 0, state: 11, registrationState: 1, sims, bearer }],
		});
		transport = createDbusTransport({ busAddress });
		observer = createMmDbusObserver({ transport });
		return observer.start();
	}

	/** One property of a bearer, with its inner variants unpacked. */
	async function bearer(index: number, property: string): Promise<Record<string, unknown>> {
		const tree = await fetchManagedObjects(transport, fake.busName);
		const entries = propValue(findInterface(tree, bearerPath(index), BEARER_IFACE), property);
		return Object.fromEntries(
			(entries as unknown as [string, DbusVariant][]).map(([key, variant]) => [key, variant.value]),
		);
	}

	test('an IPv6-only grant has no IPv4 configuration and the modem reads as connected', async () => {
		const list = await connected(IPV6_ONLY);
		expect(await bearer(0, 'Ip4Config')).toEqual({ method: 0 });
		expect(await bearer(0, 'Ip6Config')).toEqual({ ...IPV6_ONLY.ip6 });
		expect(list.rows[0]?.mmState).toBe('connected');
	});

	test('a network may answer a dual-stack request with IPv6 only', async () => {
		await connected({ ...IPV6_ONLY, ipType: 4 });
		// The request stays visible, so a reader must look at what was granted.
		expect(await bearer(0, 'Properties')).toEqual({ 'ip-type': 4 });
		expect(await bearer(0, 'Ip4Config')).toEqual({ method: 0 });
		expect(await bearer(0, 'Ip6Config')).toMatchObject({ address: '2001:db8:1::10' });
	});

	test('a new bearer with another prefix keeps the modem and its identity', async () => {
		const before = await connected(IPV6_ONLY);
		const seen: ObservationList[] = [];
		observer.observe((list) => seen.push(list));

		fake.replaceBearer(0, 1, {
			...IPV6_ONLY,
			ip6: { method: 2, address: '2001:db8:2::10', prefix: 64 },
		});
		expect(await bearer(1, 'Ip6Config')).toMatchObject({ address: '2001:db8:2::10' });
		const tree = await fetchManagedObjects(transport, fake.busName);
		expect(findObject(tree, bearerPath(0))).toBeUndefined();

		const after = await observer.start();
		expect(after.rows.map((row) => [row.identity, row.presence])).toEqual(
			before.rows.map((row) => [row.identity, 'present']),
		);
		expect(seen.every((list) => list.rows.length === 1)).toBe(true);
	});
});
