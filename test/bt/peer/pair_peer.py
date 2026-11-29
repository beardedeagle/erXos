# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
"""The pairing window's peer (docs/design-bluetooth.md, "On QEMU against Bumble", stage 4).

Started by the Bluetooth suite's harness (tools/lib/erx/bt_pair_peer.rb) on Bumble's
second controller, standard input closed:

  pair_peer.py --io keyboard|none [--no-sc] [--copied] --address ADDRESS
               --address-type random --keystore FILE [--subscribe] TRANSPORT
  pair_peer.py --reconnect --address ADDRESS --address-type random
               --keystore FILE [--subscribe] TRANSPORT
  pair_peer.py --stranger|--copier --address ADDRESS --address-type random
               --keystore FILE TRANSPORT

TRANSPORT is tcp-client:127.0.0.1:PORT. ADDRESS is the peer's own static random
address and FILE its Bumble key store (bumble/keys.py, JsonKeyStore), both explicit so
that a reconnection reuses them and a copied-address peer reuses the address alone.

The peer talks to the harness over two pipes the harness owns, never over its standard
input: it reads control lines on fd 3 and writes event lines on fd 4. Every line is
printable ASCII ending in a newline, at most --line-max octets with it, a bound the
harness passes so both sides take it from one place.

  control (harness to peer)      event (peer to harness)
  pair                           ready
  passkey DDDDDD                 paired LEVEL
  read                           encrypted LEVEL
  end                            refused NAME
                                 read LEVEL
                                 subscribed
                                 disconnected CODE
                                 passed | failed REASON

The peer scans for the first connectable advertiser, connects and discovers bondcheck,
which fails on any device but erXos. On Bumble's local link erXos's controller is the
only other device; neither a service UUID nor the name would do, since bondcheck runs
no handler and so is never advertised, and Bumble's controller sends no scan response,
where erXos puts its name. Pairing (--io): it reads bondcheck's three values, each of which must answer
Insufficient Authentication, says `ready`, and then takes the harness's lines in turn.
At each `pair` it pairs with Secure Connections and bonding, MITM under keyboard,
taking the passkey from the harness's `passkey` line, and once the link is encrypted
says `paired LEVEL`; a pairing that ends in Pairing Failed, sent by erXos or by Bumble's
own Security Manager, says `refused NAME`, NAME Bumble's name of the reason
(bumble/smp.py, ErrorCode), and leaves the link up for the next line, as erXos's
refusals before a key do. --no-sc leaves the Secure Connections flag out of the request,
a legacy pairing, which erXos refuses. --copied says the peer's address is a bonded
peer's and its key store empty: erXos resolves the link to that bond, whose key the link
does not hold, so the first reads answer Insufficient Encryption instead.
Reading `bonded` waits for erXos's store to keep the bond, which the window's `bonded`
line shows, so the harness sends `read` only then; the peer reads the three again,
which must answer as the link's level allows (READABLE), and says `read LEVEL`.
Reconnection (--reconnect): it says `ready`, waits for erXos's Security Request, and
answers it by encrypting with the key its store kept, never by pairing: it refuses
every pairing and fails if one starts. Once encrypted it says `encrypted LEVEL`, and at
`read` reads the three as the kept key's level allows and Service Changed's configuration,
which must read as the bond kept it, unconfigured, since no peer of the cell configures it
but the copier, which is refused, and says `read LEVEL`. With --subscribe it then subscribes to
nus tx's notifications and says `subscribed` once the subscription's Write Response
has come. A stranger (--stranger) and a copier (--copier) never pair and never encrypt:
the stranger, whose bond erXos has forgotten, says `ready` and at `read` reads the three,
each answering Insufficient Authentication, not Insufficient Encryption, which shows its
address no longer resolves to a bond (erx_gatt_gate:check/2), and says `read none`; the copier, a device
with a bonded peer's address and an empty key store, says `ready` and at `read` writes
Service Changed's configuration, which must be refused with Insufficient Encryption, and
says `read none`. Every peer holds the link until `end`, then disconnects unless erXos
ended the link first, says `passed` and exits 0.

Any failure says `failed REASON` and exits 1; REASON names levels, counts and Bumble's
error names, never the radio's bytes. A link that ends before `end` says
`disconnected CODE`, the HCI reason. Every wait of the peer's own is bounded; Bumble's
request timers bound the transport's, discovery's and power-on's, and the harness's
deadline the whole run.
"""

