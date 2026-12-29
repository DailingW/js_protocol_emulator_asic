"""Compare one-engine runtime timing with SRAM and 32-entry register tables."""
import argparse
from concurrent.futures import ThreadPoolExecutor
import json
from pathlib import Path
import re
import subprocess
import tempfile

HERE = Path(__file__).resolve().parent
SOURCES = [
    '../../src/pkg/fsm_ctrl_pkg.sv', '../../src/pkg/fsm_misc_pkg.sv',
    '../../src/datapath/fsm.sv', '../../src/datapath/misc.sv',
    '../../src/sram/sram.sv', '../../src/sram/sram_banks.sv',
    '../../src/sram/sram_logic.sv', 'engine.sv',
]
VARIANTS = {
    'sram': (1, 0, 0, 0),
    'on_demand': (0, 0, 0, 0),
    'precomputed': (0, 1, 0, 0),
    'precomputed_parallel_actions': (0, 1, 1, 0),
    'latch_on_demand': (0, 0, 0, 1),
    'latch_precomputed': (0, 1, 0, 1),
}
CORNERS = {'typical': 'typ_1p20V_25C', 'slow': 'slow_1p08V_125C'}


def launch(command, cwd=HERE):
    result = subprocess.run(command, cwd=cwd, capture_output=True, text=True)
    if result.returncode or re.search(r'^Error:', result.stdout, re.MULTILINE):
        raise RuntimeError(f'{command[0]} failed:\n{result.stdout[-5000:]}\n{result.stderr[-2000:]}')
    return result.stdout


def register_groups(netlist):
    """Identify mapped FFs by the name of their Q net, for STA endpoint groups."""
    groups = {name: [] for name in ('config', 'state', 'action', 'misc')}
    for instance in re.finditer(r'\bsg13cmos5l_\w+\s+(\w+)\s+\((.*?)\);', netlist, re.S):
        q = re.search(r'\.Q\(([^)]+)\)', instance[2])
        if not q:
            continue
        net = q[1]
        for name, pattern in {
            'config': r'compressed\.(program_mem|predicate_mem|action_mem)',
            'state': r'state_q', 'action': r'action_q', 'misc': r'u_misc\.',
        }.items():
            if re.search(pattern, net):
                groups[name].append(instance[1])
    return groups


def synthesize(name, mapping, args, temp, typical_lib):
    sram, precompute, parallel, latch = VARIANTS[name]
    netlist = temp / f'{name}_{mapping}.v'
    options = (f'-G SRAM={sram} -G PRECOMPUTE={precompute} '
               f'-G PARALLEL_ACTIONS={parallel} -G LATCH_STORAGE={latch}')
    abc_options = f'-constr {temp}/abc.constr -D 12000' if mapping == 'buffered' else ''
    latch_map = 'techmap -map latch_map.v; ' if latch else ''
    script = (f'read_slang --top timing_engine {options} {" ".join(SOURCES)}; '
              f'synth -top timing_engine -flatten; {latch_map}dfflibmap -liberty "{typical_lib}"; '
              f'abc -liberty "{typical_lib}" {abc_options}; stat -liberty "{typical_lib}"; '
              f'write_verilog -noattr "{netlist}"')
    output = launch([args.yosys, '-Q', '-T', '-m', 'slang', '-p', script])
    area = float(re.search(r'Chip area for module .*?: ([\d.]+)', output)[1])
    return netlist, area, register_groups(netlist.read_text())


