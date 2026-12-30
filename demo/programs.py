"""Executable protocol programs assembled from shared LUTs and actions.

A predicate is one exact 23-bit LUT descriptor. An action is one exact
23-bit RX or TX word. The assembler deliberately canonicalizes conjunctions
and uses the default action in unused branches, so counts reflect a sensible
shared-table encoding of these programs.
"""
from dataclasses import dataclass, field
import zlib
from compression import encode_independent

# Decision bus: pad levels, rising edges, falling edges, misc flags.
BIT_LIMIT, CYCLE_LIMIT, MATCH, AUX0_LIMIT, AUX1_LIMIT, READY, FLAG0, PARTNER = range(24, 32)
ARM = 7
HOLD, INC, CLEAR, PRESET = range(4)
FLAG_HOLD, FLAG_CLEAR, FLAG_SET, FLAG_TOGGLE = range(4)
RELEASE, DATA, ZERO, ONE = range(4)
CLK_HOLD, CLK_LOW, CLK_HIGH, CLK_TOGGLE = range(4)


def rise(pin):
    return pin + 8


def fall(pin):
    return pin + 16


@dataclass(frozen=True)
class Predicate:
    selectors: tuple[int, int, int]
    truth: int

    @property
    def addresses(self):
        return sum(src << (5 * i) for i, src in enumerate(self.selectors))


def all_of(*terms):
    """Conjunction of up to three live conditions; (source, False) negates."""
    normalized = tuple(sorted((t, True) if isinstance(t, int) else t for t in terms))
    if not normalized:
        return Predicate((0, 0, 0), 255)
    if len(normalized) > 3 or any(not 0 <= n < 32 for n, _ in normalized):
        raise ValueError(f"invalid LUT inputs: {normalized}")
    selectors = tuple(n for n, _ in normalized)
    selectors += (selectors[0],) * (3 - len(selectors))
    truth = sum(1 << i for i in range(8)
                if all(bool(i & (1 << j)) == v for j, (_, v) in enumerate(normalized)))
    return Predicate(selectors, truth)


ALWAYS = all_of()
NEVER = Predicate((0, 0, 0), 0)


def common(*, cycle=HOLD, bit_clear=False, aux0=HOLD, aux1=HOLD,
           flag0=FLAG_HOLD, flag1=FLAG_HOLD, reset=False):
    return (int(reset) << 2 | int(bit_clear) << 3 | cycle << 4 |
            aux0 << 6 | aux1 << 8 | flag0 << 12 | flag1 << 14)


def rx(*, capture=False, event=False, match=0, **kwargs):
    return common(**kwargs) | int(capture) | match << 16 | int(event) << 20


def tx(*, mode=RELEASE, load=False, advance=False, clock=CLK_HOLD,
       gpio=0, event=False, **kwargs):
    return (common(**kwargs) | int(load) | int(advance) << 1 | mode << 10 |
            clock << 16 | int(event) << 18 | gpio << 19)


@dataclass
class State:
    name: str
    default: int
    branches: tuple = ()  # (Predicate, target label, action)
    advance: bool = False


@dataclass
class Program:
    states: list[State] = field(default_factory=list)

    def add(self, name, default, *branches, advance=False):
        if len(branches) > 2:
            raise ValueError("two conditional branches per state")
        self.states.append(State(name, default, branches, advance))
        return self

    def words(self):
        labels = {s.name: i for i, s in enumerate(self.states)}
        if len(labels) != len(self.states) or len(labels) > 64:
            raise ValueError("duplicate labels or more than 64 states")
        result = []
        for s in self.states:
            branches = list(s.branches) + [(NEVER, s.name, s.default)] * (2 - len(s.branches))
            (p1, target1, a1), (p2, target2, a2) = branches
            word = (p1.addresses << 113 | p2.addresses << 98 | p1.truth << 90 |
                    p2.truth << 82 | labels[target1] << 76 | labels[target2] << 70 |
                    int(s.advance) << 69 | s.default << 46 | a2 << 23 | a1)
            assert 0 <= word < 1 << 128
            result.append(word)
        return result

    def counts(self):
        """Count exact descriptors/actions in all initialized words, including constants."""
        predicates, actions = set(), set()
        for word in self.words():
            predicates.add(((word >> 113) & 0x7fff, (word >> 90) & 255))
            predicates.add(((word >> 98) & 0x7fff, (word >> 82) & 255))
            actions.update((word >> (23 * i)) & 0x7fffff for i in range(3))
        return {"states": len(self.states), "predicates": len(predicates),
                "actions": len(actions),
                "predicate_values": [f"{a:04x}:{t:02x}" for a, t in sorted(predicates)],
                "action_values": [f"{a:06x}" for a in sorted(actions)]}


def bits_msb(value, width=8):
    return [(value >> i) & 1 for i in range(width - 1, -1, -1)]


def bits_lsb(value, width=8):
    return bits_msb(value, width)[::-1]


def pack_bits(bits):
    """Host SPI always sends bit 7 first; pad only the end of the host stream."""
    padded = list(bits) + [0] * (-len(bits) % 8)
    return bytes(sum(b << (7 - j) for j, b in enumerate(padded[i:i+8]))
                 for i in range(0, len(padded), 8))


def unpack_bits(data):
    return [b for byte in data for b in bits_msb(byte)]


def busmap(pins):
    return sum(p << (3 * i) for i, p in enumerate(pins))


