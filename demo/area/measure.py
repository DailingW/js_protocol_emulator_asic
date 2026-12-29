"""Measure candidate decoder areas using Yosys and the CMOS5L Liberty."""
import argparse
import json
from pathlib import Path
import re
import subprocess


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('liberty', type=Path, help='sg13cmos5l_stdcell_typ_1p20V_25C.lib')
    parser.add_argument('--yosys', default='yosys')
    args = parser.parse_args()
    here = Path(__file__).resolve().parent
    liberty = '"' + str(args.liberty.resolve()) + '"'
    map_script = f'dfflibmap -liberty {liberty}; abc -liberty {liberty}; stat -liberty {liberty}'

    def measure(script, *, slang=False):
        cmd = [args.yosys, '-Q', '-T'] + (['-m', 'slang'] if slang else []) + ['-p', script + '; ' + map_script]
        output = subprocess.check_output(cmd, text=True, cwd=here)
        match = re.search(r'Chip area for module .*?: ([\d.]+)', output)
        if not match:
            raise RuntimeError('Yosys produced no mapped-area metric')
        return float(match[1])

    original = measure('read_slang --top fsm ' + ' '.join('../../src/'+p for p in
                       ('pkg/fsm_ctrl_pkg.sv','pkg/fsm_misc_pkg.sv','datapath/fsm.sv')) +
                       '; synth -top fsm -flatten', slang=True)
    result = {'current_decoder_um2': original, 'candidates': []}
    for module, sizes in [('compact', [(8,8),(12,24),(16,32)]), ('hybrid', [(8,8),(12,10),(16,16)])]:
        for np, na in sizes:
            for pre in (0,1):
                area = measure(f'read_verilog {module}.v; hierarchy -top {module} '
                               f'-chparam NP {np} -chparam NA {na} -chparam PRECOMPUTE {pre}; '
                               f'synth -top {module} -flatten')
                result['candidates'].append({'format': module, 'predicates': np, 'actions': na,
                                             'precomputed_predicates': bool(pre), 'decoder_um2': area})
    print(json.dumps(result, indent=2))


if __name__ == '__main__':
    main()
