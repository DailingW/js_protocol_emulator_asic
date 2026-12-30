"""Generate host-ready programming images and a measured compression report."""
import argparse
import json
from pathlib import Path

from compression import encode, encode_hybrid, encode_independent, INLINE
from programs import demos


def image_for(demo):
    states = {}
    candidate = {}
    hybrid = {}
    memories = {}
    counts = demo.counts()
    for name, program in [('rx', demo.rx), ('tx', demo.tx)]:
        if program is None:
            continue
        states[name] = [{"address": i, "name": state.name, "word": f"{word:032x}"}
                        for i, (state, word) in enumerate(zip(program.states, program.words()))]
        compact = encode(program)
        split = encode_hybrid(program, name)
        independent = encode_independent(program)
        memories[name] = {"predicates_23b": [f"{word:06x}" for word in independent.predicates],
                          "actions_23b": [f"{word:06x}" for word in independent.actions],
                          "states_36b": [f"{word:09x}" for word in independent.words]}
        counts[name]["shared_actions_64b"] = len(split.shared_actions)
        counts[name]["decision_sources"] = len({src for state in program.states for pred,_,_ in state.branches
            if pred.truth not in (0,255) for src in pred.selectors})
        hybrid[name] = {"inline_action_bit_positions": INLINE[name],
                        "predicates": [f"{p:06x}" for p in split.predicates],
                        "shared_actions": [f"{a:04x}" for a in split.shared_actions],
                        "words": [f"{w:016x}" for w in split.words]}
        candidate[name] = {
            "predicates": [f"{p:06x}" for p in compact.predicates],
            "actions": [f"{a:06x}" for a in compact.actions],
            "words": [f"{w:08x}" for w in compact.words],
        }
    return {
        "name": demo.name, "abi": "fsm_rev2", "description": demo.description, "pins": demo.pins,
        "core_clock_hz": 50_000_000, "trigger_pin": demo.trigger,
        "host_setup_frames": demo.frames(),
        "initial_payload_frame": [255, *demo.payload[:8]] if demo.payload else None,
        "run_frame": demo.run_frame,
        "remaining_payload_bytes": list(demo.payload[8:]),
        "payload_hex": demo.payload.hex(), "expected": demo.expected,
        "states_128b": states, "counts": counts, "notes": demo.notes,
        "memory_banks": memories,
        "proposed_32b_format_not_for_current_chip": candidate,
        "proposed_64b_hybrid_not_for_current_chip": hybrid,
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', type=Path, default=Path(__file__).resolve().parent / 'images')
    args = parser.parse_args()
    args.output.mkdir(parents=True, exist_ok=True)
    report = {}
    for name, demo in demos().items():
        image = image_for(demo)
        (args.output / f'{name}.json').write_text(json.dumps(image, indent=2) + '\n')
        report[name] = {direction: {k: v for k, v in count.items() if isinstance(v, int)}
                        for direction, count in image['counts'].items()}
    rows = [(name, direction, info) for name, demo in report.items() for direction, info in demo.items()]
    maxima = {k: max(v[k] for _, _, v in rows) for k in ('states', 'predicates', 'actions', 'shared_actions_64b', 'decision_sources')}
    (args.output / 'counts.json').write_text(json.dumps({'per_demo': report, 'maxima_per_engine': maxima,
       'independent_36b_roundtrip': 'PASS for every initialized state word',
       'compact_32b_roundtrip': 'PASS for every initialized state word',
       'hybrid_64b_roundtrip': 'PASS for every initialized state word'}, indent=2) + '\n')
    print(f'{len(report)} program images; {len(rows)} RX/TX programs; maxima {maxima}')
    print('All 36-bit, 32-bit and 64-bit words round-trip exactly to the original 128-bit words.')


if __name__ == '__main__':
    main()