@dataclass
class Demo:
    name: str
    description: str
    rx: Program | None = None
    tx: Program | None = None
    registers: dict = field(default_factory=dict)
    payload: bytes = b""
    expected: dict = field(default_factory=dict)
    pins: dict = field(default_factory=dict)
    trigger: int | None = ARM
    notes: str = ""

    def reg(self, addr, value, width=1):
        for i, byte in enumerate(value.to_bytes(width, 'little')):
            self.registers[addr + i] = byte

    def setup(self, *, rx_pins=(), tx_pins=(), oe=0, od=0, clock_pin=None,
              idle=0, gpio_pins=(), gpio_initial=0, rx_bit_limit=0,
              tx_bit_limit=0, rx_cycle=0, tx_cycle=0, rx_preset=0, tx_aux0=0):
        if rx_pins:
            self.reg(0x08, busmap(rx_pins), 3)
            self.reg(0x0b, len(rx_pins) - 1)
        if tx_pins:
            self.reg(0x40, busmap(tx_pins), 3)
            self.reg(0x43, len(tx_pins) - 1)
        self.reg(0x15, rx_bit_limit, 2)
        self.reg(0x17, rx_cycle, 2)
        self.reg(0x1d, rx_preset, 2)
        self.reg(0x4d, tx_bit_limit, 2)
        self.reg(0x4f, tx_cycle, 2)
        self.reg(0x51, tx_aux0, 2)
        if clock_pin is not None:
            self.reg(0x59, clock_pin | 8 | (idle << 4))
        if gpio_pins:
            self.reg(0x5a, busmap(gpio_pins), 2)
            self.reg(0x5c, ((1 << len(gpio_pins)) - 1) | (gpio_initial << 4))
        self.reg(0x5d, od)
        self.reg(0x02, oe)  # programmed last by frames()

    def frames(self):
        """List of CS_N-delimited, MSB-first host SPI configuration frames."""
        frames = []
        for addr, value in sorted(self.registers.items()):
            if addr != 0x02:
                frames.append([0x80 | addr, value])
        for direction, program in [(0, self.rx), (0x80, self.tx)]:
            if program:
                image = encode_independent(program)
                for bank, words in [(0x20, image.predicates), (0x40, image.actions),
                                    (0, image.words)]:
                    for addr, word in enumerate(words):
                        frames.append([0xe0, direction | bank | addr,
                                       *word.to_bytes(5, 'little'), 1])
        frames.append([0x82, self.registers.get(0x02, 0)])
        return frames

    @property
    def run_frame(self):
        return [0x80, int(self.rx is not None) + 2 * int(self.tx is not None)]

    def counts(self):
        return {direction: p.counts() for direction, p in [('rx', self.rx), ('tx', self.tx)] if p}


