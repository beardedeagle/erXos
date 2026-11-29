# Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
# SPDX-License-Identifier: BSD-2-Clause
"""The GATT peer of stages 1 and 2 (docs/design-bluetooth.md, "On QEMU against Bumble").

Started by the Bluetooth suite's harness (tools/lib/erx/bt_domain.rb, Serial) on
Bumble's second controller, standard input closed:

  gatt_peer.py scan --uuid UUID [--uuid UUID ...] TRANSPORT
  gatt_peer.py dump --table JSON TRANSPORT
  gatt_peer.py exchange --table JSON --service NAME --rx NAME --tx NAME
                        --check NAME --slow NAME --indicated NAME TRANSPORT

TRANSPORT is tcp-client:127.0.0.1:PORT. The harness derives every expected fact from
abi/gatt's declarations (Erx::GattDecl) and passes it: the advertised UUIDs, and the
table, {"name": NAME, "services": [SERVICE ...]}, NAME the GAP name the domain was
given and each SERVICE one the cell's grant names, {"name", "uuid", "characteristics":
[{"name", "uuid", "max", "access": {ACCESS: LEVEL}, "value": HEX or null}]}.

scan (stage 1): scans passively and prints each advertising report it sees, at most
MAX_REPORTS, to standard error as one JSON line (address, the 16- and 128-bit service
UUID lists), JSON's escapes keeping the radio's bytes off the terminal. It passes at
the first report whose complete lists hold every --uuid. The name is not looked for:
Bumble's controller reports each advertising PDU twice, as ADV_IND and as SCAN_RSP,
both with the advertising data (bumble/controller.py:1210-1225), so the scan response
data, which carry the name, never reach a peer; dump reads the name over GATT instead.

dump (stage 2): connects to the advertiser listing the first advertised service,
discovers every service, characteristic and descriptor, and checks the table: each
service and characteristic found once, each characteristic inside its service's
handles with its properties as its access declares and a Client Characteristic
Configuration exactly when it notifies or indicates; the GAP Device Name reads as the
name; each `open` read reads as its declared value, and each other read answers
Insufficient Authentication, the link carrying no key.

exchange (stage 2): connects, exchanges an MTU of MTU_ASKED, subscribes to tx and
writes rx with each write a GATT client makes but the signed one: a Write Request, a Write Command, a long write
(Prepare and Execute Write, which Bumble's write_value makes of a value over MTU - 3
octets), a write past rx's maximum, which must answer Prepare Queue Full and reach
no handler, and a last Write Request. The echo sends back what it is given, so the octets
back on tx show the handler saw each accepted write once, in order. Then, on the
exchange check's service (--check, abi/gatt/gattcheck.txt), it subscribes to the
indications of --indicated and writes it with a Write Request: the handler indicates
the value back and answers the write only once the indication is confirmed, which
Bumble's client does as each indication arrives, so the write must answer without an
error and exactly the value written must have been indicated, once. Last it sends two
Write Requests of --slow back to back, which ATT's sequential protocol forbids (Core 6.3
Vol 3 Part F, 3.3.2): the handler holds its answer to the first for a fixed time, so the
second always arrives while the first waits on it, and the link must end within
END_SECONDS (erx_gatt_server, "a second request before the first's response ends the
link").

Everything the radio sends is bounded before it is kept, as serial_peer.py bounds it,
but for a read, which Bumble's long read gathers whole under the run's deadline and the
peer then checks against READ_MAX.
The peer prints one line on standard output, `gatt passed MODE` or
`gatt failed REASON`, and exits 0 or 1; REASON names counts, offsets, UUIDs the
harness gave and error names, never the radio's bytes.
"""

import argparse
import asyncio
import json
import sys

from bumble.att import ATT_Write_Request, ErrorCode
from bumble.core import UUID, AdvertisingData, BaseBumbleError, ProtocolError
from bumble.device import Device, Peer
from bumble.gatt import (GATT_CLIENT_CHARACTERISTIC_CONFIGURATION_DESCRIPTOR, GATT_DEVICE_NAME_CHARACTERISTIC,
                         Characteristic)
from bumble.hci import Address
from bumble.transport import open_transport

