# FSM state SRAM

Integration follows the [IHP SRAM guide](https://kdp1965.github.io/ihp-um-janestreet-prism/ihp_sram_macro.html).
The physical dimensions, supplies, and port widths were checked against
IHP-Open-PDK commit `2bbec755dc67ca3db0261c3d6163e15735d66710`, under
`ihp-sg13cmos5l/libs.ref/sg13cmos5l_sram/`.

## RTL and interface

Each `fsm_main` contains `sram_logic u_state_mem_rx` and `u_state_mem_tx`,
each of which contains `sram_banks u_banks` and two `RM_IHPSG13_1P_64x64_c2_bm_bist` instances:

| Path relative to `fsm_main` | State word bits |
| --- | --- |
| `u_state_mem_rx.u_banks.u_lo` | RX `[63:0]` |
| `u_state_mem_rx.u_banks.u_hi` | RX `[127:64]` |
| `u_state_mem_tx.u_banks.u_lo` | TX `[63:0]` |
| `u_state_mem_tx.u_banks.u_hi` | TX `[127:64]` |

Each pair stores 64 state words of 128 bits (1024 bytes), for 2048 bytes per
`fsm_main` instance.
`sram.sv` declares the synthesis black box. Simulations use the vendored PDK
models in `test/ihp_sram/`, with both `SIM` and `FUNCTIONAL` defined.

The memory interface on `fsm_main` is duplicated for RX and TX (`*` below is `rx` or `tx`):

| Port | Meaning |
| --- | --- |
| `state_mem_*_en` | Accept an operation on the next rising edge while reset is released and the selected FSM is stopped. |
| `state_mem_*_we` | 0 reads; 1 writes. There is one shared address/operation port per direction. |
| `state_mem_*_addr[5:0]` | State word index, 0 through 63 (not a byte address). |
| `state_mem_*_wdata[127:0]` | Write data, low/high halves sent to the matching macros. |
| `state_mem_*_wmask[127:0]` | Per-bit mask: 1 writes that bit; 0 preserves it. |
| `state_word_*[127:0]` | SRAM read output. |
| `state_word_*_valid` | High after an accepted read edge; low after writes/idle or during reset. |

Read output changes after the accepting rising edge, without an extra wrapper
pipeline stage. Writes do not enable write-through and hold the previous read
output. Reset inhibits both macros and clears only the valid flag; neither
contents nor data output have a reset value. Program each word before reading
it. Read output may retain a value while valid is low.

The CSR controller supplies the external programming ports. A running FSM owns
its SRAM for synchronous state fetches; the controller allows external accesses
while the corresponding FSM is stopped. The host programs state SRAM through the
byte window documented in [the register map](../../docs/register_map.md).

Both macros tie `A_DLY` high and every BIST input low. The mask stays per-bit;
there is no CPU address decoder, Ibex handshake, or byte-enable expansion.

## Physical setup

Each macro is **784.48 x 64.36 micrometres**, from its LEF and datasheet.
The provisional placement in `src/config.json` stacks two pairs with their Metal2
signal pins facing a 64.16 micrometre gap:

| Instance suffix | Lower-left position | Orientation | Footprint upper-right |
| --- | --- | --- | --- |
| `u_state_mem_rx.u_banks.u_lo` | `(3.36, 3.78)` | `FS` | `(787.84, 68.14)` |
| `u_state_mem_rx.u_banks.u_hi` | `(3.36, 132.30)` | `N` | `(787.84, 196.66)` |
| `u_state_mem_tx.u_banks.u_lo` | `(3.36, 260.82)` | `FS` | `(787.84, 325.18)` |
| `u_state_mem_tx.u_banks.u_hi` | `(3.36, 389.34)` | `N` | `(787.84, 453.70)` |

Metal2 routing obstructions stop 3 micrometres short of the signal-pin face;
Metal3/Metal4 obstructions span the footprints. Halos are 2 micrometres
horizontal and 0.48 vertical. Recalculate obstructions when moving a macro.

The config includes GDS, LEF, CDL (`spice`), and three Liberty views. The fast
standard-cell corner name (`m40C`) maps to the SRAM's available `m55C` file.
Each instance has two PDN connections: `VDD!` and `VDDARRAY!` to VPWR,
with `VSS!` to VGND.

The tile PDN uses vertical Metal4 stripes: width 2.1, spacing 3.52, pitch
44.96, offset 6.15 micrometres. The 64x64 macro's first left-array VDD and VSS
columns are at x=4.26 and 9.88, width 2.81, matching the guide's left-array
phase. The center/support columns and right array are irregular.
`Project.ExtendPowerStripes` reads the actual LEF geometry to move/add stripes;
its helper is `src/sram/odb_stripes.py`, registered by the root
`librelane_plugin_prism_pdn.py`. The existing every-other-array-column setting
is retained. `pdn_cfg.tcl` omits LibreLane's unused default per-macro grid.

KLayout DRC is enabled with the CMOS5L deck. Magic DRC/illegal-overlap rejection
are disabled for the LEF supply-gap obstruction described in the guide; real
GDS DRC, LVS, power connectivity, IR drop, and timing still need validation.
The stripe helper checks both power nets before publishing zero PDN violations.

## Standalone checks

From the repository root:

```sh
make -C test -f sram_test.mk
make -C test -f sram_test.mk synth_test
```

The first uses Icarus Verilog and the vendored functional PDK models. It checks
all 64 words, distinct low/high data, reads after the clock edge, repeated and
back-to-back reads, partial/zero masks, output hold, disabled reads/writes,
and preservation across reset. The second requires Yosys, checks that exactly
two macro cells survive synthesis, and runs the same test on a flattened
`fsm_main` netlist. Outputs are under ignored `test/sim_build/sram_test/`.
This is functional post-synthesis simulation without P&R or SDF annotation.
The RTL SRAM test also runs in `.github/workflows/test.yaml`.

To use another flattened `fsm_main` netlist (and simulator library arguments
if required):

```sh
make -C test -f sram_test.mk GATES=yes NETLIST=/absolute/path/fsm_main.v
```

`test/Makefile` also includes the SRAM models outside its RTL/GL conditional,
so both versions of the eventual chip-level test can resolve the macros.

## Before chip-level P&R

The chip top instantiates `fsm_main` as `u_fsm`. `MACROS.instances`, the PDN
regexes and routing obstructions now cover all four synthesized SRAM cells. The
GDS workflow selects ihp-sg13cmos5l; use the matching 8x4 tile template. SCLK
also requires an independent clock constraint and CDC timing constraints
before hardening and timing signoff.

After that integration, run through `Project.ExtendPowerStripes` first. Check
both `check_power_grid -net VPWR -floorplanning` and the VGND equivalent,
inspect Metal4 at both supply regions of each macro, then finish P&R and
review IR drop, DRC/LVS, antenna, and timing reports. Placement/power settings
here are starting values, not completed physical signoff.
