# Revision history

## Revision 1 – SRAM memory

Initial experimentation with the minimally viable FSM and SRAM macros yielded PNR difficulties. RX and TX engines each require 128b state config words to program the conditional LUTs and desired actions. Preliminary demos of various protocols showed that fewer than 32 such instructions were sufficient for each engine. This results in an extremely wide and shallow memory, which ends up being quite difficult to deal with.

1 FSM instance requires 4 64x64 macros. Through various placement trials, I found that 2 rows of SRAMs aligned to the bottom edge of the ASIC yielded the least congestion and initial violations. A soft keep-out had to be defined between the SRAMs as PNR had trouble converging after placing logic there.

![1 FSM with 4 SRAM macros](pics/1fsm_sram.png)

| Metric | Revision 1 |
| --- | ---: |
| Tile size | 8x4 |
| SRAM dimensions (µm) | 784.48 × 64.36 |
| Total SRAM area (µm²) | 201,957 |
| Placement utilization | 19.29% |
| Routed wire length (µm) | 793,529 |
| Timing repair buffers | 3,210 |
| Filler cells | 68,982 |

The GDS flow eventually completed with routing DRC, KLayout DRC, LVS, setup and hold checks clear, though slew and capacitance warnings remained. The result was rather suboptimal, with much of the tile taken up by SRAM placement and routing constraints despite the low utilization. Fitting a second FSM would be difficult, as stacking another 4 macros would heavily reduce available area for routing and choke out SRAM access.

## Revision 2 – Compressed state words

The second revision returns to the design with the goal of heavily reducing the state word length, as this is the root cause of many of the prior issues. The original state word contains 2 LUT address configs (15b each), 2 truth tables (8b each) and 3 action sets (23b each).

```systemverilog
typedef struct packed {
    logic [2:0][COND_SEL_W-1:0] lut1_addr;
    logic [2:0][COND_SEL_W-1:0] lut2_addr;
    logic [7:0]                 lut1_truth;
    logic [7:0]                 lut2_truth;
    state_t                     jump_target1;
    state_t                     jump_target2;
    logic                       default_advance;
    logic [BRANCH_COUNT-1:0][ACTION_W-1:0] action;
} cfg_word;
```

### Protocol experiments

Reexamining the instructions loaded by the [demo protocols](../demo/README.md), I noted that there were no more than 32 unique LUT configurations or action sets used in any individual RX or TX engine. Even states with very different jump targets frequently evaluate the same LUT or execute the same set of actions.

| Protocol | States | Unique LUT configs | Unique action sets |
| --- | ---: | ---: | ---: |
| UART | 6 | 7 | 8 |
| SPI (all 4 modes) | 6 | 6 | 10 |
| I2C | 25 | 12 | 24 |
| JTAG | 16 | 6 | 10 |
| CAN | 13 | 12 | 11 |
| Low-speed USB | 4 | 5 | 5 |
| Ethernet (MII) | 4 | 4 | 6 |
| **Maximum observed** | **25** | **12** | **24** |

These are the maxima across individual RX/TX engines. All 25 RTL tests passed, encompassing 20 protocol programs. The CAN, USB and Ethernet demos rely on the host for CRC and packet encoding, so more complete implementations may require additional states and configs.

### New memory organization

We can instead load 2 separate tables of unique LUT configurations and unique action sets, both with a 32 element depth. The LUT table width would be 3 5b address fields + 8b truth table = 23b. The action table would also be 23b wide, holding the original action words. LUT configs and actions can now be represented by 5b addresses.

The state config word is thus compressed into 2 5b LUT pointers + 2 5b jump addresses + 3 5b action pointers + 1b advance bit = 36b. Both conditional branches can still independently select any jump target and action, and the default path can hold or advance the state. 32 entries in each table keep addressing consistent and provide some room for more complex protocols.

| Memory per RX/TX engine | Revision 1 | Revision 2 |
| --- | ---: | ---: |
| State config | 64x128 | 32x36 |
| LUT config | — | 32x23 |
| Action config | — | 32x23 |
| Total per engine (bits) | 8,192 | 2,624 |
| Total per FSM (bits) | 16,384 | 5,248 |
| SRAM macros per FSM | 4 | 0 |

