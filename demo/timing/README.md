# Timing comparison for the 32-entry register-based FSM

The candidate preserves independently programmable predicates, actions and targets. For each RX or TX engine, it uses 32 × 36 bits of state program memory, 32 × 23 bits of predicate definitions and 32 × 23 bits of action definitions (2,624 total configuration bits). All three tables have 32 entries, and the state index and jump targets have five bits. A software reconstruction check verified all 210 initialized state words in the 37 existing demo engine programs with this instruction layout.

## Results

The current project clock period is 20 ns (50 MHz). The table reports the period required by the worst estimated runtime setup path. Area covers one experimental engine, including the actual `misc` counters and flags, small runtime input/action registers, decoder, programmable tables and SRAM macro footprint where applicable. The comparison uses the same shared dynamic logic in every variant.

| Architecture, timing-driven mapping | Typical period (ns) | Slow-corner period (ns) | Slow-corner slack at 20 ns (ns) | Total area (µm²) |
| --- | ---: | ---: | ---: | ---: |
| Existing two 64×64 SRAMs, 128-bit state | 5.976 | 9.733 | 10.267 | 116,290 |
| DFF tables, two on-demand predicate evaluations | 8.158 | 12.749 | 7.251 | 244,178 |
| DFF tables, 32 precomputed predicates | 5.947 | 9.358 | 10.642 | 270,199 |
| DFF tables, precomputed predicates and three parallel action reads | 6.700 | 10.467 | 9.533 | 270,501 |
| Latch tables, two on-demand predicate evaluations | 8.101 | 12.677 | 7.323 | 143,883 |
| Latch tables, 32 precomputed predicates | 5.928 | 9.306 | 10.694 | 172,122 |

Parallel predicate evaluation with a single selected action read is the fastest measured register-based variant. The latch/on-demand option has roughly 3.5 ns greater slow-corner period than the baseline, but retains over 7 ns of estimated setup margin at the 50 MHz target and costs about 24% more block area. Latch/precomputed is approximately as fast as the baseline and about 48% larger. For a dual `fsm_main` implementation (four engines), their estimated areas are about 576,000 or 688,000 µm² respectively, before the remaining datapath, host bridge, placement overhead and clock trees. The DFF-based equivalents require substantially more area.

The current project's area-oriented mapping (`SYNTH_STRATEGY` = `AREA 0`) is an especially poor fit for large register-file muxes without buffer insertion. Under unbuffered area-oriented mapping, the estimated slow-corner periods are 10.578 ns for the existing SRAM design, 62.602 ns for DFF/on-demand, 37.152 ns for DFF/precomputed, 50.279 ns for latch/on-demand and 40.529 ns for latch/precomputed. In one DFF/precomputed typical-corner failing path, a state-select flip-flop drives 539 loads, followed by a gate with 287 loads. Timing-driven mapping and buffering are essential. The comparison does not imply that the existing LibreLane flow would reproduce the unbuffered estimates, since the flow also repairs fanout, slew and timing after synthesis.

## Implementation and measurement

The original variant instantiates the actual production `fsm`, `sram_logic`, `sram_banks` and `misc` RTL. Its SRAM clock-to-output and setup timing come from the IHP 64×64 SRAM Liberty. The new variant reads the current instruction combinationally from the register table, evaluates live predicates and selects the next state and 23-bit action. The precomputed option evaluates all 32 configurable predicates combinationally in parallel, then selects two Boolean results from the state instruction. It still uses only one action-table lookup after branch selection. Neither compressed variant introduces a runtime pipeline cycle. The parallel-action experiment performs three independent action-table reads before selecting the result.

The latch prototype uses the PDK's `sg13cmos5l_dlhq_1` cell for storage. Its address/data must remain stable while a dedicated stopped-mode configuration write strobe is asserted and the strobe must close before address/data change. The existing SPI/CSR programming logic would need a suitable write-strobe implementation. This experiment does not verify configuration programming timing for a latch array.

Synthesis uses Yosys Slang and ABC with typical CMOS5L Liberty cells. The area variant uses regular ABC mapping. The timing-driven variant supplies an ABC driving-cell/load constraint and a 12 ns delay target, enabling its buffering/sizing pass. OpenSTA 2.7 then analyzes the same mapped design at typical 1.20 V/25 °C and slow 1.08 V/125 °C with a 20 ns ideal clock. Runtime analysis holds reset deasserted and RUN_CONTROL enabled; it excludes stopped-mode configuration writes and launches from static configuration cells. Live state register and datapath paths through the configuration muxes remain timed. The associated results identify worst state, action sink and `misc` counter endpoint paths separately.

These are pre-placement estimates with no extracted interconnect, actual clock tree, full FIFO/serializer/parallelizer feedback or signoff-quality output loads. They establish relative decoder/state-storage behavior and the importance of buffering. A complete RTL integration and full physical flow are needed to confirm setup, hold, slew, capacitance, area and routing. No production RTL has been modified.

## Reproduce

This historical comparison uses the revision 1 SRAM implementation. Run from commit `fb8bdc8`, with Yosys/Slang and OpenSTA available:

```sh
python3 demo/timing/measure.py ../pdk/IHP-Open-PDK --sta sta --reports /tmp/protocol-timing-reports
```

See [results.json](results.json) for all 12 mappings and their four runtime path groups, including the area-oriented estimates. The timing prototype is in [engine.sv](engine.sv).