# The peer's own address, a static random one, as Bumble's examples take; not the serial
# peer's, so the domain's log tells the two apart.
OWN_ADDRESS = 'F0:F1:F2:F3:F4:F6'
MAX_REPORTS = 256
SCAN_SECONDS = 30
CONNECT_SECONDS = 30
# The MTU exchange asks for and ATT's range (Core 6.3 Vol 3 Part F, 3.2.8 and 3.4.2.2).
MTU_ASKED = 100
MTU_MIN = 23
MTU_MAX = 517
# Every byte back after the last write's answer within this long, and the link's end
# after the two back-to-back requests.
DRAIN_SECONDS = 30
END_SECONDS = 30
# The longest value the peer keeps from a read: the longest a declaration may give.
READ_MAX = 512
PROPERTIES = {'read': Characteristic.Properties.READ,
              'write': Characteristic.Properties.WRITE,
              'write_without_response': Characteristic.Properties.WRITE_WITHOUT_RESPONSE,
              'notify': Characteristic.Properties.NOTIFY,
              'indicate': Characteristic.Properties.INDICATE}


class Failed(Exception):
    """The run's one failure path: what went wrong, in counts, offsets and given names."""


def report_line(advertisement):
    """One advertising report as a JSON line of ASCII, the radio's text escaped."""
    data = advertisement.data
    return json.dumps({'address': str(advertisement.address),
                       'uuids16': [str(u) for u in data.get(AdvertisingData.COMPLETE_LIST_OF_16_BIT_SERVICE_CLASS_UUIDS) or []],
                       'uuids128': [str(u) for u in data.get(AdvertisingData.COMPLETE_LIST_OF_128_BIT_SERVICE_CLASS_UUIDS) or []]},
                      ensure_ascii=True)


def lists(advertisement, uuids):
    """Whether the report's complete 16- and 128-bit lists hold every one of uuids."""
    data = advertisement.data
    listed = [*(data.get(AdvertisingData.COMPLETE_LIST_OF_16_BIT_SERVICE_CLASS_UUIDS) or []),
              *(data.get(AdvertisingData.COMPLETE_LIST_OF_128_BIT_SERVICE_CLASS_UUIDS) or [])]
    return all(uuid in listed for uuid in uuids)


async def advertiser(device, uuids, *, show):
    """The address of the first advertiser among MAX_REPORTS that lists every one of uuids."""
    found = asyncio.get_running_loop().create_future()
    seen = 0

    def report(advertisement):
        nonlocal seen
        if found.done():
            return
        seen += 1
        if show:
            print(report_line(advertisement), file=sys.stderr, flush=True)
        if lists(advertisement, uuids):
            found.set_result(advertisement.address)
        elif seen >= MAX_REPORTS:
            found.set_exception(Failed(f'no advertiser lists {" ".join(map(str, uuids))} in {seen} reports'))

    device.on('advertisement', report)
    await device.start_scanning(active=False, filter_duplicates=True)
    try:
        return await asyncio.wait_for(found, SCAN_SECONDS)
    except asyncio.TimeoutError:
        raise Failed(f'no advertiser lists {" ".join(map(str, uuids))} within {SCAN_SECONDS} s') from None
    finally:
        await device.stop_scanning()


def one(found, what):
    if len(found) != 1:
        raise Failed(f'{len(found)} {what}')
    return found[0]


async def read_bounded(characteristic):
    value = await characteristic.read_value()
    if len(value) > READ_MAX:
        raise Failed(f'a read of {characteristic.uuid} answered {len(value)} octets, over {READ_MAX}')
    return bytes(value)


def check_characteristic(service, proxy, expected):
    name = expected['name']
    if not service.handle < proxy.handle <= service.end_group_handle:
        raise Failed(f'{name} at handle {proxy.handle:#06x}, outside its service\'s '
                     f'{service.handle:#06x}..{service.end_group_handle:#06x}')
    properties = Characteristic.Properties(0)
    for access in expected['access']:
        properties |= PROPERTIES[access]
    if proxy.properties != properties:
        raise Failed(f'{name} has properties {int(proxy.properties):#04x}, not the declared {int(properties):#04x}')
    subscribes = 'notify' in expected['access'] or 'indicate' in expected['access']
    configurations = [d for d in proxy.descriptors if d.type == GATT_CLIENT_CHARACTERISTIC_CONFIGURATION_DESCRIPTOR]
    if len(configurations) != (1 if subscribes else 0):
        raise Failed(f'{name} has {len(configurations)} configuration descriptors')


async def check_read(proxy, expected):
    name = expected['name']
    level = expected['access'].get('read')
    if level is None:
        return
    if level == 'open':
        value = await read_bounded(proxy)
        if expected['value'] is not None and value != bytes.fromhex(expected['value']):
            raise Failed(f'{name} read {len(value)} octets, not its declared value')
        return
    try:
        await read_bounded(proxy)
    except ProtocolError as error:
        if error.error_code != ErrorCode.INSUFFICIENT_AUTHENTICATION:
            raise Failed(f'{name}, read {level} on a link with no key, answered {error.error_name}') from None
        return
    raise Failed(f'{name}, read {level} on a link with no key, was read')