This reduces the total memory requirement by roughly 68%. Because these are all relatively small config memories, the available SRAM macro shapes are inefficient for this application. Instead, for the second revision I'm moving to synthesized latch memory to give PNR greater freedom in the placement of logic and eliminate the wide macro constraint on tile shape.

### Timing and area

One concern with this design is that the old state word directly supplied the LUT configs, jump targets and actions. The new design has to look up LUT configs, evaluate the conditions and then look up the selected action. Since the LUT definitions are static while the FSM is running, we can also evaluate all 32 LUTs in parallel and select 2 of the resulting bits. Only 1 action table lookup is needed once the branch has been determined.

Preliminary synthesis and STA with the CMOS5L libraries yielded the following results for 1 RX/TX engine, including its counters and decoder. All estimates use timing-driven mapping and buffering.

| Memory and LUT evaluation | Area (µm²) | Area change | Typical delay (ns) | Slow delay (ns) |
| --- | ---: | ---: | ---: | ---: |
| SRAM (rev 1) | 116,290 | — | 5.98 | 9.73 |
| Flip-flops, parallel | 270,199 | +132% | 5.95 | 9.36 |
| Latches, on demand | 143,883 | +24% | 8.10 | 12.68 |
| Latches, parallel | 172,122 | +48% | 5.93 | 9.31 |

In these preliminary estimates, timing with latches is comparable to the SRAM implementation at a relative area cost of +24–48%. Both variants have considerable margin at our 50 MHz (20ns) target. Parallel LUT evaluation has the better estimated timing, while evaluating only the 2 selected LUTs uses less area.

The large memory muxes introduce high-fanout select signals, so buffering is important for this revision. The hope is that the higher cell area is offset by more efficient floorplanning, allowing 2 FSMs to fit without the routing difficulties from revision 1.

[Detailed timing and synthesis results](../demo/timing/README.md)

### Parallel LUT evaluation [DEAD END]

After integrating the latch memories, the GDS flow completed with DRC, LVS and antenna checks clear. The slow corner still had setup violations. I tried evaluating all 32 LUTs in parallel to remove the LUT config lookup from the state-dependent path. This trial also changed how the programming and runtime read addresses were selected.

| Metric | On demand | Parallel |
| --- | ---: | ---: |
| LUT evaluators per engine | 2 | 32 |
| Placement utilization | 33.36% | 44.20% |
| Routed wire length (µm) | 1,185,246 | 1,793,329 |
| Worst setup slack (ns) | -3.72 | -4.89 |
| Worst hold slack (ns) | 0.102 | -0.017 |
| Setup violations | 320 | 320 |
| Slew violations | 718 | 1,650 |

Despite the better preliminary timing, the parallel configuration increased utilization and wire length substantially, and timing worsened after PNR. DRC, LVS and antenna checks still passed, but a single hold violation caused the hardening job to fail. The changes were reverted in favor of evaluating only the 2 selected LUTs.

### One-hot memory reads [DEAD END]

Tracing the critical path revealed that a large portion of the delay was due to the buffers distributing memory addresses. A 32x36 memory implemented as bitwise muxes requires 36 parallel 32-to-1 muxes. In the routed design, one state address bit drives 288 mux select pins through 48 buffers and inverters. Roughly 5.6ns of the 7.1ns spent reading the state word and distributing the LUT address is due to buffering.

Examining where the 3,813 fanout repair buffers in the original routed latch design were used yielded the following distribution, based on their primary downstream loads.

| Destination | Buffers | Share |
| --- | ---: | ---: |
| Latch write data | 933 | 24.5% |
| Latch write enables | 863 | 22.6% |
| Memory read mux selects | 600 | 15.7% |
| Other mux selects | 69 | 1.8% |
| Flip-flop reset | 181 | 4.7% |
| Other and mixed logic | 1,167 | 30.6% |

Roughly 63% of the fanout repair buffers are directly associated with the latch memories. The write enables already use one-hot row decoding, and the shared write data bus drives a large number of latches. Since programming occurs during startup, I am prioritizing the read muxes as their buffers contribute directly to runtime timing.

