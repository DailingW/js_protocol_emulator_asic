# SRAM floorplan and OpenROAD PDN inspection

This guide reproduces the SRAM placement and power-grid visualization independently of a full Tiny Tapeout hardening run. It covers synthesis, fixed macro placement, power-stripe extension, the OpenROAD GUI, and the floorplanning power-connectivity checks. Use a fresh run after changing the RTL, floorplan, PDK, or timing constraints.

The authoritative physical configuration is [`src/config.json`](../src/config.json). The SRAM interface and physical design details are in [`src/sram/README.md`](../src/sram/README.md). The core and SPI timing constraints are in [`src/timing.sdc`](../src/timing.sdc).

## 1. Understand the expected floorplan

The CMOS5L 8×4 tile is **1,724.16 × 710.64 µm**. There are four `RM_IHPSG13_1P_64x64_c2_bm_bist` hard SRAM macros, each **784.48 × 64.36 µm**. Each RX/TX pair supplies one 128-bit state word per system-clock cycle. The four macros use about 16.5% of the tile area.

The SRAM's signal pins are on Metal2 along one long edge. In OpenROAD, orientation `FS` (`MX`) places those pins on the top edge and `N` (`R0`) places them on the bottom edge. Metal2 has preferred vertical routing, Metal3 horizontal routing, and Metal4 vertical routing.

### Centered comparison layout

The centered comparison was checked using two inward-facing pairs near the top and bottom of the tile. It leaves the fixed Tiny Tapeout signal pins at the top-left clear of the macros.

```text
┌─────────────────────────────────────────────────┐
│ TT signal pins                                  │
│           ┌─────────────────────────┐           │
│           │ RX high (N)   pins ↓    │           │
│           └─────────────────────────┘           │
│  ← escape     RX routing channel      escape →  │
│           ┌─────────────────────────┐           │
│           │ RX low (FS)   pins ↑    │           │
│           └─────────────────────────┘           │
│                                                 │
│              Open standard-cell area            │
│                                                 │
│           ┌─────────────────────────┐           │
│           │ TX high (N)   pins ↓    │           │
│           └─────────────────────────┘           │
│  ← escape     TX routing channel      escape →  │
│           ┌─────────────────────────┐           │
│           │ TX low (FS)   pins ↑    │           │
│           └─────────────────────────┘           │
└─────────────────────────────────────────────────┘
```

| Synthesized instance | Lower-left position (µm) | Orientation |
|---|---|---|
| `u_fsm.u_state_mem_rx.u_banks.u_hi` | `(452.96, 638.82)` | `N` |
| `u_fsm.u_state_mem_rx.u_banks.u_lo` | `(452.96, 468.72)` | `FS` |
| `u_fsm.u_state_mem_tx.u_banks.u_hi` | `(452.96, 173.88)` | `N` |
| `u_fsm.u_state_mem_tx.u_banks.u_lo` | `(452.96, 3.78)` | `FS` |

The two pin-facing channels are 105.74 µm tall. The left and right corridors are 452.96 and 486.72 µm wide. All four memories occupy the same x-range, so their power columns align. At the time of this comparison, the committed `src/config.json` used the earlier two-column bottom layout. The local comparison procedure below reproduces the centered candidate without requiring a permanent configuration change.

## 2. Prepare the local tools

Start in the ASIC project root. This workspace has the LibreLane repository and IHP PDK in sibling directories.

```bash
cd /Users/dailingwu/Documents/TINYTAPEOUT/js_protocol_emulator_asic
nix-shell ../librelane/shell.nix
```

Inside the Nix shell, or another environment containing LibreLane, OpenROAD, Yosys/Slang, and Python with PyYAML, set the tool paths.

```bash
export PDK_ROOT="$PWD/../pdk/IHP-Open-PDK"
export PDK=ihp-sg13cmos5l
export PYTHONPATH="$PWD${PYTHONPATH:+:$PYTHONPATH}"
export PYTHONDONTWRITEBYTECODE=1

librelane --version
openroad -version
python3 -c 'import yaml; print(yaml.__version__)'
test -f "$PDK_ROOT/$PDK/libs.ref/sg13cmos5l_sram/lef/RM_IHPSG13_1P_64x64_c2_bm_bist.lef"
```

The earlier local preflights used LibreLane 3.0.16 and OpenROAD `dcf36133a369abc8f3c5e5738cd4d82e4903c0e0`. The repository root must be on Python's module search path so LibreLane finds [`librelane_plugin_prism_pdn.py`](../librelane_plugin_prism_pdn.py). It registers the custom step and launches `src/sram/odb_stripes.py` through the OpenROAD Python environment. The helper needs the OpenROAD `odb` bindings and LibreLane's `reader` package supplied by that environment.