import argparse
import asyncio
import os
import re
import sys

from bumble.core import UUID, BaseBumbleError, ProtocolError
from bumble.device import Device, Peer
from bumble.gatt import (GATT_CLIENT_CHARACTERISTIC_CONFIGURATION_DESCRIPTOR, GATT_GENERIC_ATTRIBUTE_SERVICE,
                         GATT_SERVICE_CHANGED_CHARACTERISTIC)
from bumble.hci import Address, OwnAddressType
from bumble.keys import JsonKeyStore
from bumble.pairing import PairingConfig, PairingDelegate
from bumble.transport import open_transport

NUS = UUID('6e400001-b5a3-f393-e0a9-e50e24dcca9e')
TX = UUID('6e400003-b5a3-f393-e0a9-e50e24dcca9e')
# abi/gatt/bondcheck.txt: three constants, each its own level's name in ASCII.
BONDCHECK = UUID('eb417d8e-58b1-4f45-b9f5-e9e24e229b0f')
CHARACTERISTICS = (
    ('encrypted', UUID('eb417d8f-58b1-4f45-b9f5-e9e24e229b0f')),
    ('authenticated', UUID('eb417d90-58b1-4f45-b9f5-e9e24e229b0f')),
    ('bonded', UUID('eb417d91-58b1-4f45-b9f5-e9e24e229b0f')),
)
# The characteristics a link reads at each level; every other answers Insufficient
# Authentication. `none` is a link with no key.
READABLE = {
    'none': frozenset(),
    'unauthenticated': frozenset({'encrypted'}),
    'authenticated': frozenset({'encrypted', 'authenticated', 'bonded'}),
}
REFUSED = 'INSUFFICIENT_AUTHENTICATION'
# A read on a link erXos resolved to a bond whose key it does not hold
# (erx_gatt_gate:check/2), and a configuration write on a link whose key is not yet in use
# (erx_gatt_server's write_level).
UNENCRYPTED = 'INSUFFICIENT_ENCRYPTION'
# Service Changed's configuration: indications (Part G, 3.3.3.3), and none.
INDICATE = bytes([2, 0])
UNCONFIGURED = bytes([0, 0])

CONTROL_FD = 3
EVENT_FD = 4
FAILED = 'failed '
PASSKEY = re.compile(rb'passkey ([0-9]{6})\n')

MAX_REPORTS = 256
# A restarted Bluetooth domain advertises again within its restart.
SCAN_SECONDS = 60
CONNECT_SECONDS = 30
READ_SECONDS = 10
# The window's longest wait (bt_pair_wait_max) and SMP's 30 s timer, with a margin.
PAIR_SECONDS = 120
SECURITY_SECONDS = 30
# The harness's longest gap between two control lines: a console step and its check.
CONTROL_SECONDS = 300


class Failed(Exception):
    """The run's one failure path: what went wrong, in levels, counts and names."""


class Channel:
    """The harness's two pipes: control lines read from CONTROL_FD, events written to EVENT_FD."""

    def __init__(self, reader, line_max):
        self.reader = reader
        self.line_max = line_max

    @classmethod
    async def open(cls, line_max):
        reader = asyncio.StreamReader(limit=line_max)
        pipe = os.fdopen(CONTROL_FD, 'rb', buffering=0)
        await asyncio.get_running_loop().connect_read_pipe(lambda: asyncio.StreamReaderProtocol(reader), pipe)
        return cls(reader, line_max)

    def say(self, line):
        # At most line_max octets, under PIPE_BUF, so the write is whole.
        data = (line + '\n').encode('ascii')
        if len(data) > self.line_max:
            raise ValueError('an event line over the line bound')
        os.write(EVENT_FD, data)

    def fail(self, text):
        """`failed REASON`, REASON text with every octet outside printable ASCII made `?`
        and cut to fit the line."""
        printable = ''.join(c if ' ' <= c <= '~' else '?' for c in text) or '?'
        self.say(FAILED + printable[:self.line_max - len(FAILED) - 1])

    async def hear(self):
        try:
            line = await asyncio.wait_for(self.reader.readline(), CONTROL_SECONDS)
        except asyncio.TimeoutError:
            raise Failed(f'no control line within {CONTROL_SECONDS} s') from None
        except ValueError:
            raise Failed(f'a control line over {self.line_max} octets') from None
        if not line.endswith(b'\n'):
            raise Failed('the harness closed its control pipe')
        return line

    async def expect(self, word):
        line = await self.hear()
        if line != word + b'\n':
            raise Failed(f'a control line of {len(line)} octets where {word.decode()} was due')

    async def passkey(self):
        line = await self.hear()
        match = PASSKEY.fullmatch(line)
        if match is None:
            raise Failed(f'a control line of {len(line)} octets where a passkey was due')
        return int(match.group(1))