We can instead decode the 5b address into a one-hot 32b row select. Each word is masked with its corresponding select bit and the resulting words are ORed together. Each read port still returns the entire word combinationally, but the decoded row select is shared across all of its bits.

An isolated synthesis and STA comparison of the read logic yielded the following results using the CMOS5L libraries.

| Memory | Mux area (µm²) | One-hot area (µm²) | Mux delay (ns) | One-hot delay (ns) |
| --- | ---: | ---: | ---: | ---: |
| State (32x36) | 14,748 | 9,825 | 2.19 | 2.45 |
| LUT (32x23, 2 read ports) | 19,336 | 12,849 | 1.86 | 1.95 |
| Action (32x23) | 9,508 | 6,420 | 1.99 | 1.74 |

The read logic area is reduced by roughly 33%, though there is little change in the estimated delay. The main goal of this change is to reduce address fanout and the number of buffers needed during PNR, which account for much of the delay in the original routed design. The area estimates exclude the latches, and delay was measured at the slow corner before placement and routing.

Synthesizing the full design with one-hot reads reduced mapped cell area from 385,578µm² to 353,633µm² (8.3%), retaining all 5,248 latches. I tried this approach for all 3 memory banks and increased `MAX_FANOUT_CONSTRAINT` from 8 to 12 for the next GDS run.

| Metric | Original muxes | One-hot reads |
| --- | ---: | ---: |
| Placement utilization | 33.36% | 34.89% |
| Routed wire length (µm) | 1,185,246 | 1,525,726 |
| Fanout repair buffers | 3,813 | 4,090 |
| Buffers driving memory read selection | 600 | 1,114 |
| Worst setup slack (ns) | -3.72 | -5.48 |
| Worst setup slack with programming idle and FSMs enabled (ns) | -1.07 | -2.78 |
| Setup violations | 320 | 329 |
| Slew violations | 718 | 1,698 |
| Hold violations | 0 | 1 |

Though each decoded state row select now drives just 36 gates, there are 32 of these signals per read port that need to be distributed. The total number of read selection buffers increased, as did wire length and runtime delay. The write buffer counts were almost identical. DRC, LVS and antenna checks passed, but a 3ps hold violation in the RX FIFO caused hardening to fail. The one-hot reads and fanout constraint change were reverted.

### Inline LUT configurations

Another approach is to put the LUT configs back in the state word and keep only the action table compressed. This results in a 72b state word (2 23b LUT configs, 2 5b jump targets, 3 5b action pointers and 1b advance). The total memory per engine increases from 2,624b to 3,040b, but the dual-port LUT table and its read muxes are eliminated from the execution path.

| State word | Memory bits per engine | Estimated execution logic and storage area (µm²) | Slow delay (ns) |
| --- | ---: | ---: | ---: |
| 36b (compressed) | 2,624 | 123,630 | 8.14 |
| 72b (inline LUTs) | 3,040 | 125,858 | 6.19 |
| 90b (inline actions) | 3,616 | 156,640 | 6.96 |
| 126b (inline both) | 4,032 | 163,998 | 5.22 |

These preliminary estimates exclude programming logic and routing. The 72b option has a relatively small area cost and removes a full memory lookup. The SPI staging register was increased to 72b and the [demo images](../demo/README.md) updated to program the wider state words. All 25 protocol demos and the RTL and CSR tests passed.

I also ran both the original mux-based design and the 72b design locally through synthesis, placement, CTS and initial global routing with the same 8x4 floorplan and configuration.

| Metric | 36b state | 72b state |
| --- | ---: | ---: |
| Synthesized cell area (µm²) | 386,071 | 411,210 |
| Cell area after CTS repair (µm²) | 450,621 | 481,451 |
| Timing repair buffers | 5,890 | 6,583 |
| Global routing wire length (µm) | 1,644,552 | 1,899,324 |
| Typical setup slack (ns) | +2.15 | +2.10 |
| Slow setup slack (ns) | -0.59 | -0.58 |
| Fast hold slack (ns) | +0.096 | +0.092 |
| Slow slew violations | 0 | 176 |
| Slow core setup slack with both FSMs enabled and programming idle (ns) | +2.50 | +2.37 |

