#!/usr/bin/env python3
"""Annotate LibreLane post-route STA paths using the flattened CMOS5L netlist.

    python3 tools/trace_timing.py ../GDS_logs/runs/wokwi
    python3 tools/trace_timing.py ../GDS_logs/runs/wokwi --pin fanout3393/A
    python3 tools/trace_timing.py ../GDS_logs/runs/wokwi --net net3394

The final netlist preserves RTL names on register outputs and memory bits.
Clock/data buffer names are inserted by OpenROAD; follow their input nets to
recover the original driving logic. No design or constraint files are changed.
"""
import argparse
from collections import Counter
from pathlib import Path
import re

OUTPUT_PINS = {'X', 'Y', 'Q', 'Q_N', 'L_HI', 'L_LO'}
CELL_RE = re.compile(r'^\s*(sg13cmos5l_\w+)\s+(\S+)\s*\((.*?)\);', re.M | re.S)
PORT_RE = re.compile(r'\.(\w+)\s*\(\s*([^()]*?)\s*\)')
PATH_PIN_RE = re.compile(r'^\s*([\d.\s-]+)\s+[\^v]\s+(\S+)/(\w+)\s+\(sg13cmos5l_\w+\)')
VIOLATOR_RE = re.compile(r'^\[([^]]+)\]\s+(\S+)\s+->\s+(\S+)\s+:\s+(-?[\d.]+)', re.M)


def clean(name):
    return name.strip().lstrip('\\')


def read_netlist(path):
    cells = {}
    drivers = {}
    for match in CELL_RE.finditer(path.read_text()):
        typ, name, body = match.groups()
        name = clean(name)
        pins = {pin: clean(net) for pin, net in PORT_RE.findall(body)}
        cells[name] = (typ, pins)
        for pin, net in pins.items():
            if pin in OUTPUT_PINS:
                drivers[net] = (name, pin)
    return cells, drivers


def follow_buffers(net, cells, drivers):
    """Return root net, driving cell, and fanout/inverter chain."""
    chain = []
    visited = set()
    while net in drivers and net not in visited:
        visited.add(net)
        name, pin = drivers[net]
        typ, pins = cells[name]
        if '_buf_' not in typ and '_inv_' not in typ:
            return net, name, chain
        chain.append(name)
        net = pins['A']
    return net, None, chain


def label(net):
    """Translate flattened latch-array bits into row / bit addresses."""
    match = re.match(r'(.*\.(u_state_mem|u_lut_mem|u_action_mem))\.mem\[(\d+)\]$', net)
    if match:
        bank = match[2]
        width = 36 if bank == 'u_state_mem' else 23
        row, bit = divmod(int(match[3]), width)
        return f'{match[1]}[row {row}, bit {bit}]'
    return net


def output_name(instance, cells):
    typ, pins = cells.get(instance, ('', {}))
    return pins.get('Q', pins.get('X', pins.get('Y', instance)))


def show_cell(name, cells, drivers):
    typ, pins = cells[name]
    print(f'{name} ({typ})')
    for pin, net in pins.items():
        root, driver, chain = follow_buffers(net, cells, drivers)
        suffix = f' <- {label(root)} ({len(chain)} buffers/inverters)' if chain else ''
        if driver and driver != name:
            suffix += f' [driver {driver}]'
        print(f'  {pin:7s} {label(net)}{suffix}')


def show_pin(pin, cells, drivers):
    instance, sep, terminal = pin.rpartition('/')
    if not sep:
        show_cell(pin, cells, drivers)
        return
    net = cells[instance][1][terminal]
    print(f'{pin} is on {label(net)}')
    show_net(net, cells, drivers)


def show_net(net, cells, drivers):
    root, driver, chain = follow_buffers(net, cells, drivers)
    if chain:
        print('  buffer/inverter chain (sink to source): ' + ' <- '.join(chain))
    print(f'  root net: {label(root)}')
    if driver:
        show_cell(driver, cells, drivers)


def show_violators(report, cells):
    rows = VIOLATOR_RE.findall(report.read_text())
    if not rows:
        print('No violating paths reported.')
        return
    print(f'{len(rows)} violating endpoint paths; worst slack {min(float(r[3]) for r in rows):.4f} ns')
    for source, count in Counter(r[1] for r in rows).most_common(8):
        print(f'  {count:4d} paths from {source} = {output_name(source.rsplit("/", 1)[0], cells)}')
    destinations = Counter()
    for _, _, endpoint, _ in rows:
        signal = output_name(endpoint.rsplit('/', 1)[0], cells)
        # Group child modules while retaining top-level signal names.
        parts = signal.split('.')
        group = '.'.join(parts[:2]) if signal.startswith('u_fsm.') else parts[0]
        destinations[group.split('[')[0]] += 1
    print('Destination groups:')
    for group, count in destinations.most_common():
        print(f'  {count:4d}  {group}')


