# SPDX-FileCopyrightText: © 2024 Tiny Tapeout
# SPDX-License-Identifier: Apache-2.0

import cocotb
from cocotb.triggers import ClockCycles, Timer


class HostSPI:
    """Mode 0, MSB first, with the dedicated chip pin assignments."""

    def __init__(self, dut):
        self.dut = dut
        self.half_period = 207  # ns; deliberately asynchronous to the core clk

    def drive(self, cs_n, sclk, mosi=0):
        self.dut.ui_in.value = (cs_n << 2) | (sclk << 1) | mosi

    async def idle_clocks(self, count):
        for _ in range(count):
            self.drive(1, 0)
            await Timer(self.half_period, unit="ns")
            self.drive(1, 1)
            await Timer(self.half_period, unit="ns")
        self.drive(1, 0)
        await Timer(self.half_period, unit="ns")

    async def transfer(self, data, sample_payload_pad=False):
        received = []
        sampled = []
        for byte_index, byte in enumerate(data):
            result = 0
            for bit_index in range(7, -1, -1):
                bit = (byte >> bit_index) & 1
                self.drive(0, 0, bit)
                await Timer(self.half_period, unit="ns")
                self.drive(0, 1, bit)
                await Timer(self.half_period, unit="ns")
                result = (result << 1) | (int(self.dut.uo_out.value) & 1)
                if sample_payload_pad and byte_index > 0:
                    sampled.append(int(self.dut.uio_out.value[1]))
                self.drive(0, 0, bit)
            received.append(result)
        await Timer(self.half_period, unit="ns")
        self.drive(1, 0)
        await Timer(self.half_period, unit="ns")
        return received, sampled

    async def write(self, address, *data):
        await self.transfer([0x80 | address, *data])

    async def read_local(self, address):
        received, _ = await self.transfer([address, 0])
        return received[1]

    async def wait_response(self):
        for _ in range(20):
            if (await self.read_local(0x03)) & 0x10:
                return await self.read_local(0x07)
        raise AssertionError("Timed out waiting for core read response")

    async def read_core(self, address):
        await self.write(0x06, address)
        return await self.wait_response()

    async def write_state(self, select, word):
        await self.write(0x60, select)
        await self.write(0x61, *word.to_bytes(16, "little"))

    async def check_state(self, select, word):
        await self.write(0x60, select)
        for offset, expected in enumerate(word.to_bytes(16, "little")):
            assert await self.read_core(0x61 + offset) == expected


class CoreClock:
    def __init__(self, dut):
        self.dut = dut
        self.enabled = True

    async def run(self):
        while True:
            self.dut.clk.value = 0
            await Timer(10, unit="ns")
            self.dut.clk.value = int(self.enabled)
            await Timer(10, unit="ns")


async def reset_chip(dut, spi):
    dut.ena.value = 1
    spi.drive(1, 0)
    dut.uio_in.value = 0
    dut.rst_n.value = 0
    await ClockCycles(dut.clk, 6)
    dut.rst_n.value = 1
    await ClockCycles(dut.clk, 4)
    await spi.idle_clocks(4)
    assert int(dut.uio_oe.value) == 0


def branch_word(pad, truth, target, action=0):
    lut_inputs = pad | (pad << 5) | (pad << 10)
    return (lut_inputs << 113) | (truth << 90) | (target << 76) | action


