"""End-to-end protocol demos: real ASIC host SPI, latch memory, FSM and pad ports.

The peer models observe/drive only chip pins. No internal state is injected.
"""
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import FallingEdge, ClockCycles, Timer
import zlib
import json
from pathlib import Path

from test import HostSPI, reset_chip
from programs import demos, bits_lsb, bits_msb, unpack_bits, crc_msb, crc16_usb

DEMOS = demos()


class Pads:
    """Resolved digital pads: loop driven ASIC levels back to its input pins.

    `external` supplies pull-up/default levels and undriven peer signals.
    For open-drain buses, the ASIC only drives zero and the peer asserts zero
    by removing the corresponding pull-up from `external`.
    """
    def __init__(self, dut, external=0):
        self.dut = dut
        self.external = external

    async def step(self):
        await FallingEdge(self.dut.clk)
        oe = int(self.dut.uio_oe.value)
        out = int(self.dut.uio_out.value)
        levels = (out & oe) | (self.external & ~oe)
        self.dut.uio_in.value = levels
        return levels, oe

    async def hold(self, count):
        for _ in range(count):
            await self.step()


def event(dut, direction):
    return bool(int(dut.uo_out.value) & (2 if direction == 'rx' else 4))


async def prepare(dut, demo, external=0):
    dut.clk.value = 0
    clock = Clock(dut.clk, 20, unit='ns')
    cocotb.start_soon(clock.start())
    spi = HostSPI(dut)
    spi.half_period = 47
    await reset_chip(dut, spi)
    dut.uio_in.value = external
    image = json.loads((Path(__file__).resolve().parent / "images" / f"{demo.name}.json").read_text())
    assert image["host_setup_frames"] == demo.frames(), "regenerate images with generate.py"
    assert bytes.fromhex(image["payload_hex"]) == demo.payload
    assert image["run_frame"] == demo.run_frame
    for frame in image["host_setup_frames"]:
        await spi.transfer(frame)
    assert await spi.read_core(0x00) == 0
    assert await spi.read_core(0x02) == demo.registers[0x02]
    if image["initial_payload_frame"]:
        await spi.transfer(image["initial_payload_frame"])
    await spi.transfer(image["run_frame"])
    assert await spi.read_core(0x00) == demo.run_frame[1]
    pads = Pads(dut, external)
    await pads.hold(8)
    return spi, pads