The wider state memory eliminates a lookup but also increases the amount of state memory that needs to be routed. The full design shows little timing improvement at this stage, with higher utilization and buffering. Both runs stopped before post-global-routing repair and detailed routing, so these are estimated timings from global routing parasitics.

## Revision 3 – Instruction prefetch

The previous experiments changed the memory structure but struggled with the amount of buffering required after PNR. I returned to the 36b state words and am investigating registering the current instruction. Once the LUTs of the current state have been evaluated, both the next state and selected action are known. The next state and LUT configs can be fetched at the same time as the action word and its datapath logic settle. The rising edge registers the next instruction and executes the current action.

The existing one-cycle startup delay is used to load the initial instruction, including when an engine is stopped and later re-enabled. There is no extra execution cycle for state transitions, and the programming interface is identical to revision 2's original compressed format. The full prefetch adds 72b of registers per engine (26b of state fields and 2 23b LUT configs). I also compared a state-only prefetch, which registers the 36b state word and evaluates the LUTs using the existing combinational LUT memory reads.

Both variants passed all 25 protocol demos and the RTL and CSR tests, including resuming with a reprogrammed instruction. The full prefetch also passed the synthesized gate-level tests.

I compared the two versions with the original 36b architecture using the same local flow through CTS repair and initial global routing.

| Metric | Original | State only | State and LUTs |
| --- | ---: | ---: | ---: |
| Extra registers (both engines) | 0 | 72 | 144 |
| Synthesized cell area (µm²) | 386,071 | 389,557 | 395,480 |
| Cell area after CTS repair (µm²) | 450,621 | 453,515 | 459,909 |
| Timing repair buffers | 5,890 | 5,851 | 5,888 |
| Global routing wire length (µm) | 1,644,552 | 1,650,024 | 1,684,476 |
| Typical setup slack (ns) | +2.15 | +2.19 | +2.32 |
| Slow setup slack (ns) | -0.59 | -0.59 | +0.86 |
| Fast hold slack (ns) | +0.096 | +0.095 | +0.099 |
| Slow core setup slack with both FSMs enabled and programming idle (ns) | +2.50 | +1.63 | +2.50 |

Prefetching the state word and LUTs improves the overall slow corner by roughly 1.45ns for a 2.4% increase in synthesized area, with almost identical buffer counts. The state-only version has a smaller area cost, but its setup slack does not improve. I'm keeping the full prefetch for revision 3. These results use global routing estimates, so detailed routing and physical signoff still need to be checked.

The full GDS flow completed for revision 3 with DRC, LVS, antenna, hold and capacitance checks clear. Setup and slew violations remain at the slow corner, but there are far fewer violating endpoints than before.

| Post-route metric | Revision 2 (original) | Revision 3 |
| --- | ---: | ---: |
| Routed wire length (µm) | 1,185,246 | 1,215,956 |
| Timing repair buffers | 5,847 | 5,955 |
| Worst setup slack (ns) | -3.72 | -2.92 |
| Total negative setup slack (ns) | -759.19 | -25.73 |
| Setup violations | 320 | 35 |
| Slow slew violations | 718 | 650 |
| Worst hold slack (ns) | +0.102 | +0.101 |
| Worst setup slack with programming idle and FSMs enabled (ns) | -1.07 | -0.60 |

All 35 remaining setup violations originate from `rx_match_sel[1]`. The longest path passes through the pattern selector, comparator, TX LUT evaluation and successor instruction fetch into the CSR readback register. With programming idle, the worst path goes through the TX action memory to the TX bit counter. The remaining runtime timing issue is now concentrated around pattern matching and its use in the FSM decision bus.

### Pattern prefetch

The RX pattern selector was previously a 2b register that selected a 70b pattern config during the following cycle. Pattern selection, comparison and distribution of the match signal account for roughly 5.9ns of the 20.1ns runtime critical path. Similar to instruction prefetch, the current RX action can select the next pattern and register the full config on the same edge as the old selector. The effective masks are computed from the static CSRs before selecting the pattern, so the runtime comparator directly uses the registered value, mask and length.