def uart():
    """8N1, 1 Mbaud at 50 MHz, simultaneous transmit and receive."""
    n, data = 50, 0xa6
    t = Program()
    idle = tx(mode=ONE, load=True)
    start = tx(mode=ZERO, load=True, cycle=INC)
    send = tx(mode=DATA, load=True, cycle=INC)
    stop = tx(mode=ONE, cycle=INC)
    t.add('idle', idle, (all_of(ARM, READY), 'start', tx(mode=ZERO, load=True, cycle=CLEAR, bit_clear=True)))
    t.add('start', start, (all_of(CYCLE_LIMIT, READY), 'data', tx(mode=DATA, load=True, advance=True, cycle=CLEAR)))
    t.add('data', send, (all_of(CYCLE_LIMIT, BIT_LIMIT), 'stop', tx(mode=ONE, cycle=CLEAR)),
          (all_of(CYCLE_LIMIT, READY), 'data', tx(mode=DATA, load=True, advance=True, cycle=CLEAR)))
    t.add('stop', stop, (all_of(CYCLE_LIMIT), 'done', tx(mode=ONE, event=True)))
    t.add('done', tx(mode=ONE, event=True))
    r = Program()
    r.add('idle', rx(), (all_of(fall(1)), 'start_mid', rx(cycle=PRESET, bit_clear=True)))
    r.add('start_mid', rx(cycle=INC), (all_of(CYCLE_LIMIT, (1, False)), 'data', rx(cycle=CLEAR)),
          (all_of(CYCLE_LIMIT), 'idle', rx(cycle=CLEAR)))
    r.add('data', rx(cycle=INC), (all_of(BIT_LIMIT), 'stop', rx(cycle=INC)),
          (all_of(CYCLE_LIMIT, READY), 'data', rx(capture=True, cycle=CLEAR)))
    r.add('stop', rx(cycle=INC), (all_of(CYCLE_LIMIT, 1), 'done', rx(event=True)),
          (all_of(CYCLE_LIMIT), 'framing_error', rx(flag0=FLAG_SET)))
    r.add('done', rx(event=True))
    r.add('framing_error', rx())
    d = Demo('uart', 'UART 8N1, one byte per direction, LSB first', r, t,
             payload=pack_bits(bits_lsb(data)), expected={'tx_byte': data, 'bit_cycles': n},
             pins={'TX': 0, 'RX': 1, 'ARM': ARM})
    d.setup(rx_pins=[1], tx_pins=[0], oe=1, rx_bit_limit=8, tx_bit_limit=8,
            rx_cycle=n-1, tx_cycle=n-1, rx_preset=n//2)
    return d


def clocked_tx(*, cs=False, polarity=0, phase=0):
    """Clocked controller. CPHA=0 launches before the leading edge; CPHA=1 on it."""
    p = Program()
    idle_clock, active_clock = (CLK_HIGH, CLK_LOW) if polarity else (CLK_LOW, CLK_HIGH)
    inactive = 1 if cs else 0
    p.add('idle', tx(mode=RELEASE, load=True, clock=idle_clock, gpio=inactive),
          (all_of(ARM, READY), 'launch', tx(mode=DATA, load=True, clock=idle_clock, bit_clear=True)))
    if phase == 0:
        p.add('launch', tx(mode=DATA, load=True, clock=idle_clock),
              (all_of(READY), 'idle_half', tx(mode=DATA, load=True, advance=True, clock=idle_clock, cycle=CLEAR)))
        p.add('idle_half', tx(mode=DATA, load=True, clock=idle_clock, cycle=INC),
              (all_of(CYCLE_LIMIT), 'active_half', tx(mode=DATA, load=True, clock=active_clock, cycle=CLEAR)))
        p.add('active_half', tx(mode=DATA, load=True, clock=active_clock, cycle=INC),
              (all_of(CYCLE_LIMIT, BIT_LIMIT), 'end_hold', tx(mode=DATA, clock=idle_clock, cycle=CLEAR)),
              (all_of(CYCLE_LIMIT, READY), 'idle_half', tx(mode=DATA, load=True, advance=True, clock=idle_clock, cycle=CLEAR)))
    else:
        p.add('launch', tx(mode=DATA, load=True, clock=idle_clock),
              (ALWAYS, 'idle_half', tx(mode=DATA, load=True, clock=idle_clock, cycle=CLEAR)))
        p.add('idle_half', tx(mode=DATA, load=True, clock=idle_clock, cycle=INC),
              (all_of(CYCLE_LIMIT, READY), 'active_half', tx(mode=DATA, load=True, advance=True, clock=active_clock, cycle=CLEAR)))
        p.add('active_half', tx(mode=DATA, load=True, clock=active_clock, cycle=INC),
              (all_of(CYCLE_LIMIT,BIT_LIMIT), 'end_hold', tx(mode=DATA, clock=idle_clock, cycle=CLEAR)),
              (all_of(CYCLE_LIMIT), 'idle_half', tx(mode=DATA, load=True, clock=idle_clock, cycle=CLEAR)))
    p.add('end_hold', tx(mode=DATA, clock=idle_clock, cycle=INC),
          (all_of(CYCLE_LIMIT), 'done', tx(mode=RELEASE, clock=idle_clock, gpio=inactive, event=True)))
    p.add('done', tx(mode=RELEASE, clock=idle_clock, gpio=inactive, event=True))
    return p


def edge_rx(clock_pin, cs_pin=None, *, sample_rising=True):
    p = Program()
    terms = [rise(clock_pin) if sample_rising else fall(clock_pin), READY]
    if cs_pin is not None:
        terms.append((cs_pin, False))
    p.add('receive', rx(), (all_of(BIT_LIMIT), 'done', rx(event=True)),
          (all_of(*terms), 'receive', rx(capture=True)))
    p.add('done', rx(event=True))
    return p


def spi_master(mode=0):
    n = 12
    polarity, phase = mode >> 1, mode & 1
    name = 'spi_master' if mode == 0 else f'spi_master_mode{mode}'
    d = Demo(name, f'SPI controller mode {mode}, full-duplex 8-bit transaction',
             edge_rx(1, 3, sample_rising=polarity==phase), clocked_tx(cs=True, polarity=polarity, phase=phase),
             payload=bytes([0xa6]), expected={'tx_byte': 0xa6, 'half_cycles': n, 'mode': mode},
             pins={'MOSI': 0, 'SCLK': 1, 'MISO': 2, 'CS_N': 3, 'ARM': ARM})
    d.setup(rx_pins=[2], tx_pins=[0], oe=0x0b, clock_pin=1, idle=polarity, gpio_pins=[3], gpio_initial=1,
            rx_bit_limit=8, tx_bit_limit=8, tx_cycle=n-1)
    return d


def spi_slave(mode=0):
    p = Program()
    polarity, phase = mode >> 1, mode & 1
    launch_edge = fall(1) if polarity==phase else rise(1)
    p.add('idle', tx(mode=RELEASE, load=True),
          (all_of((3, False), READY), 'selected', tx(mode=DATA if phase==0 else RELEASE, advance=phase==0, load=True)))
    p.add('selected', tx(mode=DATA, load=True),
          (all_of(3), 'done', tx(mode=RELEASE, event=True)),
          (all_of(launch_edge, READY, (BIT_LIMIT, False)), 'selected', tx(mode=DATA, advance=True, load=True)))
    p.add('done', tx(mode=RELEASE, event=True))
    name = 'spi_slave' if mode == 0 else f'spi_slave_mode{mode}'
    d = Demo(name, f'SPI peripheral mode {mode}, external clock, one byte full duplex',
             edge_rx(1, 3, sample_rising=polarity==phase), p, payload=bytes([0x69]),
             expected={'tx_byte': 0x69, 'mode': mode}, pins={'MOSI': 0, 'SCLK': 1, 'MISO': 2, 'CS_N': 3}, trigger=None)
    d.setup(rx_pins=[0], tx_pins=[2], oe=4, rx_bit_limit=8, tx_bit_limit=8)
    return d


def jtag():
    # Six reset clocks, enter Shift-DR, shift an 8-bit private register, then
    # update and idle. Padding idle clocks keeps readback byte aligned.
    tms = [1]*6 + [0, 1, 0, 0] + [0]*7 + [1] + [1, 0] + [0]*4
    tdi = [0]*10 + bits_lsb(0x39) + [0]*6
    stream = [b for pair in zip(tdi, tms) for b in pair]
    d = Demo('jtag', 'JTAG controller, TAP reset and 8-bit DR scan',
             edge_rx(2), clocked_tx(),
             payload=pack_bits(stream), expected={'tms': tms, 'tdi': tdi, 'shift_offset': 10, 'half_cycles': 12},
             pins={'TDI': 0, 'TMS': 1, 'TCK': 2, 'TDO': 3, 'ARM': ARM})
    d.setup(rx_pins=[3], tx_pins=[0, 1], oe=7, clock_pin=2,
            rx_bit_limit=len(tms), tx_bit_limit=len(stream), tx_cycle=11)
    return d


def i2c(read=False, combined=False):
    """Single-controller standard-mode transaction, address 0x50, ACK/NACK and stretching."""
    n = 250  # 5 us low and high, plus synchronized line detection
    p = Program()
    def a(mode, clock, **kw):
        # Prefetch is enabled throughout this one-shot transaction; all
        # payload bytes are supplied before ARM. Stop prefetch on completion.
        kw.setdefault("load", True)
        return tx(mode=mode, clock=clock, **kw)
    idle = a(ONE, CLK_HOLD, load=True)
    p.add('idle', idle, (all_of(ARM, READY, 1), 'start', a(ZERO, CLK_HOLD, load=True, cycle=CLEAR, bit_clear=True, aux0=CLEAR, aux1=CLEAR)))
    p.add('start', a(ZERO, CLK_HOLD, load=True, cycle=INC),
          (all_of(CYCLE_LIMIT), 'launch', a(ZERO, CLK_LOW, load=True)))
    p.add('launch', a(ZERO, CLK_HOLD, load=True),
          (all_of(READY), 'data_low', a(DATA, CLK_HOLD, load=True, advance=True, cycle=CLEAR)))
    p.add('data_low', a(DATA, CLK_HOLD, load=True, cycle=INC),
          (all_of(CYCLE_LIMIT), 'data_wait_scl', a(DATA, CLK_HIGH, load=True)))
    p.add('data_wait_scl', a(DATA, CLK_HOLD, load=True),
          (all_of(1), 'data_high', a(DATA, CLK_HOLD, load=True, cycle=CLEAR)))
    p.add('data_high', a(DATA, CLK_HOLD, load=True, cycle=INC),
          (all_of(CYCLE_LIMIT, BIT_LIMIT), 'ack_low', a(ONE, CLK_LOW, load=True, cycle=CLEAR)),
          (all_of(CYCLE_LIMIT, READY), 'data_low', a(DATA, CLK_LOW, load=True, advance=True, cycle=CLEAR)))
    p.add('ack_low', a(ONE, CLK_HOLD, load=True, cycle=INC),
          (all_of(CYCLE_LIMIT), 'ack_wait_scl', a(ONE, CLK_HIGH, load=True)))
    p.add('ack_wait_scl', a(ONE, CLK_HOLD, load=True),
          (all_of(1), 'ack_high', a(ONE, CLK_HOLD, load=True, cycle=CLEAR)))
    if read:
        if combined:
            p.add('ack_high', a(ONE, CLK_HOLD, cycle=INC),
                  (all_of(CYCLE_LIMIT, (0, False)), 'after_ack', a(ONE, CLK_LOW, cycle=CLEAR, bit_clear=True, aux0=INC)),
                  (all_of(CYCLE_LIMIT), 'stop_low', a(ZERO, CLK_LOW, cycle=CLEAR)))
            p.add('after_ack', a(ONE, CLK_HOLD),
                  (all_of(FLAG0), 'read_low', a(ONE, CLK_HOLD, cycle=CLEAR, flag1=FLAG_SET)),
                  (ALWAYS, 'write_check', a(ONE, CLK_HOLD)))
            p.add('write_check', a(ONE, CLK_HOLD),
                  (all_of(AUX0_LIMIT), 'restart_low', a(ONE, CLK_HOLD, cycle=CLEAR)),
                  (ALWAYS, 'launch', a(ONE, CLK_HOLD)))
            p.add('restart_low', a(ONE, CLK_HOLD, cycle=INC),
                  (all_of(CYCLE_LIMIT), 'restart_wait', a(ONE, CLK_HIGH)))
            p.add('restart_wait', a(ONE, CLK_HOLD),
                  (all_of(1), 'restart_high', a(ONE, CLK_HOLD, cycle=CLEAR)))
            p.add('restart_high', a(ONE, CLK_HOLD, cycle=INC),
                  (all_of(CYCLE_LIMIT), 'start', a(ZERO, CLK_HOLD, cycle=CLEAR, flag0=FLAG_SET)))
        else:
            p.add('ack_high', a(ONE, CLK_HOLD, cycle=INC),
                  (all_of(CYCLE_LIMIT, (0, False)), 'read_low', a(ONE, CLK_LOW, cycle=CLEAR, flag1=FLAG_SET)),
                  (all_of(CYCLE_LIMIT), 'stop_low', a(ZERO, CLK_LOW, cycle=CLEAR, flag0=FLAG_SET)))
        p.add('read_low', a(ONE, CLK_HOLD, cycle=INC),
              (all_of(CYCLE_LIMIT), 'read_wait_scl', a(ONE, CLK_HIGH)))
        p.add('read_wait_scl', a(ONE, CLK_HOLD),
              (all_of(1), 'read_high', a(ONE, CLK_HOLD, cycle=CLEAR)))
        p.add('read_high', a(ONE, CLK_HOLD, cycle=INC),
              (all_of(CYCLE_LIMIT), 'read_next', a(ONE, CLK_LOW, cycle=CLEAR, aux1=INC)))
        p.add('read_next', a(ONE, CLK_HOLD, cycle=INC),
              (all_of(AUX1_LIMIT), 'nack_low', a(ONE, CLK_HOLD, cycle=INC)),
              (ALWAYS, 'read_low', a(ONE, CLK_HOLD, cycle=INC)))
        p.add('nack_low', a(ONE, CLK_HOLD, cycle=INC),
              (all_of(CYCLE_LIMIT), 'nack_wait', a(ONE, CLK_HIGH)))
        p.add('nack_wait', a(ONE, CLK_HOLD),
              (all_of(1), 'nack_high', a(ONE, CLK_HOLD, cycle=CLEAR)))
        p.add('nack_high', a(ONE, CLK_HOLD, cycle=INC),
              (all_of(CYCLE_LIMIT), 'stop_low', a(ZERO, CLK_LOW, cycle=CLEAR, flag1=FLAG_CLEAR)))
        r = Program()
        r.add('read', rx(), (all_of(BIT_LIMIT), 'done', rx(event=True)),
              (all_of(PARTNER, rise(1), READY), 'read', rx(capture=True)))
        r.add('done', rx(event=True))
    else:
        p.add('ack_high', a(ONE, CLK_HOLD, load=True, cycle=INC),
              (all_of(CYCLE_LIMIT, (0, False)), 'after_ack', a(ONE, CLK_LOW, load=True, cycle=CLEAR, bit_clear=True, aux0=INC)),
              (all_of(CYCLE_LIMIT), 'stop_low', a(ZERO, CLK_LOW, cycle=CLEAR, flag0=FLAG_SET)))
        p.add('after_ack', a(ONE, CLK_HOLD, load=True),
              (all_of(AUX0_LIMIT), 'stop_low', a(ZERO, CLK_HOLD, cycle=CLEAR)),
              (ALWAYS, 'launch', a(ONE, CLK_HOLD, load=True)))
        # Keep SDA released until the preceding ACK falling edge; the next
        # payload bit is launched while SCL is low.
        r = None
    p.add('stop_low', a(ZERO, CLK_HOLD, cycle=INC),
          (all_of(CYCLE_LIMIT), 'stop_wait_scl', a(ZERO, CLK_HIGH)))
    p.add('stop_wait_scl', a(ZERO, CLK_HOLD),
          (all_of(1), 'stop_high', a(ZERO, CLK_HOLD, cycle=CLEAR)))
    p.add('stop_high', a(ZERO, CLK_HOLD, cycle=INC),
          (all_of(CYCLE_LIMIT), 'done', a(ONE, CLK_HOLD, event=True, load=False)))
    p.add('done', a(ONE, CLK_HOLD, event=True, load=False))
    d = Demo('i2c_combined' if combined else 'i2c_read' if read else 'i2c_write',
             'I2C register write, repeated START, one-byte read and NACK' if combined else
             'I2C 7-bit address, one-byte read and NACK' if read else 'I2C 7-bit address, one-byte write with ACK handling',
             r, p, payload=bytes([0xa0,0x12,0xa1] if combined else [0xa1] if read else [0xa0, 0x5a]),
             expected={'address_byte': 0xa1 if read else 0xa0, 'data_byte': 0x5a,
                       'half_cycles': n, 'read': read, 'combined': combined},
             pins={'SDA': 0, 'SCL': 1, 'ARM': ARM},
             notes='Open drain; peer can hold SCL low. Single-controller transaction; no multi-controller arbitration.')
    d.setup(rx_pins=[0] if read else [], tx_pins=[0], oe=3, od=3, clock_pin=1, idle=1,
            rx_bit_limit=8, tx_bit_limit=8, tx_cycle=n-1, tx_aux0=2)
    d.reg(0x53, 8, 2)
    return d


def timed_tx(*, idle_mode=RELEASE):
    """One-shot, fixed-duration stream of groups, with a private ARM input."""
    p = Program()
    p.add('idle', tx(mode=idle_mode, load=True),
          (all_of(ARM, READY), 'launch', tx(mode=idle_mode, load=True, bit_clear=True)))
    p.add('launch', tx(mode=idle_mode, load=True),
          (all_of(READY), 'stream', tx(mode=DATA, advance=True, load=True, cycle=CLEAR)))
    p.add('stream', tx(mode=DATA, load=True, cycle=INC),
          (all_of(CYCLE_LIMIT, BIT_LIMIT), 'done', tx(mode=idle_mode, event=True)),
          (all_of(CYCLE_LIMIT, READY), 'stream', tx(mode=DATA, advance=True, load=True, cycle=CLEAR)))
    p.add('done', tx(mode=idle_mode, event=True))
    return p


def crc_msb(bits, width, poly, initial=0):
    remainder = initial
    for b in bits:
        feedback = ((remainder >> (width - 1)) & 1) ^ b
        remainder = ((remainder << 1) & ((1 << width) - 1)) ^ (poly if feedback else 0)
    return remainder


def can():
    """Host-encoded classical CAN base frame at a transceiver's digital interface."""
    ident, byte, n = 0x123, 0xa5, 100
    unstuffed = [0] + bits_msb(ident, 11) + [0, 0, 0] + bits_msb(1, 4) + bits_msb(byte)
    crc = crc_msb(unstuffed, 15, 0x4599)
    unstuffed += bits_msb(crc, 15)
    stuffed = []
    previous, run = None, 0
    arbitration_bits = 0
    for index, b in enumerate(unstuffed):
        stuffed.append(b)
        run = run + 1 if previous == b else 1
        previous = b
        if run == 5:
            previous, run = 1 - b, 1
            stuffed.append(previous)
        if index == 12:  # SOF + 11-bit identifier + RTR
            arbitration_bits = len(stuffed)
    ack_index = len(stuffed) + 1
    wire = stuffed + [1, 1, 1] + [1]*7 + [1]*3   # CRC delimiter, ACK slot/delimiter, EOF, intermission
    wire += [1] * (-len(wire) % 8)
    assert len(wire) <= 64
    r = Program()
    r.add('idle', rx(), (all_of(fall(1)), 'receive', rx(cycle=PRESET, bit_clear=True)))
    r.add('receive', rx(cycle=INC), (all_of(BIT_LIMIT), 'done', rx(event=True)),
          (all_of(CYCLE_LIMIT, READY), 'receive', rx(capture=True, cycle=CLEAR)))
    r.add('done', rx(event=True))
    # The host encodes the frame, while the FSM itself samples arbitration
    # and ACK at the midpoint. AUX0 locates the ACK slot in the stuffed stream;
    # AUX1 bounds the arbitration field. No on-chip polynomial logic is used.
    p = Program()
    wait = tx(mode=DATA, load=True, cycle=INC)
    clear = tx(mode=DATA, load=True, cycle=CLEAR)
    boundary = tx(mode=DATA, load=True, advance=True, cycle=CLEAR, aux0=INC, aux1=INC)
    advance = tx(mode=DATA, load=True, advance=True, cycle=CLEAR)
    p.add('idle', tx(mode=ONE, load=True),
          (all_of(ARM, READY), 'launch', tx(mode=ONE, load=True, bit_clear=True, aux0=CLEAR, aux1=CLEAR, flag0=FLAG_CLEAR)))
    p.add('launch', tx(mode=ONE, load=True), (all_of(READY), 'pre_first', boundary))
    p.add('pre_first', wait, (all_of(CYCLE_LIMIT, (AUX1_LIMIT, False)), 'arb_sample', clear),
          (all_of(CYCLE_LIMIT), 'pre_second', clear))
    p.add('arb_sample', wait,
          (all_of(0, (1, False)), 'arbitration_lost', tx(mode=ONE, flag1=FLAG_SET)),
          (ALWAYS, 'pre_second', wait))
    p.add('pre_second', wait, (all_of(CYCLE_LIMIT, AUX0_LIMIT), 'ack_first', advance),
          (all_of(CYCLE_LIMIT, READY), 'pre_first', boundary))
    p.add('ack_first', wait,
          (all_of(CYCLE_LIMIT, (1, False)), 'ack_second', tx(mode=DATA, load=True, cycle=CLEAR, flag0=FLAG_SET)),
          (all_of(CYCLE_LIMIT), 'ack_second', tx(mode=DATA, load=True, cycle=CLEAR, flag0=FLAG_CLEAR)))
    p.add('ack_second', wait, (all_of(CYCLE_LIMIT, READY), 'tail_first', advance))
    p.add('tail_first', wait, (all_of(CYCLE_LIMIT), 'tail_second', clear))
    p.add('tail_second', wait, (all_of(CYCLE_LIMIT, BIT_LIMIT), 'result', tx(mode=ONE)),
          (all_of(CYCLE_LIMIT, READY), 'tail_first', advance))
    p.add('result', tx(mode=ONE), (all_of(FLAG0), 'done_ack', tx(mode=ONE, event=True)),
          (ALWAYS, 'done_no_ack', tx(mode=ONE)))
    p.add('done_ack', tx(mode=ONE, event=True))
    p.add('done_no_ack', tx(mode=ONE))
    p.add('arbitration_lost', tx(mode=ONE))
    d = Demo('can_wire', 'Classical CAN base frame at 500 kbit/s, host CRC15/stuffing, live ACK and arbitration sample',
             r, p, payload=pack_bits(wire),
             expected={'identifier': ident, 'data': byte, 'crc': crc, 'wire_bits': wire,
                       'ack_index': ack_index, 'arbitration_bits': arbitration_bits, 'bit_cycles': n},
             pins={'TXD': 0, 'RXD': 1, 'ARM': ARM},
             notes='External CAN transceiver required. Host prepares CRC/stuffing. Mid-bit arbitration loss holds TXD recessive; successful TX event requires dominant ACK. No error frames, resynchronization, retransmission or autonomous ACK generation.')
    d.setup(rx_pins=[1], tx_pins=[0], oe=1, rx_cycle=n-1, tx_cycle=n//2-1, rx_preset=n//2,
            rx_bit_limit=len(wire), tx_bit_limit=len(wire), tx_aux0=ack_index)
    d.reg(0x53, arbitration_bits+1, 2)
    return d


def crc16_usb(data):
    value = 0xffff
    for byte in data:
        value ^= byte
        for _ in range(8):
            value = (value >> 1) ^ (0xa001 if value & 1 else 0)
    return value ^ 0xffff


def usb():
    """Low-speed digital DATA0 packet, with host-generated encoding and CRC."""
    data = bytes([0xff])
    crc = crc16_usb(data)
    packet = bytes([0x80, 0xc3]) + data + crc.to_bytes(2, 'little')
    raw = [b for byte in packet for b in bits_lsb(byte)]
    stuffed, run = [], 0
    for b in raw:
        stuffed.append(b)
        run = run + 1 if b else 0
        if run == 6:
            stuffed.append(0)
            run = 0
    # Low-speed J = D- high, D+ low. NRZI zero transitions, one holds.
    symbol = 2
    symbols = []
    for b in stuffed:
        if not b:
            symbol ^= 3
        symbols.append(symbol)
    symbols += [0, 0, 2]  # SE0 for two bit times, J for one bit time
    payload = pack_bits([b for s in symbols for b in bits_lsb(s, 2)])
    d = Demo('usb_low_speed_wire', 'Low-speed USB DATA0 digital NRZI packet, one payload byte',
             None, timed_tx(), payload=payload,
             expected={'data': list(data), 'crc': crc, 'raw_bits': raw, 'symbols': symbols, 'bit_cycles': 33},
             pins={'D+': 0, 'D-': 1, 'ARM': ARM},
             notes='Digital line-state test only. Host supplies CRC16, bit stuffing and NRZI. 33 cycles/bit at 50 MHz (~1.515 Mbit/s). No USB electrical compliance, receive clock recovery, token response, or enumeration.')
    d.setup(tx_pins=[0, 1], oe=3, tx_cycle=32, tx_bit_limit=2*len(symbols))
    return d


def ethernet():
    """10 Mbps TX-only MII frame with host padding and FCS."""
    body = bytes.fromhex('02000000000202000000000188b5') + bytes(range(46))
    fcs = zlib.crc32(body).to_bytes(4, 'little')
    frame = b'\x55'*7 + b'\xd5' + body + fcs
    nibbles = [n for byte in frame for n in [byte & 15, byte >> 4]]
    p = Program()
    p.add('idle', tx(mode=RELEASE, load=True),
          (all_of(ARM, READY), 'armed', tx(mode=DATA, load=True, bit_clear=True)))
    p.add('armed', tx(mode=DATA, load=True),
          (all_of(fall(5), READY), 'active', tx(mode=DATA, load=True, advance=True, gpio=1)))
    p.add('active', tx(mode=DATA, load=True, gpio=1),
          (all_of(fall(5), BIT_LIMIT), 'done', tx(mode=RELEASE, event=True)),
          (all_of(fall(5), READY), 'active', tx(mode=DATA, load=True, advance=True, gpio=1)))
    p.add('done', tx(mode=RELEASE, event=True))
    d = Demo('ethernet_mii_tx', '10 Mbps Ethernet MII transmit, minimum-size MAC frame plus preamble',
             None, p, payload=pack_bits([b for nibble in nibbles for b in bits_lsb(nibble, 4)]),
             expected={'frame': frame.hex(), 'nibbles': nibbles, 'fcs': fcs.hex(), 'clock_cycles': 20},
             pins={'TXD0': 0, 'TXD1': 1, 'TXD2': 2, 'TXD3': 3, 'TX_EN': 4, 'TX_CLK': 5, 'ARM': ARM},
             notes='External 10BASE-T PHY supplies 2.5 MHz TX_CLK and physical coding. Host computes FCS and continuously refills FIFO. No concurrent standard MII receive pins, PHY management, collision handling, or MAC CRC in RTL.')
    d.setup(tx_pins=[0, 1, 2, 3], oe=0x1f, gpio_pins=[4], tx_bit_limit=4*len(nibbles))
    return d


# Standard TAP graph for a programmable JTAG target. A simple streamed scan
# register is implemented by the RX/TX host FIFOs, not a fixed IDCODE block.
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


def jtag_target():
    r, t = Program(), Program()
    low = all_of(rise(2), (1, False))
    high = all_of(rise(2), 1)
    # Number states to make one outgoing transition implicit (self/next).
    # The graph is unchanged; reset remains at address zero.
    order = ['reset', 'exit1_dr', 'pause_dr', 'exit2_dr', 'update_dr', 'idle',
             'select_ir', 'capture_ir', 'shift_ir', 'exit1_ir', 'pause_ir',
             'exit2_ir', 'update_ir', 'select_dr', 'capture_dr', 'shift_dr']
    for name in order:
        zero, one = TAP[name]
        if name.startswith('shift_'):
            r.add(name, rx(), (high, one, rx(capture=True)),
                  (all_of(rise(2), READY), zero, rx(capture=True)))
            t.add(name, tx(mode=DATA, load=True), (high, one, tx(load=True)),
                  (all_of(fall(2), READY), name, tx(mode=DATA, load=True, advance=True)))
        else:
            r.add(name, rx(), (low, zero, rx()), (high, one, rx()))
            t.add(name, tx(load=True),
                  (low, zero, tx(mode=DATA if zero.startswith('shift_') else RELEASE, load=True)),
                  (high, one, tx(mode=DATA if one.startswith('shift_') else RELEASE, load=True)))
    d = Demo('jtag_target', 'JTAG target, 16-state TAP with streamed scan data', r, t,
             payload=pack_bits(bits_lsb(0xa6)), expected={'tdo': 0xa6, 'tdi': 0x39},
             pins={'TDI': 0, 'TMS': 1, 'TCK': 2, 'TDO': 3}, trigger=None,
             notes='Full TAP transition graph; scan payload supplied by host, no fixed IR/IDCODE or boundary register update hardware.')
    d.setup(rx_pins=[0], tx_pins=[3], oe=8)
    return d


def i2c_target():
    # Receive one addressed byte and one data byte. The rolling matcher
    # recognizes the address byte, the partner flags coordinate the ACK.
    r, t = Program(), Program()
    r.add('idle', rx(), (all_of(fall(0), 1), 'address', rx(bit_clear=True)))
    r.add('address', rx(), (all_of(BIT_LIMIT), 'address_check', rx()),
          (all_of(rise(1), READY), 'address', rx(capture=True)))
    r.add('address_check', rx(), (all_of(MATCH), 'ack_address', rx(flag1=FLAG_SET)),
          (ALWAYS, 'ignored', rx()))
    r.add('ack_address', rx(), (all_of(PARTNER), 'data', rx(flag1=FLAG_CLEAR, bit_clear=True)))
    r.add('data', rx(), (all_of(BIT_LIMIT), 'ack_data', rx(flag1=FLAG_SET)),
          (all_of(rise(1), READY), 'data', rx(capture=True)))
    r.add('ack_data', rx(), (all_of(PARTNER), 'done', rx(flag1=FLAG_CLEAR, event=True)))
    r.add('done', rx(event=True))
    r.add('ignored', rx())
    t.add('wait_request', tx(), (all_of(PARTNER, (1, False)), 'ack_low', tx(mode=ZERO)))
    t.add('ack_low', tx(mode=ZERO), (all_of(rise(1)), 'ack_high', tx(mode=ZERO)))
    t.add('ack_high', tx(mode=ZERO),
          (all_of(fall(1)), 'wait_clear', tx(flag1=FLAG_SET)))
    t.add('wait_clear', tx(), (all_of((PARTNER, False)), 'wait_request', tx(flag1=FLAG_CLEAR)))
    d = Demo('i2c_target', 'I2C target matching 7-bit address 0x50, write and ACK', r, t,
             expected={'address_byte': 0xa0, 'data_byte': 0x5a},
             pins={'SDA': 0, 'SCL': 1}, trigger=None,
             notes='One addressed write per reset; mismatched address is ignored. No clock stretching by this target or repeated START handling.')
    d.setup(rx_pins=[0], tx_pins=[0], oe=1, od=1, rx_bit_limit=8)
    d.reg(0x1f, 0xa0, 4)
    d.reg(0x23, 0xff, 4)
    d.reg(0x27, 8)
    return d


def sink_tx():
    # STREAM_CMD is inherently full duplex. Consume its dummy MOSI bits on
    # receive-only long transfers so the TX FIFO cannot overflow.
    return Program().add('discard', tx(mode=DATA, load=True, advance=True))


def usb_rx():
    sent = usb()
    symbols = sent.expected['symbols']
    # The actual RX stream is byte-oriented at the host port. Extend with
    # idle J cells after EOP so the final byte can be drained without underrun.
    count = ((len(symbols)+3)//4)*4
    r = Program()
    r.add('idle', rx(), (all_of(rise(0)), 'receive', rx(cycle=PRESET, bit_clear=True)))
    r.add('receive', rx(cycle=INC), (all_of(BIT_LIMIT), 'done', rx(event=True)),
          (all_of(CYCLE_LIMIT, READY), 'receive', rx(capture=True, cycle=CLEAR)))
    r.add('done', rx(event=True))
    d = Demo('usb_low_speed_rx', 'Fixed-rate low-speed USB digital line-state capture',
             r, sink_tx(), expected={**sent.expected, 'capture_symbols': count},
             pins={'D+': 0, 'D-': 1}, trigger=None,
             notes='Capture a known-length packet, decode NRZI, stuffing and CRC at host. No clock recovery or automatic packet length/EOP recognition. TX FSM discards host dummy bits, OE disabled.')
    d.setup(rx_pins=[0,1], tx_pins=[2], rx_cycle=32, rx_preset=16, rx_bit_limit=count*2)
    return d


def ethernet_rx():
    sent = ethernet()
    r = Program()
    r.add('idle', rx(), (all_of(4), 'receive', rx()))
    r.add('receive', rx(), (all_of((4, False)), 'done', rx(event=True)),
          (all_of(4, rise(5), READY), 'receive', rx(capture=True)))
    r.add('done', rx(event=True))
    d = Demo('ethernet_mii_rx', '10 Mbps Ethernet MII receive, minimum-size MAC frame',
             r, sink_tx(), expected=sent.expected,
             pins={'RXD0': 0, 'RXD1': 1, 'RXD2': 2, 'RXD3': 3, 'RX_DV': 4, 'RX_CLK': 5}, trigger=None,
             notes='External PHY and host FCS verification. Receive-only; TX FSM discards host dummy bits with outputs disabled.')
    d.setup(rx_pins=[0,1,2,3], tx_pins=[6])
    return d


def demos():
    return {d.name: d for d in [uart(), *(spi_master(m) for m in range(4)), *(spi_slave(m) for m in range(4)), i2c(), i2c(True), i2c(True, combined=True), i2c_target(),
                                jtag(), jtag_target(), can(), usb(), usb_rx(), ethernet(), ethernet_rx()]}
