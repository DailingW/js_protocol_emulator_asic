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

### Parallel LUT evaluation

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

### One-hot memory reads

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

Synthesizing the full design with one-hot reads reduces mapped cell area from 385,578µm² to 353,633µm² (8.3%), retaining all 5,248 latches. All 3 memory banks now use one-hot reads. The next GDS run will determine if the new read structure translates to less buffering and better timing after PNR.