The PDK root contains the `ihp-sg13cmos5l/` directory. Use the PDK revision pinned by the Tiny Tapeout CMOS5L action for CI comparisons. The [Prism SRAM guide](https://kdp1965.github.io/ihp-um-janestreet-prism/ihp_sram_macro.html) documents the macro views and PDK setup.

If the tools are installed in the Nix store but absent from `PATH`, re-enter the shell or use their installed executable paths. Record the actual tool and PDK versions when reproducing a historical result.

## 3. Generate the configuration

### Using the normal Tiny Tapeout tools

The GitHub workflow uses the `ihp-sg13cmos5l` branch of `tt-support-tools`. For a local run, install that branch once if the `tt/` checkout and its Python environment are missing.

```bash
git clone --depth 1 --branch ihp-sg13cmos5l \
  https://github.com/TinyTapeout/tt-support-tools.git tt
python3 -m venv .venv-tt
.venv-tt/bin/python -m pip install -r tt/requirements.txt
```

Use the support-tools Python environment for its config generator, keeping LibreLane in the Nix or equivalent EDA environment. The `tt/` checkout and venv are local tooling. Keep those out of design commits.

```bash
PATH="$PWD/.venv-tt/bin:$PATH" \
  .venv-tt/bin/python tt/tt_tool.py --create-user-config --ihp
```

This reads `info.yaml`, creates `src/user_config.json`, and combines it with `src/config.json` into `src/config_merged.json`. It supplies the design name, source list, tile dimensions, DEF pin template, and supply names. Regenerate it after source-list or configuration changes. The generated JSON files are Git-ignored.

The support tools independently parse the first source with the basic Yosys frontend to validate the Tiny Tapeout ports. Keep `tt_um_protocolemu_dailingw.sv` first in `info.yaml` and package-independent. The top's packed CSR buses must match the typed ports in `fsm_ctrl_pkg`; the remaining modules use Slang during the actual LibreLane synthesis. A package import error during `--create-user-config` indicates that the standalone port check has fallen back to reading the entire source manifest. The first-source check can be reproduced with `yowasp-yosys -p 'read_verilog -lib -sv src/tt_um_protocolemu_dailingw.sv; hierarchy -top tt_um_protocolemu_dailingw; proc'` from the repository root.

To inspect the current committed floorplan with the normal merged config, set the run variables and skip to section 4.

```bash
export PDN_RUN="sram_pdn_$(date +%Y%m%d_%H%M%S)"
export PDN_RUN_DIR="$PWD/runs/$PDN_RUN"
export PDN_CONFIG="$PWD/src/config_merged.json"
```

### Independent local config and centered comparison

The following reproduces the comparison without a `tt_tool.py` invocation. It uses the official 8×4 DEF template when available or the local Prism reference template that was used for the earlier preflights. It builds the temporary merged config from the current design and source manifest, resolves `dir::` paths relative to `src/`, and optionally sets the centered coordinates and matching routing obstructions.

Run from the ASIC repository root. Set `PDN_LAYOUT=current` to check the placement in `src/config.json`, or `centered` to reproduce the comparison above.

```bash
export PDN_LAYOUT=centered
export PDN_RUN="sram_${PDN_LAYOUT}_$(date +%Y%m%d_%H%M%S)"
export PDN_RUN_DIR="$PWD/runs/$PDN_RUN"
export PDN_CONFIG="$PWD/runs/${PDN_RUN}_config.json"

python3 - <<'PY'
import json
import os
from decimal import Decimal
from pathlib import Path
import yaml

root = Path.cwd()
src = root / 'src'
project = yaml.safe_load((root / 'info.yaml').read_text())['project']
assert project['tiles'] == '8x4', 'Use the corresponding tile template and geometry'

def resolve_paths(value):
    if isinstance(value, str) and value.startswith('dir::'):
        return str((src / value[len('dir::'):]).resolve())
    if isinstance(value, list):
        return [resolve_paths(v) for v in value]
    if isinstance(value, dict):
        return {k: resolve_paths(v) for k, v in value.items()}
    return value

config = resolve_paths(json.loads((src / 'config.json').read_text()))
template = root / 'tt/tech/ihp-sg13cmos5l/def/tt_block_8x4_pgvdd.def'
if not template.is_file():
    template = root.parent / 'prism/ihp-um-janestreet-prism/tt_8x4/tt_block_8x4_pgvdd.def'
assert template.is_file(), f'8x4 DEF template missing: {template}'

config.update({
    'DESIGN_NAME': project['top_module'],
    'VERILOG_FILES': [str(src / f) for f in project['source_files']],
    'DIE_AREA': '0 0 1724.16 710.64',
    'FP_DEF_TEMPLATE': str(template),
    'VDD_PIN': 'VPWR',
    'GND_PIN': 'VGND',
    'RT_MAX_LAYER': 'Metal4',
})

layout = os.environ['PDN_LAYOUT']
assert layout in ('current', 'centered')
if layout == 'centered':
    D = Decimal
    x, w, h = D('452.96'), D('784.48'), D('64.36')
    placements = {
        'tx_lo': (D('3.78'), 'FS'),
        'tx_hi': (D('173.88'), 'N'),
        'rx_lo': (D('468.72'), 'FS'),
        'rx_hi': (D('638.82'), 'N'),
    }
    instances = config['MACROS']['RM_IHPSG13_1P_64x64_c2_bm_bist']['instances']
    obstructions = []
    for key, (y, orientation) in placements.items():
        direction, half = key.split('_')
        name = f'u_fsm.u_state_mem_{direction}.u_banks.u_{half}'
        instances[name] = {'location': [float(x), float(y)], 'orientation': orientation}
        for layer in ('Metal2', 'Metal3', 'Metal4'):
            bottom = y + D('3') if layer == 'Metal2' and orientation == 'N' else y
            top = y + h - D('3') if layer == 'Metal2' and orientation == 'FS' else y + h
            obstructions.append(f'{layer} {x} {bottom} {x + w} {top}')
    config['ROUTING_OBSTRUCTIONS'] = obstructions

output = Path(os.environ['PDN_CONFIG'])
output.parent.mkdir(parents=True, exist_ok=True)
output.write_text(json.dumps(config, indent=2) + '\n')
print(f'{layout} floorplan configuration: {output}')
PY
```

Both methods preserve the four SRAM GDS, LEF, CDL, and Liberty references, supply mappings, timing SDC, and the custom flow substitutions. For every experiment, keep the generated config and run output together and leave `src/config.json` as the design's source of truth.

## 4. Run synthesis and PDN only

From the project root, with the environment and run variables defined in the preceding sections:

```bash
mkdir -p "$PDN_RUN_DIR"
librelane --manual-pdk --pdk "$PDK" --pdk-root "$PDK_ROOT" \
  --run-tag "$PDN_RUN" --force-run-dir "$PDN_RUN_DIR" \
  --to Project.ExtendPowerStripes \
  "$PDN_CONFIG"
```

The relevant step order is:

```text
Synthesis and macro-instance checks
  -> Odb.SetPowerConnections
  -> Odb.ManualMacroPlacement
  -> Odb.ApplyDEFTemplate
  -> OpenROAD.GeneratePDN
  -> Project.ExtendPowerStripes
```

The project moves `Odb.ApplyDEFTemplate` before PDN generation to expose the actual top-left Metal4 signal pin locations to the stripe allocator. `src/sram/pdn_cfg.tcl` builds the single-layer cell PDN without the default per-macro grid. The custom step extends power stripes onto the SRAM supply columns. Its final connectivity checks run before placement of standard cells or routing.

Check the final extension directory (step numbers vary by run).

```bash
ls "$PDN_RUN_DIR"/*-project-extendpowerstripes/
grep 'design__power_grid_violation__count' \
  "$PDN_RUN_DIR"/*-project-extendpowerstripes/state_out.json
grep -E 'All shapes on net|array L:|tile stripes replaced' \
  "$PDN_RUN_DIR"/*-project-extendpowerstripes/project-extendpowerstripes.log
```

Expected final metric values for both `VPWR` and `VGND` and the total count are zero. The log should report that all shapes on each net are connected. The earlier `*-openroad-generatepdn` step can report disconnected shapes and instances before the SRAM power stripes are extended. Review the custom step's result for the final floorplanning connectivity verdict. Keep `Checker.PowerGridViolations` enabled for the complete flow.

If a run stops before the extension step, examine its first error and resolved configuration. Check PDK file paths, the 8×4 tile template, the synthesized macro names, the root plugin's discovery, and the timing SDC paths. A successful Yosys build retains all four SRAM macros.

## 5. Open the floorplan in the OpenROAD GUI

For macro locations alone, open the checkpoint from `*-odb-manualmacroplacement`. For the visualization with the power grid, open the checkpoint from the successful `*-project-extendpowerstripes` step.

```bash
openroad -gui -no_init -db \
  "$PDN_RUN_DIR"/*-project-extendpowerstripes/tt_um_protocolemu_dailingw.odb
```

Re-enter the tool environment and set `PDN_RUN_DIR` when opening a new terminal. Use the explicit `.odb` path if several matching steps exist. Opening the checkpoint restores the physical database; it does not execute additional P&R steps.

### What to inspect

Use the GUI's display controls to enable instances, macro pins, Metal2, Metal3, Metal4, and power/ground special nets. Hide unrelated layers to make the macro edges and power shapes easier to see. Layer colors depend on the GUI settings.

1. At full-tile zoom, verify the number of fixed SRAMs, their locations and orientations, and the separate top-left Tiny Tapeout signal pin row. The centered candidate has four macro footprints stacked along the same x-range with two large inward-facing pin channels and open corridors on both sides.
2. Zoom in on each pair's facing edges. Metal2 signal pins should face the clear channel. Confirm that the Metal2 routing obstructions leave a 3 µm opening at every signal-pin edge. Metal3/Metal4 obstructions cover the macro footprint. Side corridors should allow access around each pair.
3. Display the Metal4 power shapes, and highlight `VPWR` and `VGND` separately. Each selected power stripe should overlap its matching SRAM supply column. Confirm that VPWR supplies both `VDD!` and `VDDARRAY!`, and VGND supplies `VSS!`. The stripes should continue across all macros that occupy their x-range.
4. Inspect the Metal1-to-Metal4 rail vias outside each footprint and the top-left signal pins. Look for power stripes that approach signal-pin rectangles. The `every-other-array-column` mode intentionally leaves unused supply columns. The remaining stripes still need to reach every internal supply region.

The dense vertical central stripes in the centered visualization are Metal4 SRAM power tracks. The horizontal rows outside the footprints are the cell power rails. At this checkpoint the standard-cell logic is unplaced, so there are no final signal routes to evaluate.

### Independent electrical check in the Tcl console

With the extended PDN database open, run both commands in OpenROAD's Tcl console.

```tcl
check_power_grid -net VPWR -floorplanning
check_power_grid -net VGND -floorplanning
```

The expected messages are:

```text
[INFO PSM-0040] All shapes on net VPWR are connected.
[INFO PSM-0040] All shapes on net VGND are connected.
```

`-floorplanning` accounts for unplaced standard cells while checking the fixed SRAM instances. For a failed check, add `-error_file` with an absolute report path and inspect the unconnected geometry. A visual appearance alone cannot establish connectivity.

## 6. Reference results and existing local databases

The previous physical preflights completed through the stripe-extension step, with the following results. They are reference measurements for those specific configurations and tool versions. The independent config generator above also sets `RT_MAX_LAYER` to Metal4, matching Tiny Tapeout's signal-routing limit. The earlier preflights stopped before any signal routing.

| Layout | SRAM power/ground pairs | Total Metal4 power-pin stripes | Power-grid violations |
|---|---|---:|---:|
| Two bottom-aligned columns, all pins up | 30 per RX macro, 35 per TX macro | 135 | 0 |
| Centered top/bottom pairs, pins facing each other | 35 per macro | 111 | 0 |

The centered run also checked geometric clearance against the 43 Metal4 tile signal pin rectangles. The minimum actual two-dimensional clearance to a power-pin rectangle was 2.56 µm. The wider pin-facing channels and shared central power grid make the centered arrangement a candidate for the full P&R attempt. Routing congestion, timing, and IR drop still require the routed design.

The following temporary local checkpoints were used during the comparison. If the files still exist, they can be opened directly using `openroad -gui -no_init -db` and the corresponding path. Regenerate them with the preceding procedure when the temporary directories are gone.

```text
/tmp/protocolemu-floorplan-check/runs/pdn_check/23-project-extendpowerstripes/tt_um_protocolemu_dailingw.odb
/tmp/protocolemu-center-check/runs/center_compare/11-project-extendpowerstripes/tt_um_protocolemu_dailingw.odb
```

For future agents, the run's `resolved.json`, the extension step's `state_out.json`, its log, and the actual DEF/ODB together establish the configuration, fixed macro geometry, and power-grid result. Always verify that these artifacts correspond to the intended source and configuration revision. A generated run remains a snapshot of the version used to create it.

For GitHub Actions, the corresponding files are available in the `GDS_logs` artifact under `runs/wokwi/`. Compare the resolved settings and tool versions with the local run, especially when the action updates LibreLane or the PDK.

## 7. Additional checks before full hardening

Run the functional SRAM/CSR and chip-level SPI tests from the project root.

```bash
make -C test -f csr_test.mk
(cd test && make SIM=icarus)
```

They exercise SRAM programming and readback, byte write masks, reset retention, runtime access protection, state fetches, and the SPI transport. The PDK functional SRAM models are in `test/ihp_sram`.

When choosing a different placement, keep each macro's orientation consistent with its pin face, align its x-position to the 44.96 µm PDN pitch where possible, and recalculate the three routing obstruction rectangles. Metal2 leaves 3 µm at the signal-pin face, while Metal3 and Metal4 use the full footprint. Repeat the early PDN and GUI checks. If the full run later shows internal timing or congestion problems, use those reports to decide whether placement, sizing, or a physical permutation of SRAM state-word bits is worthwhile.

The PDN-only check does not validate routed timing, antenna rules, numerical IR drop, or final DRC/LVS. Continue a matching run from `Odb.RemovePDNObstructions` through the remainder of Classic when ready for full P&R. A clean grid after extension is the prerequisite for that run.
