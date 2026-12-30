"""Proposed compact ABI: losslessly encode the demo graphs, not production RTL.

The existing ABI has two full 6-bit targets. This format uses one explicit
6-bit target and one implicit target (current state or current+1). A bit
chooses which priority branch is explicit. Both LUTs and all three full
23-bit actions remain independently indexed. No execution phase is added.
"""
from dataclasses import dataclass


@dataclass
class IndependentImage:
    """Revision 2: 32 entries per table, independent 5-bit IDs and targets."""
    predicates: list[int]
    actions: list[int]
    words: list[int]

    def decode(self, address):
        word = self.words[address]
        p1, p2 = self.predicates[word & 31], self.predicates[(word >> 5) & 31]
        a1, a2, a3 = (self.actions[(word >> shift) & 31] for shift in (10, 15, 20))
        t1, t2 = (word >> 25) & 31, (word >> 30) & 31
        return ((p1 >> 8) << 113 | (p2 >> 8) << 98 | (p1 & 255) << 90 |
                (p2 & 255) << 82 | t1 << 76 | t2 << 70 | (word >> 35) << 69 |
                a3 << 46 | a2 << 23 | a1)


def encode_independent(program):
    original = program.words()
    predicates = sorted({p for w in original for p in (
        ((w >> 113) & 0x7fff) << 8 | (w >> 90) & 255,
        ((w >> 98) & 0x7fff) << 8 | (w >> 82) & 255)})
    actions = sorted({(w >> (i * 23)) & 0x7fffff for w in original for i in range(3)})
    if max(len(original), len(predicates), len(actions)) > 32:
        raise ValueError('program exceeds a revision 2 table capacity of 32 entries')
    packed = []
    for w in original:
        p1 = ((w >> 113) & 0x7fff) << 8 | (w >> 90) & 255
        p2 = ((w >> 98) & 0x7fff) << 8 | (w >> 82) & 255
        t1, t2 = (w >> 76) & 63, (w >> 70) & 63
        if t1 >= 32 or t2 >= 32:
            raise ValueError('revision 2 jump target exceeds state 31')
        packed.append(predicates.index(p1) | predicates.index(p2) << 5 |
                      actions.index(w & 0x7fffff) << 10 |
                      actions.index((w >> 23) & 0x7fffff) << 15 |
                      actions.index((w >> 46) & 0x7fffff) << 20 |
                      t1 << 25 | t2 << 30 | ((w >> 69) & 1) << 35)
    image = IndependentImage(predicates, actions, packed)
    assert [image.decode(i) for i in range(len(packed))] == original
    return image


@dataclass
class CompactImage:
    predicates: list[int]  # {three 5-bit input selectors, 8-bit truth table}
    actions: list[int]     # exact 23-bit action words
    words: list[int]

    def decode(self, address):
        word = self.words[address]
        pred1 = self.predicates[word & 15]
        pred2 = self.predicates[(word >> 4) & 15]
        action1 = self.actions[(word >> 8) & 31]
        action2 = self.actions[(word >> 13) & 31]
        default_action = self.actions[(word >> 18) & 31]
        explicit = (word >> 23) & 63
        implicit = (address + ((word >> 30) & 1)) & 63
        target1, target2 = (implicit, explicit) if word & (1 << 29) else (explicit, implicit)
        return ((pred1 >> 8) << 113 | (pred2 >> 8) << 98 |
                (pred1 & 255) << 90 | (pred2 & 255) << 82 |
                target1 << 76 | target2 << 70 | (word >> 31) << 69 |
                default_action << 46 | action2 << 23 | action1)