@cocotb.test()
async def test_configuration_and_full_duplex(dut):
    clock = CoreClock(dut)
    cocotb.start_soon(clock.run())
    spi = HostSPI(dut)
    await reset_chip(dut, spi)

    assert await spi.read_core(0x00) == 0
    assert await spi.read_local(0x04) == 64
    assert await spi.read_local(0x05) == 0
    assert await spi.read_local(0x71) == 16

    # Multi-byte CSR writes, reserved-bit masking, and stable readback.
    await spi.write(0x57, 0x34, 0x12)
    await spi.write(0x43, 0xF8)  # width zero; upper bits reserved
    assert await spi.read_core(0x57) == 0x34
    assert await spi.read_core(0x58) == 0x12
    assert await spi.read_core(0x43) == 0
    assert await spi.read_local(0x07) == 0

    # Independent SRAMs and the byte window across the two 64-bit macros.
    await spi.write_state(0x05, 0xFEDCBA98765432100123456789ABCDEF)
    await spi.write_state(0x7F, 0x13579BDF02468ACE8899AABBCCDDEEFF)
    await spi.check_state(0x05, 0xFEDCBA98765432100123456789ABCDEF)
    await spi.check_state(0x7F, 0x13579BDF02468ACE8899AABBCCDDEEFF)

    # RX captures pad 0 once on each high pulse of pad 2, then waits for low.
    # TX launches one MOSI payload bit on pad 1 as soon as it has a group.
    await spi.write_state(0x00, branch_word(2, 0x80, 1, action=1))
    await spi.write_state(0x01, branch_word(2, 0x01, 0) | (1 << (46 + 20)))
    tx_action = (1 << 18) | (1 << 10) | 3  # host event, DATA_TX, advance, load
    await spi.write_state(0x40, tx_action << 46)
    await spi.write(0x40, 1)  # TX lane 0 -> pad 1
    await spi.write(0x02, 0x02)
    await spi.write(0x00, 0x03)
    assert await spi.read_core(0x00) == 3
    assert int(dut.uo_out.value) & 0x06 == 0x04  # TX host_event only

    rx_payload = 0x96
    for bit_index in range(7, -1, -1):
        value = (rx_payload >> bit_index) & 1
        dut.uio_in.value = value | 4
        await ClockCycles(dut.clk, 8)
        assert int(dut.uo_out.value) & 0x06 == 0x06  # Both host events
        dut.uio_in.value = value
        await ClockCycles(dut.clk, 8)
        assert int(dut.uo_out.value) & 0x06 == 0x04  # RX event clears independently

    assert await spi.read_local(0x05) == 8
    tx_payload = 0xA6
    received, sampled = await spi.transfer([0xFF, tx_payload], sample_payload_pad=True)
    assert received[1] == rx_payload
    assert sampled == [(tx_payload >> bit_index) & 1 for bit_index in range(7, -1, -1)]
    assert int(dut.uio_oe.value) == 0x02
    assert await spi.read_local(0x04) == 64
    assert await spi.read_local(0x05) == 0
    assert (await spi.read_local(0x03)) & 0xE0 == 0

    # Protect the running FSM's state SRAM and static CSRs.
    await spi.write(0x40, 2)
    assert await spi.read_core(0x40) == 1
    await spi.write(0x60, 0x00)
    await spi.write(0x61, 0xFF)
    assert await spi.read_core(0x61) == 0
    assert await spi.read_core(0x72) == 0x0E
    await spi.write(0x00, 0)
    await spi.check_state(0x00, branch_word(2, 0x80, 1, action=1))
    assert int(dut.uo_out.value) & 0x06 == 0


@cocotb.test()
async def test_spi_flow_control(dut):
    clock = CoreClock(dut)
    cocotb.start_soon(clock.run())
    spi = HostSPI(dut)
    await reset_chip(dut, spi)

    # RX is empty and TX is stopped. Fill exactly 64 payload bits, then
    # intentionally send past its capacity to check the sticky error flags.
    received, _ = await spi.transfer([0xFF] + [0xFF] * 8)
    assert received[1:] == [0] * 8
    assert await spi.read_local(0x04) == 0
    assert (await spi.read_local(0x03)) & 0x60 == 0x40
    await spi.transfer([0xFF, 0xAA])
    assert (await spi.read_local(0x03)) & 0x60 == 0x60

    # Pause the core so that the host can fill the command FIFO. The 17th
    # register-write byte cannot be queued. Earlier commands remain ordered.
    clock.enabled = False
    await Timer(50, unit="ns")
    await spi.write(0x15, *range(1, 18))
    assert await spi.read_local(0x71) == 0
    assert (await spi.read_local(0x03)) & 0x80
    clock.enabled = True
    for _ in range(20):
        if await spi.read_local(0x71) == 16:
            break
    else:
        raise AssertionError("Command FIFO failed to drain")
    assert await spi.read_core(0x24) == 16
    assert await spi.read_core(0x25) == 0

    # A second READ_REQ while the first is pending must be rejected, and
    # the original response must remain available for repeated reads.
    clock.enabled = False
    await Timer(50, unit="ns")
    await spi.write(0x06, 0x15)
    await spi.write(0x06, 0x16)
    assert await spi.read_local(0x71) == 15
    assert (await spi.read_local(0x03)) & 0x18 == 0x08
    assert await spi.read_local(0x07) == 0
    clock.enabled = True
    assert await spi.wait_response() == 1
    assert await spi.read_local(0x07) == 1

    await reset_chip(dut, spi)
    assert await spi.read_local(0x04) == 64
    assert await spi.read_local(0x05) == 0
    assert (await spi.read_local(0x03)) & 0xF8 == 0
    assert await spi.read_core(0x72) == 0