class Keyboard(PairingDelegate):
    """Passkey Entry's keyboard: the number is the harness's `passkey` line. A failure to
    get it is kept, since Bumble's SMP task would swallow it, and answered negatively."""

    def __init__(self, channel):
        super().__init__(io_capability=PairingDelegate.KEYBOARD_INPUT_ONLY)
        self.channel = channel
        self.fault = None

    async def get_number(self):
        try:
            return await self.channel.passkey()
        except Failed as failure:
            self.fault = failure
            return None


class Refusing(PairingDelegate):
    """The delegate of a reconnection, a stranger and a copier: it accepts no pairing and
    enters no number."""

    async def accept(self):
        return False

    async def get_number(self):
        return None


class Link:
    """What the connection reports: its end, said to the harness at once unless the peer
    is ending it itself (ending), whether it has ended (down), erXos's Security Request and
    any pairing that starts on it."""

    def __init__(self, connection, channel):
        self.security_request = asyncio.Event()
        self.pairing_started = False
        self.ending = False
        self.down = False
        connection.on('disconnection', lambda reason: self.ended(channel, reason))
        connection.on('security_request', lambda _auth_req: self.security_request.set())
        connection.on('pairing_start', self.started)

    def started(self):
        self.pairing_started = True

    def ended(self, channel, reason):
        self.down = True
        if not self.ending:
            channel.say(f'disconnected {int(reason)}')


async def advertiser(device):
    """The address of the first connectable advertiser among MAX_REPORTS."""
    found = asyncio.get_running_loop().create_future()
    seen = 0

    def report(advertisement):
        nonlocal seen
        if found.done():
            return
        seen += 1
        if advertisement.is_connectable:
            found.set_result(advertisement.address)
        elif seen >= MAX_REPORTS:
            found.set_exception(Failed(f'no connectable advertiser in {seen} reports'))

    device.on('advertisement', report)
    await device.start_scanning(active=False, filter_duplicates=True)
    try:
        return await asyncio.wait_for(found, SCAN_SECONDS)
    except asyncio.TimeoutError:
        raise Failed(f'no connectable advertiser within {SCAN_SECONDS} s') from None
    finally:
        await device.stop_scanning()


async def one_service(peer, uuid, name):
    services = await peer.discover_service(uuid)
    if len(services) != 1:
        raise Failed(f'{len(services)} services {name}')
    await peer.discover_characteristics(service=services[0])
    return services[0]


def one_characteristic(service, uuid, name):
    found = service.get_characteristics_by_uuid(uuid)
    if len(found) != 1:
        raise Failed(f'{len(found)} characteristics {name}')
    return found[0]


async def bondcheck(peer):
    service = await one_service(peer, BONDCHECK, 'bondcheck')
    return [(name, one_characteristic(service, uuid, name)) for name, uuid in CHARACTERISTICS]


async def reads(peer, characteristics, level, refused=REFUSED):
    """Each of bondcheck's values reads as level allows: its own name where READABLE
    lists it, refused (Insufficient Authentication unless named) elsewhere."""
    for name, characteristic in characteristics:
        readable = name in READABLE[level]
        try:
            value = await asyncio.wait_for(peer.read_value(characteristic), READ_SECONDS)
        except ProtocolError as error:
            if readable or error.error_name != refused:
                raise Failed(f'{name} answered {error.error_name} at level {level}') from None
            continue
        if not readable:
            raise Failed(f'{name} read {len(value)} octets at level {level}')
        if bytes(value) != name.encode('ascii'):
            raise Failed(f'{name} read {len(value)} octets, not its value, at level {level}')