async def dump(peer, table):
    await peer.discover_all()
    gap_names = [c for s in peer.services for c in s.characteristics if c.uuid == GATT_DEVICE_NAME_CHARACTERISTIC]
    name = await read_bounded(one(gap_names, 'GAP Device Name characteristics'))
    if name != table['name'].encode():
        raise Failed(f'the GAP name read {len(name)} octets, not the {len(table["name"])} of the name given')
    handles = [c.handle for s in peer.services for c in s.characteristics]
    if len(set(handles)) != len(handles):
        raise Failed('two characteristics share a handle')
    for expected_service in table['services']:
        service = one(peer.get_services_by_uuid(UUID(expected_service['uuid'])), f'services {expected_service["name"]}')
        for expected in expected_service['characteristics']:
            proxy = one(service.get_characteristics_by_uuid(UUID(expected['uuid'])), f'characteristics {expected["name"]}')
            check_characteristic(service, proxy, expected)
            await check_read(proxy, expected)


class Stream:
    """The octets tx brings back, each notification bounded before it is kept."""

    def __init__(self, limit, piece):
        self.limit = limit
        self.piece = piece
        self.received = bytearray()
        self.fault = None
        self.complete = asyncio.Event()

    def notified(self, value):
        if self.fault is not None:
            return
        if not isinstance(value, (bytes, bytearray)):
            self.fault = 'a notification that is not octets'
        elif len(value) > self.piece:
            self.fault = f'a notification of {len(value)} octets, over MTU - 3 = {self.piece}'
        elif len(self.received) + len(value) > self.limit:
            self.fault = f'more than {self.limit} octets back'
        else:
            self.received.extend(value)
        if self.fault is not None or len(self.received) == self.limit:
            self.complete.set()

    async def drained(self, expected):
        try:
            await asyncio.wait_for(self.complete.wait(), DRAIN_SECONDS)
        except asyncio.TimeoutError:
            raise Failed(f'{len(self.received)} of {self.limit} octets back within {DRAIN_SECONDS} s') from None
        if self.fault is not None:
            raise Failed(self.fault)
        if bytes(self.received) != expected:
            at = next(i for i, (a, b) in enumerate(zip(expected, self.received)) if a != b)
            raise Failed(f'the octets back differ from the accepted writes at offset {at}')


def pattern(size, seed):
    return bytes((seed + 7 * i) % 251 for i in range(size))


async def ended(connection, send):
    """Calls send, then waits for the link's end, or Failed when it stays up for END_SECONDS."""
    gone = asyncio.Event()
    connection.on('disconnection', lambda _reason: gone.set())
    send()
    try:
        await asyncio.wait_for(gone.wait(), END_SECONDS)
    except asyncio.TimeoutError:
        raise Failed(f'the link stayed up {END_SECONDS} s after a second request before the first\'s response') from None


def given(table, service_name, names):
    """The service named service_name and its characteristics named names, as the harness gave them."""
    service = one([s for s in table['services'] if s['name'] == service_name], f'services {service_name} given')
    return service, [one([c for c in service['characteristics'] if c['name'] == name], f'characteristics {name} given')
                     for name in names]


async def discovered(peer, service, characteristics):
    """The proxies of the given characteristics, each found once in the given service."""
    proxy = one(await peer.discover_service(UUID(service['uuid'])), f'services {service["name"]}')
    await peer.discover_characteristics(service=proxy)
    return [one(proxy.get_characteristics_by_uuid(UUID(c['uuid'])), f'characteristics {c["name"]}') for c in characteristics]


async def indication(peer, proxy, given_characteristic):
    """Writes the longest value the characteristic takes, which its handler indicates back and
    answers once the indication is confirmed; at most two indications are kept, each bounded."""
    name, value = given_characteristic['name'], pattern(given_characteristic['max'], 9)
    values = []

    def indicated(octets):
        if len(values) < 2:
            values.append(bytes(octets[:len(value) + 1]))
    await peer.subscribe(proxy, indicated, prefer_notify=False)
    try:
        await peer.write_value(proxy, value, with_response=True)
    except ProtocolError as error:
        raise Failed(f'the write of {name} answered {error.error_name}: its indication was not confirmed') from None
    if values != [value]:
        raise Failed(f'{len(values)} indications of {name} before its write\'s answer, '
                     f'{sum(v == value for v in values)} of them the value written')