def analyze(netlist, groups, stdcell_lib, sram_lib, args, temp, label):
    # Config values are arbitrary but stable during execution. Runtime state
    # and datapath launches remain timed through every config mux; programming
    # timing is a different operating mode and is excluded here.
    lines = [
        f'read_liberty {{{stdcell_lib}}}', f'read_liberty {{{sram_lib}}}',
        f'read_verilog {{{netlist}}}', 'link_design timing_engine',
        'create_clock -period 20 [get_ports clk]',
        'set_case_analysis 1 [get_ports {rst_n run}]',
        'set_case_analysis 0 [get_ports {state_we pred_we action_we}]',
        'set_input_delay -clock clk 0.5 [get_ports {pads* status* accepted_bits*}]',
        'set_output_delay -clock clk 0.5 [all_outputs]', 'set_load 0.01 [all_outputs]',
        'set_false_path -from [get_ports {write_addr* write_data* bit_limit* cycle_limit* aux0_limit* aux1_limit* cycle_preset*}]',
    ]
    if groups['config']:
        cells = '[get_cells {' + ' '.join(groups['config']) + '}]'
        lines.extend([f'set_false_path -from {cells}', f'set_false_path -to {cells}'])
    for name in ('overall', 'state', 'action', 'misc'):
        lines.append(f'puts "=== {name} ==="')
        command = 'report_checks -path_delay max -format full_clock_expanded -fields {slew cap fanout} -group_path_count 1 -digits 3'
        if name != 'overall':
            command += ' -to [get_pins {' + ' '.join(cell + '/D' for cell in groups[name]) + '}]'
        lines.append(command)
    lines.extend(['report_worst_slack -max', 'exit'])
    script = temp / f'{label}.tcl'
    script.write_text('\n'.join(lines) + '\n')
    output = launch([args.sta, '-no_init', '-exit', str(script)])
    paths = {}
    for group, body in re.findall(r'=== (\w+) ===\n(.*?)(?=\n===|\Z)', output, re.S):
        slack = float(re.search(r'([\d.-]+)\s+slack \((?:MET|VIOLATED)\)', body)[1])
        paths[group] = {'slack_ns': slack, 'required_period_ns': round(20 - slack, 3)}
    if args.reports:
        (args.reports / f'{label}.rpt').write_text(output)
    return paths


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('pdk', type=Path, help='IHP-Open-PDK directory')
    parser.add_argument('--yosys', default='yosys')
    parser.add_argument('--sta', default='sta')
    parser.add_argument('--reports', type=Path, help='Optional directory for full OpenSTA path reports')
    parser.add_argument('--jobs', type=int, default=4)
    args = parser.parse_args()
    if args.reports:
        args.reports = args.reports.resolve()
        args.reports.mkdir(parents=True, exist_ok=True)
    pdk = args.pdk.resolve()
    stdcell = pdk / 'ihp-sg13cmos5l/libs.ref/sg13cmos5l_stdcell/lib'
    sram = pdk / 'ihp-sg13g2/libs.ref/sg13g2_sram/lib'
    typical_lib = stdcell / 'sg13cmos5l_stdcell_typ_1p20V_25C.lib'
    with tempfile.TemporaryDirectory(prefix='protocol-timing-') as directory:
        temp = Path(directory)
        (temp / 'abc.constr').write_text('set_driving_cell sg13cmos5l_buf_4\nset_load 10.0\n')
        def measure(pair):
            name, mapping = pair
            netlist, area, groups = synthesize(name, mapping, args, temp, typical_lib)
            if name != 'sram' and len(groups['config']) != 2624:
                raise RuntimeError(f'{name}: expected 2624 config bits, found {len(groups["config"])}')
            result = {'architecture': name, 'mapping': mapping, 'stdcell_area_um2': area,
                      'sram_area_um2': round(2 * 784.48 * 64.36, 3) if name == 'sram' else 0,
                      'configuration_bits': 8192 if name == 'sram' else len(groups['config']), 'corners': {}}
            for corner, suffix in CORNERS.items():
                result['corners'][corner] = analyze(
                    netlist, groups, stdcell / f'sg13cmos5l_stdcell_{suffix}.lib',
                    sram / f'RM_IHPSG13_1P_64x64_c2_bm_bist_{suffix}.lib', args, temp,
                    f'{name}_{mapping}_{corner}')
            return result
        with ThreadPoolExecutor(max_workers=args.jobs) as pool:
            rows = list(pool.map(measure, [(name, mapping) for name in VARIANTS for mapping in ('area', 'buffered')]))
    print(json.dumps({'clock_period_ns': 20, 'results': rows}, indent=2))


if __name__ == '__main__':
    main()