def level_of(connection):
    if not connection.is_encrypted:
        return 'none'
    return 'authenticated' if connection.authenticated else 'unauthenticated'


async def pair(connection, delegate, expected):
    try:
        await asyncio.wait_for(connection.pair(), PAIR_SECONDS)
    except (ProtocolError, asyncio.TimeoutError, asyncio.CancelledError):
        if getattr(delegate, 'fault', None) is not None:
            raise delegate.fault from None
        raise
    level = level_of(connection)
    if level != expected:
        raise Failed(f'the pairing made a {level} link, not {expected}')
    return level


async def pairings(channel, connection, delegate, expected):
    """The harness's lines after `ready` up to `read` or `end`: each `pair` a pairing, said
    as `paired LEVEL`, or `refused NAME` when it ended in Pairing Failed. Answers the level
    the link has when `read` comes, which must be a pairing's, or None at `end`."""
    level = 'none'
    while (line := await channel.hear()) != b'read\n':
        if line == b'end\n':
            return None
        if line != b'pair\n':
            raise Failed(f'a control line of {len(line)} octets where pair, read or end was due')
        try:
            level = await pair(connection, delegate, expected)
        except ProtocolError as error:
            if error.error_namespace != 'smp':
                raise
            channel.say(f'refused {error.error_name}')
            continue
        channel.say(f'paired {level}')
    if level == 'none':
        raise Failed('read came before any pairing made a key')
    return level


async def reconnect(connection, link):
    try:
        await asyncio.wait_for(link.security_request.wait(), SECURITY_SECONDS)
    except asyncio.TimeoutError:
        raise Failed(f'no Security Request within {SECURITY_SECONDS} s') from None
    try:
        await asyncio.wait_for(connection.encrypt(), PAIR_SECONDS)
    except ProtocolError as error:
        raise Failed(f'the encryption with the kept key failed: {error.error_name}') from None
    if link.pairing_started:
        raise Failed('a pairing started on the reconnection')
    level = level_of(connection)
    if level == 'none':
        raise Failed('the link is not encrypted after its encryption')
    return level


async def service_changed(peer):
    """Service Changed's configuration descriptor in erXos's GATT service."""
    service = await one_service(peer, GATT_GENERIC_ATTRIBUTE_SERVICE, 'gatt')
    characteristic = one_characteristic(service, GATT_SERVICE_CHANGED_CHARACTERISTIC, 'service changed')
    await peer.discover_descriptors(characteristic)
    descriptor = characteristic.get_descriptor(GATT_CLIENT_CHARACTERISTIC_CONFIGURATION_DESCRIPTOR)
    if descriptor is None:
        raise Failed('service changed has no configuration')
    return descriptor


async def configuration_kept(peer):
    """Service Changed's configuration reads unconfigured, as the bond kept it."""
    value = await asyncio.wait_for(peer.read_value(await service_changed(peer)), READ_SECONDS)
    if bytes(value) != UNCONFIGURED:
        raise Failed(f'service changed configuration read {len(value)} octets other than unconfigured')


async def configuration_refused(peer):
    """A write of Service Changed's configuration on a link with no key in use is
    refused with Insufficient Encryption."""
    descriptor = await service_changed(peer)
    try:
        await asyncio.wait_for(peer.write_value(descriptor, INDICATE, with_response=True), READ_SECONDS)
    except ProtocolError as error:
        if error.error_name != UNENCRYPTED:
            raise Failed(f'service changed configuration answered {error.error_name}') from None
        return
    raise Failed('service changed configuration written on a link with no key in use')


async def subscribe(peer):
    service = await one_service(peer, NUS, 'nus')
    # Bumble's subscribe returns once the configuration's Write Response has come.
    await peer.subscribe(one_characteristic(service, TX, 'tx'), lambda _value: None)