async def finish(spi, n_rx_bits=0):
    """Read complete host bytes and reject command/TX overflows.

    STREAM_CMD is full duplex. Preloading TX without RX intentionally sets
    RX underrun; that transport flag is expected for unilateral demos.
    """
    assert not (await spi.read_local(0x03)) & 0xa0, 'host TX overflow or command dropped'
    assert not (await spi.read_core(0x72)) & 8, 'core CSR error'
    if n_rx_bits:
        assert n_rx_bits % 8 == 0
        available = await spi.read_local(0x05)
        assert available == n_rx_bits, f'RX FIFO contains {available}, expected {n_rx_bits}'
        received, _ = await spi.transfer([0xff] + [0]*(n_rx_bits//8))
        return unpack_bits(received[1:])
    return []


async def refill(spi, payload):
    """Flow-controlled host streaming after the eight-byte preload."""
    spi.half_period = 23  # ~21.7 MHz host clock, deliberately asynchronous
    offset = 8
    for _ in range(2000):
        if offset >= len(payload):
            return
        free = (await spi.read_local(0x04)) // 8
        remaining = len(payload) - offset
        if free >= min(4, remaining):
            n = min(free, remaining)
            await spi.transfer([0xff, *payload[offset:offset+n]])
            offset += n
    raise AssertionError(f'timed out refilling {offset}/{len(payload)} bytes')


@cocotb.test()
@cocotb.parametrize(valid_stop=[True,False])
async def uart_8n1(dut, valid_stop):
    demo = DEMOS['uart']
    spi, pads = await prepare(dut, demo, external=2)
    n = demo.expected['bit_cycles']
    # Independent external UART source, different data from the ASIC TX.
    incoming = [0] + bits_lsb(0x35) + [int(valid_stop)]
    waveform = []
    for i in range(12*n):
        rx_bit = incoming[(i-20)//n] if 20 <= i < 20+10*n else 1
        pads.external = 0x80 | (rx_bit << 1)
        levels, oe = await pads.step()
        assert oe & 1
        waveform.append(levels & 1)
    start = waveform.index(0)
    expected = [0] + bits_lsb(demo.expected['tx_byte']) + [1]
    assert waveform[start:start+10*n] == [bit for bit in expected for _ in range(n)], 'TX baud/frame mismatch'
    assert event(dut, 'rx') == valid_stop and event(dut, 'tx'), 'UART stop-bit status mismatch'
    assert await finish(spi, 8) == bits_lsb(0x35)


@cocotb.test()
@cocotb.parametrize(mode=[0,1,2,3])
async def spi_controller(dut, mode):
    demo = DEMOS['spi_master' if mode==0 else f'spi_master_mode{mode}']
    spi, pads = await prepare(dut, demo, external=0)
    polarity, phase = mode >> 1, mode & 1
    reply = bits_msb(0x96)
    pads.external = 0x80 | (reply[0] << 2)
    previous = polarity
    received, clocks = [], []
    active = False
    for cycle in range(1000):
        levels, oe = await pads.step()
        cs, sck = (levels >> 3) & 1, (levels >> 1) & 1
        if not cs:
            active = True
            if sck != previous:
                clocks.append(cycle)
                leading = sck != polarity
                if leading != bool(phase):
                    received.append(levels & 1)
                elif len(received) < 8:
                    pads.external = 0x80 | (reply[len(received)] << 2)
        elif active and event(dut, 'tx'):
            break
        previous = sck
    assert received == bits_msb(demo.expected['tx_byte']), received
    assert len(clocks) == 16 and all(b-a == demo.expected['half_cycles'] for a,b in zip(clocks,clocks[1:]))
    assert event(dut, 'rx') and event(dut, 'tx')
    assert await finish(spi, 8) == reply


@cocotb.test()
@cocotb.parametrize(mode=[0,1,2,3])
async def spi_peripheral(dut, mode):
    demo = DEMOS['spi_slave' if mode==0 else f'spi_slave_mode{mode}']
    polarity, phase = mode >> 1, mode & 1
    spi, pads = await prepare(dut, demo, external=8 | (polarity << 1))
    received = []
    for bit in bits_msb(0xb3):
        pads.external = bit | (polarity << 1) # select; idle clock
        await pads.hold(12)
        pads.external = bit | ((1-polarity) << 1)
        levels, oe = await pads.step()
        if phase==0:
            assert oe & 4
            received.append((levels >> 2) & 1)
        await pads.hold(11)
        pads.external = bit | (polarity << 1)
        if phase==1:
            levels, oe = await pads.step()
            assert oe & 4
            received.append((levels >> 2) & 1)
    pads.external = 8 | (polarity << 1)
    await pads.hold(12)
    assert int(dut.uio_oe.value) & 4 == 0, 'MISO not released'
    assert received == bits_msb(demo.expected['tx_byte']), received
    assert await finish(spi, 8) == bits_msb(0xb3)


async def i2c_peer(dut, name, *, nack_first=False, stretch=False):
    demo = DEMOS[name]
    spi, pads = await prepare(dut, demo, external=3)
    read = demo.expected['read']
    expected_bits = bits_msb(demo.expected['address_byte']) + [int(nack_first)]
    if not nack_first:
        expected_bits += bits_msb(demo.expected['data_byte']) + [int(read)]
    samples = []
    previous = 3
    started = stopped = False
    peer_sda = 1
    stretch_left = 0
    stretched = False
    total_rises = 0
    first_fall = first_rise = None
    for cycle in range(30000):
        pads.external = 0x80 | peer_sda | (0 if stretch_left else 2)
        if stretch_left:
            stretch_left -= 1
        levels, oe = await pads.step()
        assert int(dut.uio_out.value) & oe & 3 == 0, 'I2C must never drive a high level'
        old_sda, old_scl = previous & 1, (previous >> 1) & 1
        sda, scl = levels & 1, (levels >> 1) & 1
        if old_scl and scl:
            if old_sda and not sda and not started:
                started = True
            elif not old_sda and sda and started:
                stopped = True
        if started and not stopped:
            if scl and not old_scl:
                total_rises += 1
                if first_rise is None:
                    first_rise = cycle
                # The SCL rise during STOP preparation is not a data clock.
                if len(samples) < len(expected_bits):
                    samples.append(sda)
            elif old_scl and not scl:
                if first_fall is None:
                    first_fall = cycle
                if stretch and not stretched and not samples:
                    stretch_left = demo.expected['half_cycles'] + 65
                    stretched = True
                count = len(samples)
                if count == 8:
                    peer_sda = int(nack_first)
                elif read and not nack_first and 9 <= count <= 16:
                    peer_sda = bits_msb(demo.expected['data_byte'])[count-9]
                elif not read and not nack_first and count == 17:
                    peer_sda = 0
                else:
                    peer_sda = 1
        previous = levels
        if stopped and event(dut, 'tx'):
            break
    assert started and stopped and event(dut, 'tx'), f'I2C timeout, samples={samples}'
    assert samples == expected_bits, f'expected {expected_bits}, received {samples}'
    assert levels & 3 == 3 and oe & 3 == 0, 'bus did not release after STOP'
    assert total_rises == len(expected_bits)+1, "unexpected extra I2C data clocks"
    if stretch:
        assert stretched and first_rise-first_fall >= demo.expected['half_cycles']+65
    if read and not nack_first:
        assert event(dut, 'rx')
        assert await finish(spi, 8) == bits_msb(demo.expected['data_byte'])
    else:
        await finish(spi)


@cocotb.test()
async def i2c_controller_write_stretched(dut):
    await i2c_peer(dut, 'i2c_write', stretch=True)


@cocotb.test()
async def i2c_controller_nack(dut):
    await i2c_peer(dut, 'i2c_write', nack_first=True)


@cocotb.test()
async def i2c_controller_read(dut):
    await i2c_peer(dut, 'i2c_read', stretch=True)


# Independent IEEE 1149.1 TAP state transition table, in TMS=0,1 order.
TAP = {
    'reset': ('idle', 'reset'), 'idle': ('idle', 'select_dr'),
    'select_dr': ('capture_dr', 'select_ir'), 'capture_dr': ('shift_dr', 'exit1_dr'),
    'shift_dr': ('shift_dr', 'exit1_dr'), 'exit1_dr': ('pause_dr', 'update_dr'),
    'pause_dr': ('pause_dr', 'exit2_dr'), 'exit2_dr': ('shift_dr', 'update_dr'),
    'update_dr': ('idle', 'select_dr'), 'select_ir': ('capture_ir', 'reset'),
    'capture_ir': ('shift_ir', 'exit1_ir'), 'shift_ir': ('shift_ir', 'exit1_ir'),
    'exit1_ir': ('pause_ir', 'update_ir'), 'pause_ir': ('pause_ir', 'exit2_ir'),
    'exit2_ir': ('shift_ir', 'update_ir'), 'update_ir': ('idle', 'select_dr'),
}


@cocotb.test()
async def jtag_dr_scan(dut):
    demo = DEMOS['jtag']
    spi, pads = await prepare(dut, demo)
    pads.external = 0x80
    state, previous, dr, updated = 'pause_ir', 0, 0, None
    tms_seen, tdi_seen, tdo_seen = [], [], []
    for _ in range(2000):
        levels, _oe = await pads.step()
        tck = (levels >> 2) & 1
        if tck and not previous:
            tdi, tms = levels & 1, (levels >> 1) & 1
            tdi_seen.append(tdi)
            tms_seen.append(tms)
            tdo_seen.append((levels >> 3) & 1)
            if state == 'capture_dr':
                dr = 0xa6
            elif state == 'shift_dr':
                dr = (dr >> 1) | (tdi << 7)
            elif state == 'update_dr':
                updated = dr
            state = TAP[state][tms]
        elif previous and not tck:
            pads.external = 0x80 | ((dr & 1) << 3 if state == 'shift_dr' else 0)
        previous = tck
        if event(dut, 'tx'):
            break
    assert tms_seen == demo.expected['tms'] and tdi_seen == demo.expected['tdi']
    offset = demo.expected['shift_offset']
    assert tdo_seen[offset:offset+8] == bits_lsb(0xa6)
    assert state == 'idle' and updated == 0x39
    assert await finish(spi, len(tdo_seen)) == tdo_seen


def decode_can(wire):
    """Independent de-stuff and CRC-residue check for this DLC=1 base frame."""
    destuffed = []
    last, run, index = None, 0, 0
    while len(destuffed) < 42:
        bit = wire[index]
        index += 1
        destuffed.append(bit)
        run = run + 1 if bit == last else 1
        last = bit
        if run == 5:
            inserted = wire[index]
            index += 1
            assert inserted != last, 'illegal CAN stuffing'
            last, run = inserted, 1
    assert destuffed[0] == 0 and destuffed[12:15] == [0, 0, 0]
    assert destuffed[15:19] == [0, 0, 0, 1]
    assert crc_msb(destuffed, 15, 0x4599) == 0, 'CAN CRC residue'
    assert wire[index:] == [1]*(len(wire)-index), 'CAN delimiter/EOF'
    return int(''.join(map(str, destuffed[1:12])), 2), int(''.join(map(str, destuffed[19:27])), 2), index+1


@cocotb.test()
@cocotb.parametrize(peer_ack=[True,False])
async def can_preencoded_frame(dut, peer_ack):
    demo = DEMOS['can_wire']
    spi, pads = await prepare(dut, demo, external=2)
    n = demo.expected['bit_cycles']
    expected = demo.expected['wire_bits']
    start = None
    waveform = []
    for i in range((len(expected)+3)*n):
        txd = int(dut.uio_out.value) & 1
        if start is None and not txd:
            start = i
        ack = peer_ack and start is not None and (i-start)//n == demo.expected['ack_index']
        pads.external = 0x80 | ((txd and not ack) << 1)
        levels, oe = await pads.step()
        assert oe & 1
        waveform.append(levels & 1)
    # Independently locate SOF in the observed output, decode sampled bits.
    first = waveform.index(0)
    transmitted = [waveform[first+i*n+n//2] for i in range(len(expected))]
    assert waveform[first:first+n*len(expected)] == [b for b in transmitted for _ in range(n)]
    identifier, data, ack_index = decode_can(transmitted)
    assert (identifier, data, ack_index) == (demo.expected['identifier'], demo.expected['data'], demo.expected['ack_index'])
    received = transmitted.copy()
    if peer_ack:
        received[ack_index] = 0
    assert await finish(spi, len(received)) == received
    assert event(dut, 'rx') and event(dut, 'tx') == peer_ack


@cocotb.test()
async def can_arbitration_lost(dut):
    demo = DEMOS['can_wire']
    spi, pads = await prepare(dut, demo, external=2)
    n = demo.expected['bit_cycles']
    loss_bit = next(i for i,b in enumerate(demo.expected['wire_bits'][:demo.expected['arbitration_bits']]) if b)
    start = None
    waveform = []
    for i in range((len(demo.expected['wire_bits'])+3)*n):
        txd = int(dut.uio_out.value) & 1
        if start is None and not txd:
            start = i
        other_dominant = start is not None and (i-start)//n == loss_bit
        pads.external = 0x80 | ((txd and not other_dominant) << 1)
        levels, _ = await pads.step()
        waveform.append(levels & 1)
    first = waveform.index(0)
    assert all(waveform[first+(loss_bit+1)*n:]), 'transmitter kept driving after losing arbitration'
    assert not event(dut,'tx')
    assert await spi.read_core(0x74) == next(i for i,s in enumerate(demo.tx.states) if s.name=='arbitration_lost')
    await finish(spi)


def decode_usb(symbols):
    """NRZI decode including stuffed zero validation and USB CRC residue."""
    assert symbols[-3:] == [0, 0, 2], 'USB EOP'
    previous, run, raw = 2, 0, []
    for symbol in symbols[:-3]:
        assert symbol in (1, 2), 'invalid J/K line state'
        bit = int(symbol == previous)
        previous = symbol
        if run == 6:
            assert bit == 0, 'missing stuffed zero'
            run = 0
            continue
        raw.append(bit)
        run = run + 1 if bit else 0
    assert len(raw) % 8 == 0
    data = bytes(sum(b << j for j,b in enumerate(raw[i:i+8])) for i in range(0,len(raw),8))
    assert data[:2] == b'\x80\xc3' and (data[1] & 15) ^ (data[1] >> 4) == 15
    assert crc16_usb(data[2:]) == 0x4ffe, 'USB CRC16 residue'
    return data[2:-2]


@cocotb.test()
async def usb_preencoded_data0(dut):
    demo = DEMOS['usb_low_speed_wire']
    spi, pads = await prepare(dut, demo, external=2)
    pads.external = 0x82
    feeder = cocotb.start_soon(refill(spi, demo.payload))
    active = []
    started = False
    n = demo.expected['bit_cycles']
    for _ in range((len(demo.expected['symbols'])+20)*n):
        levels, oe = await pads.step()
        if oe & 3 == 3:
            started = True
            active.append(levels & 3)
        elif started:
            break
    await feeder
    assert event(dut, 'tx')
    assert len(active) == len(demo.expected['symbols'])*n, f'USB symbol duration/underrun: {len(active)}'
    symbols = [active[i] for i in range(0,len(active),n)]
    assert active == [s for s in symbols for _ in range(n)]
    assert list(decode_usb(symbols)) == demo.expected['data']
    await finish(spi)


@cocotb.test()
async def ethernet_mii_full_frame(dut):
    demo = DEMOS['ethernet_mii_tx']
    spi, pads = await prepare(dut, demo, external=0)
    feeder = cocotb.start_soon(refill(spi, demo.payload))
    captured = []
    active = False
    for cycle in range(20*(len(demo.expected['nibbles'])+30)):
        # 2.5 MHz PHY clock (20 system clocks). External signal changes on
        # the preceding core falling edge; PHY samples at the next step.
        high = (cycle//10)%2
        pads.external = 0x80 | (high << 5)
        levels, oe = await pads.step()
        if cycle % 20 == 11:
            if levels & 0x10:
                assert oe & 15 == 15
                active = True
                captured.append(levels & 15)
            elif active:
                break
    await feeder
    assert event(dut, 'tx')
    assert len(captured) == 144, f'expected 144 MII nibbles, got {len(captured)}'
    frame = bytes(captured[i] | captured[i+1] << 4 for i in range(0,len(captured),2))
    assert frame[:8] == b'\x55'*7+b'\xd5' and len(frame[8:]) == 64
    assert zlib.crc32(frame[8:-4]) == int.from_bytes(frame[-4:], 'little'), 'Ethernet FCS mismatch'
    assert frame.hex() == demo.expected['frame']
    await finish(spi)


@cocotb.test()
@cocotb.parametrize(match=[True, False])
async def i2c_addressed_target(dut, match):
    demo = DEMOS['i2c_target']
    spi, pads = await prepare(dut, demo, external=3)
    async def drive(sda, scl, count=24):
        pads.external = sda | (scl << 1)
        await pads.hold(count)
    async def byte_out(value):
        for bit in bits_msb(value):
            await drive(bit, 0)
            await drive(bit, 1)
        await drive(1, 0)
        await drive(1, 1)
        levels, _oe = await pads.step()
        ack = not (levels & 1)
        await drive(1, 0)
        return ack
    await drive(0, 1)  # START
    addr = 0xa0 if match else 0xa2
    assert await byte_out(addr) == match
    if match:
        assert await byte_out(0x5a)
    await drive(0,0)
    await drive(0,1)
    await drive(1,1)  # STOP
    assert int(dut.uio_oe.value) & 1 == 0
    expected = bits_msb(addr) + (bits_msb(0x5a) if match else [])
    assert await finish(spi, len(expected)) == expected
    assert event(dut, 'rx') == match


@cocotb.test()
async def jtag_target_scan(dut):
    demo = DEMOS['jtag_target']
    spi, pads = await prepare(dut, demo, external=2)
    tms = [1]*6 + [0,1,0,0]+[0]*7+[1,1,0]
    tdi = [0]*10 + bits_lsb(demo.expected['tdi']) + [0]*2
    state, captured = 'reset', []
    for tms_bit, tdi_bit in zip(tms,tdi):
        pads.external = tdi_bit | (tms_bit<<1)
        await pads.hold(12)
        pads.external |= 4
        levels, oe = await pads.step()
        if state=='shift_dr':
            assert oe & 8
            captured.append((levels>>3)&1)
        await pads.hold(11)
        state = TAP[state][tms_bit]
    pads.external = 0
    await pads.hold(12)
    assert state=='idle' and int(dut.uio_oe.value)&8==0
    assert captured == bits_lsb(demo.expected['tdo'])
    assert await finish(spi, 8) == bits_lsb(demo.expected['tdi'])


async def drain(spi, byte_count):
    spi.half_period=23
    collected=[]
    for _ in range(3000):
        if len(collected)==byte_count:
            return bytes(collected)
        available=(await spi.read_local(0x05))//8
        remaining=byte_count-len(collected)
        if available>=min(4,remaining):
            n=min(available,remaining)
            response,_=await spi.transfer([0xff]+[0]*n)
            collected.extend(response[1:])
    raise AssertionError(f'drained {len(collected)}/{byte_count}')


@cocotb.test()
async def usb_sampled_receive(dut):
    demo=DEMOS['usb_low_speed_rx']
    spi,pads=await prepare(dut,demo,external=2)
    symbols=demo.expected['symbols']+[2]*(demo.expected['capture_symbols']-len(demo.expected['symbols']))
    reader=cocotb.start_soon(drain(spi,len(symbols)//4))
    for i,symbol in enumerate(symbols):
        pads.external=symbol
        await pads.hold(34 if i%3==2 else 33)
    pads.external=2
    await pads.hold(100)
    data=unpack_bits(await reader)
    actual=[data[i] | (data[i+1]<<1) for i in range(0,len(data),2)]
    assert actual==symbols, (actual,symbols)
    assert list(decode_usb(actual[:len(demo.expected['symbols'])]))==demo.expected['data']
    assert event(dut,'rx')
    await finish(spi)


@cocotb.test()
async def ethernet_mii_receive(dut):
    demo=DEMOS['ethernet_mii_rx']
    spi,pads=await prepare(dut,demo)
    reader=cocotb.start_soon(drain(spi,72))
    for nibble in demo.expected['nibbles']:
        pads.external=nibble | 0x10
        await pads.hold(10)
        pads.external |= 0x20
        await pads.hold(10)
    pads.external=0
    await pads.hold(20)
    data=unpack_bits(await reader)
    nibbles=[sum(data[i+j]<<j for j in range(4)) for i in range(0,len(data),4)]
    frame=bytes(nibbles[i] | (nibbles[i+1]<<4) for i in range(0,len(nibbles),2))
    assert frame.hex()==demo.expected['frame']
    assert zlib.crc32(frame[8:-4])==int.from_bytes(frame[-4:],'little')
    assert event(dut,'rx')
    await finish(spi)


@cocotb.test()
async def i2c_register_read_repeated_start(dut):
    demo = DEMOS['i2c_combined']
    spi,pads = await prepare(dut,demo,external=3)
    expected = [bits_msb(0xa0)+[0]+bits_msb(0x12)+[0],
                bits_msb(0xa1)+[0]+bits_msb(0x5a)+[1]]
    sections = [[],[]]
    phase, starts, stops = 0, 0, 0
    previous, peer_sda = 3, 1
    rises = [0,0]
    for _ in range(40000):
        pads.external = 0x82 | peer_sda
        levels,oe = await pads.step()
        assert int(dut.uio_out.value) & oe & 3 == 0
        old_sda,old_scl = previous & 1, (previous>>1)&1
        sda,scl = levels & 1, (levels>>1)&1
        if scl and old_scl:
            if old_sda and not sda:
                if starts==1:
                    assert sections[0]==expected[0] and rises[0]==len(expected[0])+1
                    phase=1
                starts+=1
            elif not old_sda and sda:
                stops+=1
        if starts and not stops:
            if scl and not old_scl:
                rises[phase]+=1
                if len(sections[phase])<len(expected[phase]):
                    sections[phase].append(sda)
            if old_scl and not scl:
                count=len(sections[phase])
                if count==8 or (phase==0 and count==17):
                    peer_sda=0
                elif phase==1 and 9<=count<=16:
                    peer_sda=bits_msb(0x5a)[count-9]
                else:
                    peer_sda=1
        previous=levels
        if stops and event(dut,'tx'):
            break
    assert starts==2 and stops==1 and event(dut,'tx') and event(dut,'rx')
    assert sections==expected,sections
    assert rises[1]==len(expected[1])+1
    assert await finish(spi,8)==bits_msb(0x5a)