The 650 slew violations in the routed instruction-prefetch design correspond to 146 nets. 327 pins have slews between 0.75 and 0.85ns, while 89 are above 1ns. The worst net (1.53ns) is part of the latch write-data distribution, and several other violations occur on the runtime enables and memory address logic.

Using the same local flow through initial global routing yielded the following results.

| Metric | Instruction prefetch | Instruction and pattern prefetch |
| --- | ---: | ---: |
| Synthesized cell area (µm²) | 395,480 | 400,040 |
| Cell area after CTS repair (µm²) | 459,909 | 465,608 |
| Timing repair buffers | 5,888 | 5,944 |
| Global routing wire length (µm) | 1,684,476 | 1,700,481 |
| Slow setup slack (ns) | +0.86 | +1.18 |
| Slow core setup slack with programming idle (ns) | +2.50 | +2.24 |
| Fast hold slack (ns) | +0.099 | +0.108 |
| Slow slew violations | 26 | 25 |

The update improves overall slow-corner slack by 0.32ns with a 1.2% area increase. The runtime path now ends at the selected pattern register, so the wide pattern mux has been moved to the previous cycle. All 25 demos, RTL, CSR and synthesized gate-level tests passed.

I also tried explicitly including the slow corner in `PNR_CORNERS`. The resulting ODBs were identical, since the resizer was already loading all 3 corners. Increasing `GRT_DESIGN_REPAIR_MAX_SLEW_PCT` from 30 to 45 inserted 57 additional buffers during post-global-routing design repair but gave essentially the same setup and hold slack, with 28 and 30 slow slew violations respectively. I kept the existing flow constraints for the next harden.

Further tracing showed that all 146 nets with slow-corner slew violations were over 100µm long. Their median length was 407µm, compared to 11µm across the design. The worst net was a 1,255µm write-data distribution wire driven by a `buf_1`, with 1.53ns slew. The flow's dedicated wire-length repair limits were both set to 0. I tried limiting wire length during the post-GRT design repair of the pattern-prefetch build.

| `GRT_DESIGN_REPAIR_MAX_WIRE_LENGTH` (µm) | Timing repair buffers | Slow slew violations | Slow setup slack (ns) | Fast hold slack (ns) |
| --- | ---: | ---: | ---: | ---: |
| 0 (original) | 6,080 | 28 | +1.25 | +0.108 |
| 400 | 6,277 | 3 | +1.26 | +0.052 |
| 300 | 6,637 | 0 | +1.26 | +0.038 |

The 400µm limit is a more promising compromise than increasing the slew margin. It adds roughly 200 buffers and clears most of the estimated slew violations, though hold margin is reduced. These are estimates after global-route design repair, and the configuration change is still experimental.

The full GDS flow with pattern prefetch and the original wire-length setting completed successfully. DRC, LVS, antenna, capacitance and hold checks passed.

| Post-route metric | Instruction prefetch | Instruction and pattern prefetch |
| --- | ---: | ---: |
| Routed wire length (µm) | 1,215,956 | 1,238,866 |
| Timing repair buffers | 5,955 | 6,092 |
| Worst setup slack (ns) | -2.92 | -2.78 |
| Total negative setup slack (ns) | -25.73 | -66.47 |
| Setup violations | 35 | 38 |
| Slow slew violations | 650 | 673 |
| Worst hold slack (ns) | +0.101 | +0.106 |
| Worst setup slack with programming idle and FSMs enabled (ns) | -0.60 | -1.42 |

The critical path has shifted to the prefetched pattern register. All 38 setup violations originate from `core_rst_n`, and the longest runtime path starts at the RX cycle counter, evaluates a LUT and fetches the action's match selection before loading the pattern register. Pattern prefetch has moved the delay into the preceding cycle, with little overall timing benefit in the routed design. The number of slew violations increased slightly, but the worst slew improved from 1.53ns to 1.17ns.