async def run(args, channel):
    async with await open_transport(args.transport) as hci:
        device = Device.with_hci('pair-peer', Address(args.address, Address.RANDOM_DEVICE_ADDRESS), hci.source, hci.sink)
        device.keystore = JsonKeyStore(None, args.keystore)
        if args.reconnect or args.stranger or args.copier:
            delegate = Refusing()
        elif args.io == 'keyboard':
            delegate = Keyboard(channel)
        else:
            delegate = PairingDelegate(io_capability=PairingDelegate.NO_OUTPUT_NO_INPUT)
        # The identity the peer distributes is its static random address, whatever public
        # address its controller may have, so the bond names the address the harness gave.
        device.pairing_config_factory = lambda _connection: PairingConfig(
            sc=not args.no_sc, mitm=args.io == 'keyboard', bonding=True, delegate=delegate,
            identity_address_type=PairingConfig.AddressType.RANDOM)
        await device.power_on()
        address = await advertiser(device)
        connection = await asyncio.wait_for(device.connect(address, own_address_type=OwnAddressType.RANDOM),
                                            CONNECT_SECONDS)
        link = Link(connection, channel)
        peer = Peer(connection)
        characteristics = await bondcheck(peer)
        if args.reconnect:
            channel.say('ready')
            level = await reconnect(connection, link)
            channel.say(f'encrypted {level}')
            await channel.expect(b'read')
        elif args.stranger or args.copier:
            channel.say('ready')
            level = 'none'
            await channel.expect(b'read')
        else:
            await reads(peer, characteristics, 'none', UNENCRYPTED if args.copied else REFUSED)
            channel.say('ready')
            level = await pairings(channel, connection, delegate,
                                   'authenticated' if args.io == 'keyboard' else 'unauthenticated')
        # A pairing run whose every pairing was refused ends at `end`, with nothing to read.
        if level is not None:
            if args.copier:
                await configuration_refused(peer)
            else:
                await reads(peer, characteristics, level)
            if args.reconnect:
                await configuration_kept(peer)
            channel.say(f'read {level}')
            if args.subscribe:
                await subscribe(peer)
                channel.say('subscribed')
            await channel.expect(b'end')
        if link.pairing_started and not args.io:
            raise Failed('a pairing started on a link that must not pair')
        if not link.down:
            link.ending = True
            await asyncio.wait_for(connection.disconnect(), CONNECT_SECONDS)


async def session(args):
    channel = await Channel.open(args.line_max)
    try:
        await run(args, channel)
    except Failed as failure:
        channel.fail(str(failure) or type(failure).__name__)
        return 1
    except ProtocolError as error:
        # Bumble's name for the ATT, SMP or HCI error code the radio answered.
        channel.fail(f'the radio answered {error.error_name}')
        return 1
    except asyncio.CancelledError:
        # Bumble cancels a wait on a connection when the link ends (cancel_on_disconnection).
        channel.fail('the link ended during a step')
        return 1
    except (asyncio.TimeoutError, ConnectionError, BaseBumbleError) as error:
        channel.fail(type(error).__name__)
        return 1
    channel.say('passed')
    return 0


def arguments(argv):
    parser = argparse.ArgumentParser(prog='pair_peer.py')
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument('--io', choices=('keyboard', 'none'))
    mode.add_argument('--reconnect', action='store_true')
    mode.add_argument('--stranger', action='store_true')
    mode.add_argument('--copier', action='store_true')
    parser.add_argument('--no-sc', action='store_true')
    parser.add_argument('--copied', action='store_true')
    parser.add_argument('--address', required=True)
    # The peer sets only its own static random address (Bumble's Device.with_hci); a public
    # address belongs to its controller. The type is still stated, never implied.
    parser.add_argument('--address-type', required=True, choices=('random',))
    parser.add_argument('--keystore', required=True)
    parser.add_argument('--subscribe', action='store_true')
    parser.add_argument('--line-max', required=True, type=int, choices=range(32, 513), metavar='OCTETS')
    parser.add_argument('transport')
    args = parser.parse_args(argv[1:])
    if args.io is None and (args.no_sc or args.copied):
        parser.error('--no-sc and --copied belong to a pairing (--io), not to a peer that does not pair')
    if not re.fullmatch(r'(?:[0-9A-F]{2}:){5}[0-9A-F]{2}', args.address) or int(args.address[:2], 16) & 0xC0 != 0xC0:
        parser.error('--address must be a static random address, AA:BB:CC:DD:EE:FF with its top two bits set')
    if not args.transport.startswith('tcp-client:127.0.0.1:'):
        parser.error('TRANSPORT must be tcp-client:127.0.0.1:PORT')
    return args


def main(argv):
    return asyncio.run(session(arguments(argv)))


if __name__ == '__main__':
    sys.exit(main(sys.argv))