def encode(program):
    original = program.words()
    predicates = sorted({p for w in original for p in [((w >> 113) & 0x7fff) << 8 | (w >> 90) & 255,
                                                       ((w >> 98) & 0x7fff) << 8 | (w >> 82) & 255]})
    actions = sorted({(w >> (i*23)) & 0x7fffff for w in original for i in range(3)})
    if len(predicates) > 16 or len(actions) > 32:
        raise ValueError('program exceeds 16 predicates or 32 actions')
    packed = []
    for address, w in enumerate(original):
        pred1 = ((w >> 113) & 0x7fff) << 8 | (w >> 90) & 255
        pred2 = ((w >> 98) & 0x7fff) << 8 | (w >> 82) & 255
        target1, target2 = (w >> 76) & 63, (w >> 70) & 63
        implicit_targets = (address, (address + 1) & 63)
        if target2 in implicit_targets:
            explicit, implicit, explicit_branch = target1, target2, 0
        elif target1 in implicit_targets:
            explicit, implicit, explicit_branch = target2, target1, 1
        else:
            raise ValueError(f'{program.states[address].name}: both targets arbitrary; re-number states or use the full-target format')
        packed.append(predicates.index(pred1) | predicates.index(pred2) << 4 |
                      actions.index(w & 0x7fffff) << 8 | actions.index((w >> 23) & 0x7fffff) << 13 |
                      actions.index((w >> 46) & 0x7fffff) << 18 | explicit << 23 |
                      explicit_branch << 29 | int(implicit != address) << 30 |
                      ((w >> 69) & 1) << 31)
    image = CompactImage(predicates, actions, packed)
    assert [image.decode(i) for i in range(len(packed))] == original, 'compact round-trip changed ABI bits'
    return image


# A 64-bit compromise: two full jump targets, two 4-bit predicate indices,
# and three 14-bit action descriptors (10 inline bits + 4-bit shared index).
# The remaining 13 bits of each 23-bit action are stored in the shared table.
INLINE = {
    'tx': (0, 1, 10, 11, 16, 17, 19, 20, 21, 22),  # load/advance, data mode, clock, GPIO
    'rx': (0, 1, 2, 16, 17, 18, 19, 20, 21, 22),    # capture, commit, reset, match/CRC/event/reserved
}


def collect_bits(value, positions):
    return sum(((value >> bit) & 1) << index for index, bit in enumerate(positions))


def distribute_bits(value, positions):
    return sum(((value >> index) & 1) << bit for index, bit in enumerate(positions))


@dataclass
class HybridImage:
    direction: str
    predicates: list[int]
    shared_actions: list[int]
    words: list[int]

    def decode_action(self, descriptor):
        inline = INLINE[self.direction]
        shared = tuple(i for i in range(23) if i not in inline)
        return (distribute_bits(descriptor & 1023, inline) |
                distribute_bits(self.shared_actions[descriptor >> 10], shared))

    def decode(self, address):
        word = self.words[address]
        p1, p2 = self.predicates[word & 15], self.predicates[(word >> 4)&15]
        return ((p1 >> 8) << 113 | (p2 >> 8) << 98 | (p1 & 255) << 90 | (p2 & 255) << 82 |
                ((word >> 8) & 63) << 76 | ((word >> 14) & 63) << 70 | ((word >> 20) & 1) << 69 |
                self.decode_action((word >> 49) & 0x3fff) << 46 |
                self.decode_action((word >> 35) & 0x3fff) << 23 |
                self.decode_action((word >> 21) & 0x3fff))


def encode_hybrid(program, direction):
    original = program.words()
    predicates = sorted({p for w in original for p in [((w >> 113) & 0x7fff) << 8 | (w >> 90) & 255,
                                                       ((w >> 98) & 0x7fff) << 8 | (w >> 82) & 255]})
    inline = INLINE[direction]
    shared = tuple(i for i in range(23) if i not in inline)
    actions = sorted({collect_bits((w >> (i*23)) & 0x7fffff, shared) for w in original for i in range(3)})
    if len(predicates)>16 or len(actions)>16:
        raise ValueError('program exceeds hybrid predicate/shared-action capacity')
    def descriptor(action):
        return collect_bits(action, inline) | actions.index(collect_bits(action, shared)) << 10
    packed = []
    for w in original:
        p1 = ((w >> 113) & 0x7fff) << 8 | (w >> 90) & 255
        p2 = ((w >> 98) & 0x7fff) << 8 | (w >> 82) & 255
        packed.append(predicates.index(p1) | predicates.index(p2) << 4 |
                      ((w >> 76) & 63) << 8 | ((w >> 70) & 63) << 14 | ((w >> 69) & 1) << 20 |
                      descriptor(w & 0x7fffff) << 21 | descriptor((w >> 23) & 0x7fffff) << 35 |
                      descriptor((w >> 46) & 0x7fffff) << 49)
    image = HybridImage(direction, predicates, actions, packed)
    assert [image.decode(i) for i in range(len(packed))] == original, '64-bit hybrid round-trip mismatch'
    return image