async def exchange(peer, connection, table, arguments):
    serial, (rx_table, tx_table) = given(table, arguments.service, (arguments.rx, arguments.tx))
    check, (slow_table, indicated_table) = given(table, arguments.check, (arguments.slow, arguments.indicated))
    rx_name = rx_table['name']
    mtu = await peer.request_mtu(MTU_ASKED)
    if not MTU_MIN <= mtu <= MTU_MAX:
        raise Failed(f'an MTU of {mtu}, outside {MTU_MIN}..{MTU_MAX}')
    rx, tx = await discovered(peer, serial, (rx_table, tx_table))
    rx_max = rx_table['max']
    piece = mtu - 3

    request, command, long, last = pattern(1, 1), pattern(piece, 2), pattern(rx_max, 3), pattern(piece - 1, 5)
    accepted = request + command + long + last
    stream = Stream(len(accepted), piece)
    await peer.subscribe(tx, stream.notified)
    await peer.write_value(rx, request, with_response=True)
    await peer.write_value(rx, command, with_response=False)
    await peer.write_value(rx, long, with_response=True)
    try:
        await peer.write_value(rx, pattern(rx_max + 1, 6), with_response=True)
    except ProtocolError as error:
        if error.error_code != ErrorCode.PREPARE_QUEUE_FULL:
            raise Failed(f'a write of {rx_max + 1} octets, past {rx_name}\'s maximum, answered {error.error_name}') from None
    else:
        raise Failed(f'a write of {rx_max + 1} octets, past {rx_name}\'s maximum, was taken')
    await peer.write_value(rx, last, with_response=True)
    await stream.drained(accepted)

    slow, indicated = await discovered(peer, check, (slow_table, indicated_table))
    await indication(peer, indicated, indicated_table)

    # Two Write Requests back to back, past Bumble's one-request-at-a-time client, to the
    # characteristic whose handler holds its answer, so the second meets the first unanswered.
    def send():
        for seed in (7, 8):
            peer.gatt_client.send_gatt_pdu(bytes(ATT_Write_Request(attribute_handle=slow.handle, attribute_value=pattern(1, seed))))
    await ended(connection, send)


async def run(arguments):
    table = json.loads(arguments.table) if 'table' in arguments else None
    async with await open_transport(arguments.transport) as hci:
        device = Device.with_hci('gatt-peer', Address(OWN_ADDRESS), hci.source, hci.sink)
        await device.power_on()
        if arguments.mode == 'scan':
            await advertiser(device, [UUID(uuid) for uuid in arguments.uuid], show=True)
            return
        address = await advertiser(device, [UUID(s['uuid']) for s in table['services'] if s['advertise']], show=False)
        connection = await asyncio.wait_for(device.connect(address), CONNECT_SECONDS)
        peer = Peer(connection)
        if arguments.mode == 'dump':
            await dump(peer, table)
            await asyncio.wait_for(connection.disconnect(), CONNECT_SECONDS)
        else:
            await exchange(peer, connection, table, arguments)


def parser():
    top = argparse.ArgumentParser(prog='gatt_peer.py')
    modes = top.add_subparsers(dest='mode', required=True)
    scan = modes.add_parser('scan')
    scan.add_argument('--uuid', action='append', required=True)
    dumping = modes.add_parser('dump')
    dumping.add_argument('--table', required=True)
    exchanging = modes.add_parser('exchange')
    exchanging.add_argument('--table', required=True)
    for name in ('--service', '--rx', '--tx', '--check', '--slow', '--indicated'):
        exchanging.add_argument(name, required=True)
    for mode in (scan, dumping, exchanging):
        mode.add_argument('transport')
    return top


def main(argv):
    arguments = parser().parse_args(argv[1:])
    if not arguments.transport.startswith('tcp-client:127.0.0.1:'):
        print('gatt_peer.py: TRANSPORT must be tcp-client:127.0.0.1:PORT', file=sys.stderr)
        return 2
    try:
        asyncio.run(run(arguments))
    except Failed as failure:
        print(f'gatt failed {failure}', flush=True)
        return 1
    except ProtocolError as error:
        # Bumble's name for the ATT or HCI error code the radio answered.
        print(f'gatt failed the radio answered {error.error_name}', flush=True)
        return 1
    except (asyncio.TimeoutError, asyncio.CancelledError, ConnectionError, BaseBumbleError) as error:
        print(f'gatt failed {type(error).__name__}', flush=True)
        return 1
    print(f'gatt passed {arguments.mode}', flush=True)
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv))