def read_path(path, number):
    index = 0
    lines = []
    with path.open() as stream:
        for line in stream:
            if line.startswith('Startpoint:'):
                index += 1
                if index > number:
                    break
            if index == number:
                lines.append(line)
    if not lines:
        raise ValueError(f'Path {number} was not found in {path}')
    return lines


def show_path(lines, cells, drivers):
    start = next(line.split(':', 1)[1].strip().split()[0] for line in lines if line.startswith('Startpoint:'))
    end = next(line.split(':', 1)[1].strip().split()[0] for line in lines if line.startswith('Endpoint:'))
    print(f'\nPath: {start} ({output_name(start, cells)}) -> {end} ({output_name(end, cells)})')
    print('  Data path only; times are cumulative STA arrival times in ns.')
    active = False
    buffers = []
    for line in lines:
        if 'data arrival time' in line:
            break
        if start not in cells and re.search(rf'\s{re.escape(start)}\s+\(in\)', line):
            active = True
            print('  ' + line.strip())
            continue
        match = PATH_PIN_RE.match(line)
        if not match:
            continue
        values, instance, pin = match.groups()
        time = float(values.split()[-1]); delta = float(values.split()[-2])
        if instance == start and pin in ('Q', 'Q_N'):
            active = True
        if not active:
            continue
        typ, ports = cells[instance]
        if pin not in OUTPUT_PINS and (instance != end or pin == 'CLK'):
            continue
        if '_buf_' in typ or '_inv_' in typ:
            buffers.append((instance, time))
            continue
        if buffers:
            print(f'  {buffers[-1][1]:8.3f}  {len(buffers)} buffer/inverter stages ({buffers[0][0]} .. {buffers[-1][0]})')
            buffers.clear()
        net = ports[pin]
        print(f'  {time:8.3f}  +{delta:5.3f}  {instance}/{pin} {typ.removeprefix("sg13cmos5l_")} -> {label(net)}')
        # Side inputs with retained RTL names reveal which memory and
        # datapath controls a numbered combinational cell is selecting.
        if not typ.startswith('sg13cmos5l_df'):
            hints = []
            for side, side_net in ports.items():
                if side in OUTPUT_PINS:
                    continue
                root, _, _ = follow_buffers(side_net, cells, drivers)
                if not re.fullmatch(r'(_\d+_|net\d+)', root):
                    hints.append(f'{side}={label(root)}')
            if hints:
                print('             ' + ', '.join(hints))
    if buffers:
        print(f'  {buffers[-1][1]:8.3f}  {len(buffers)} buffer/inverter stages')
    slack_line = next((line.strip() for line in lines if 'slack (' in line), None)
    if slack_line:
        print(f'  {slack_line}')


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('run', type=Path, help='LibreLane run directory (contains final/nl)')
    parser.add_argument('--corner', default='nom_slow_1p08V_125C')
    parser.add_argument('--path', type=int, default=1, help='One-based path number in max.rpt')
    selection = parser.add_mutually_exclusive_group()
    selection.add_argument('--pin', help='Inspect a synthesized instance or instance/pin instead of a timing path')
    selection.add_argument('--net', help='Trace a synthesized net back through its inserted buffers')
    parser.add_argument('--report', type=Path, help='Use another full-clock-expanded STA path report')
    args = parser.parse_args()
    netlists = list((args.run / 'final/nl').glob('*.v'))
    if len(netlists) != 1:
        parser.error('expected one final/nl/*.v netlist in the run directory')
    reports = sorted(args.run.glob('*-openroad-stapostpnr'))
    if not reports and not (args.pin or args.net or args.report):
        parser.error('no post-PnR STA report directory found')
    cells, drivers = read_netlist(netlists[0])
    if args.pin:
        show_pin(args.pin, cells, drivers)
    elif args.net:
        show_net(clean(args.net), cells, drivers)
    elif args.report:
        show_path(read_path(args.report, args.path), cells, drivers)
    else:
        corner = reports[-1] / args.corner
        show_violators(corner / 'violator_list.rpt', cells)
        show_path(read_path(corner / 'max.rpt', args.path), cells, drivers)


if __name__ == '__main__':
    main()
