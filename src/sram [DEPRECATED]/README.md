# FSM state SRAM

Integration follows the [IHP SRAM guide](https://kdp1965.github.io/ihp-um-janestreet-prism/ihp_sram_macro.html).
For a reproducible local PDN check and GUI inspection, see
[SRAM floorplan and OpenROAD PDN inspection](../../docs/sram_floorplan_check.md).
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
The 8x4 CMOS5L tile measures **1,724.16 x 710.64 micrometres**. Four macros
would require at least 3,137.92 micrometres of horizontal space. The floorplan
uses two bottom-aligned columns, RX at the left edge and TX at the right edge.
Both rows are aligned and all four Metal2 signal-pin faces point up (`FS`).
The central routing corridor is 148.64 micrometres wide, the gap between rows
is 64.16 micrometres, and the area above the SRAMs is open for standard cells.
Soft placement obstructions reserve the row gaps for signal-pin escape during
initial global placement, leaving them available for later clock and buffer cells.

| Instance suffix | Lower-left position | Orientation | Footprint upper-right |
| --- | --- | --- | --- |
| `u_state_mem_rx.u_banks.u_lo` | `(3.36, 3.78)` | `FS` | `(787.84, 68.14)` |
| `u_state_mem_rx.u_banks.u_hi` | `(3.36, 132.30)` | `FS` | `(787.84, 196.66)` |
| `u_state_mem_tx.u_banks.u_lo` | `(936.48, 3.78)` | `FS` | `(1720.96, 68.14)` |
| `u_state_mem_tx.u_banks.u_hi` | `(936.48, 132.30)` | `FS` | `(1720.96, 196.66)` |

Metal2 routing obstructions stop 3 micrometres short of the signal-pin face;
Metal3/Metal4 obstructions span the footprints. Halos are 2 micrometres
horizontal and 0.48 vertical. Recalculate routing and placement obstructions
when moving a macro.

The config includes GDS, LEF, CDL (`spice`), and three Liberty views. The fast
standard-cell corner name (`m40C`) maps to the SRAM's available `m55C` file.
Each instance has two PDN connections: `VDD!` and `VDDARRAY!` to VPWR,
with `VSS!` to VGND.

The tile PDN uses vertical Metal4 stripes: width 2.1, spacing 3.52, pitch
44.96, offset 6.15 micrometres. The 64x64 macro's first left-array VDD and VSS
columns are at x=4.26 and 9.88, width 2.81, matching the guide's left-array
phase at the RX column's x=3.36. The TX column's x=936.48 leaves 3.20
micrometres at the right tile edge. The stripe extension aligns the grid with
the actual supply columns in both pairs. The center/support columns and
right array are irregular, and the top-left Metal4 tile pins rule out some
of the RX column's supply tracks.
`Project.ExtendPowerStripes` reads the actual LEF geometry to move/add stripes;
its helper is `src/sram/odb_stripes.py`, registered by the root
`librelane_plugin_prism_pdn.py`. The flow applies the Tiny Tapeout DEF template
before PDN generation so the stripe allocator can see the final signal pins.
The floorplan retains the every-other-array-column setting to preserve Metal4
routing capacity. Review connectivity and IR drop
before increasing the stripe density. `pdn_cfg.tcl` omits LibreLane's unused
default per-macro grid.

KLayout DRC is enabled with the CMOS5L deck. Magic DRC/illegal-overlap rejection
are disabled for the LEF supply-gap obstruction described in the guide; real
GDS DRC, LVS, power connectivity, IR drop, and timing still need validation.
The stripe helper checks both power nets before publishing zero PDN violations.
The root LibreLane plugin also applies Prism's Netgen JSON escape workaround
for the SRAM power pin names, so LVS mismatch counts remain available to the
normal checker.

## Standalone checks

From the repository root:

```sh
make -C test -f csr_test.mk
(cd test && make SIM=icarus)
```

The first uses Verilator and the vendored functional PDK models to check the
CSR controller, both SRAM banks, byte write masks, readback, reset retention,
and runtime access protection. The second exercises the chip-level SPI
interface through the dedicated pins. `test/Makefile` includes the SRAM
models for both RTL and gate-level simulation.

## Before chip-level P&R

The chip top instantiates `fsm_main` as `u_fsm`. `MACROS.instances`, the PDN
regexes and routing obstructions cover all four synthesized SRAM cells. The
GDS workflow selects ihp-sg13cmos5l; use the matching 8x4 tile template.
`src/timing.sdc` defines the 50 MHz core and provisional 50 MHz host SCLK,
constrains SPI IO timing and bounds asynchronous FIFO clock crossings. The
SPI period and IO budget should be checked against the intended host.

After that integration, run through `Project.ExtendPowerStripes` first. Check
both `check_power_grid -net VPWR -floorplanning` and the VGND equivalent,
inspect Metal4 at both supply regions of each macro, then finish P&R and
review IR drop, DRC/LVS, antenna, and timing reports. Placement/power settings
here are starting values, not completed physical signoff.

A PDN-only preflight using LibreLane 3.0.16, the Prism 8x4 DEF template and
the current PDK completed through `Project.ExtendPowerStripes`. The four
SRAMs were fixed at the coordinates above. The RX macros received 30 and the
TX macros received 35 VPWR/VGND pairs each. The final grid connectivity
count was zero for both nets, and the full-height Metal4 power pin rectangles
cleared all 43 Metal4 tile signal pins by at least 3.36 micrometres. The
initial pdngen warnings about disconnected shapes were resolved by the
extension step. Full routing and physical signoff remain pending.

The first-pass config uses Slang synthesis, 60% placement target density,
routability-driven placement, 0.75 ns maximum transition and fanout 8. Post-CTS and
post-global-route repair handle most high-fanout, slew, setup and hold problems.
Keep the initial state-word layout for the first run. If routing or timing
isolates a particular group of state-word signals, a physical bit permutation
inside `sram_banks` can move their SRAM pins while preserving the logical state
format. Apply the same permutation to write data, write masks and read data.
Use the timing and congestion reports to choose any such changes.
