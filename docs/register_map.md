# Register map and host interface

This is the host-interface specification for the single `fsm_main` instance, which contains one RX FSM and one TX FSM. [`csr_controller.sv`](../src/csr_controller.sv) implements the core register addresses, run control, and state SRAM programming window in the chip-clock domain. [`tt_um_protocolemu_dailingw.sv`](../src/tt_um_protocolemu_dailingw.sv) connects it to the SPI peripheral through asynchronous command, response, and payload FIFOs.

## Pin assignments

| Pin | Function |
|---|---|
| `ui_in[0]` | SPI MOSI |
| `ui_in[1]` | SPI SCLK (independent of `clk`) |
| `ui_in[2]` | SPI CS_N, active low |
| `uo_out[0]` | SPI MISO |
| `uo_out[1]` | RX host event |
| `uo_out[2]` | TX host event |
| `uio[7:0]` | Eight configurable protocol pads |

The external protocol pad inputs pass through two system-clock synchronization stages before entering `fsm_main`. Account for their sampling latency when programming protocol timing and hold parallel inputs stable across the sampling window. The unused dedicated inputs and outputs are available for future debug/JTAG.

## Addressing and transport

- The register address space is byte-addressed (7-bit addresses, `0x00`–`0x7F`).
- All multi-byte values use little-endian byte order. The least significant byte is at the lowest register address.
- Each byte on SPI is transmitted MSB first, in SPI mode 0. Assert CS_N with SCLK low and wait at least one SCLK period before the first rising edge. After the last falling edge, keep SCLK low and CS_N asserted for at least one SCLK period before deasserting CS_N. At 50 MHz this is a 20 ns guard interval at each end of the frame.
- Write command = `0x80 | address`. Subsequent MOSI bytes are written to consecutive addresses.
- Read command = `address`. Subsequent MISO bytes return consecutive SPI-local registers. For registers in the chip-clock domain, use the deferred read procedure below.
- `0xFF` is the full-duplex streaming command. Address `0x7F` is reserved so it cannot collide with that command.
- Reserved bits are written as zero, ignored on writes, and returned as zero on reads. Reserved addresses are unavailable for normal access. Split bursts before reaching a reserved address.

The first MISO command byte returns a snapshot of `SPI_STATUS`. The implementation should register that snapshot so it is stable from CS assertion through the first falling SCLK edge, when the shifter captures the remaining status bits. A header snapshot can be stale when SCLK has been idle; use an explicit status read for flow control.

## Address-space overview

| Address range | Group | Location |
|---|---|---|
| `0x00–0x02` | Run control, reserved byte, pad output permissions | Chip clock |
| `0x03–0x07` | SPI status, stream availability, deferred read mailbox | SPI clock |
| `0x08–0x39` | RX setup CSRs | Chip clock |
| `0x3A–0x3F` | Reserved | — |
| `0x40–0x5D` | TX setup CSRs | Chip clock |
| `0x5E–0x5F` | Reserved | — |
| `0x60–0x70` | State SRAM programming window | Chip clock |
| `0x71` | Command FIFO availability | SPI clock |
| `0x72–0x74` | Core and state status | Chip clock |
| `0x75–0x7E` | Reserved for debug/status expansion | — |
| `0x7F` | Reserved for `STREAM_CMD` | — |

R/W denotes a readable and writable register, RO a read-only register, and WO a write-only command. All setup registers are reset to zero. Any unwritten configuration field retains its reset value.

## Global control and status (`0x00–0x07`)

| Address | Register | Access | Fields and behavior |
|---|---|---|---|
| `0x00` | `RUN_CONTROL` | R/W | `[0]` RX enable, `[1]` TX enable, `[7:2]` reserved. Reset is `0x00`. |
| `0x01` | Reserved | — | Available for future use. |
| `0x02` | `PAD_OE` | R/W | `[7:0]` maps directly to `cfg_uio_oe`; each bit grants output permission to that physical UIO pad. |
| `0x03` | `SPI_STATUS` | RO (SPI) | SPI-local status bits defined below. |
| `0x04` | `TX_FREE` | RO (SPI) | Conservative number of free bit entries in the host-to-FSM payload FIFO. |
| `0x05` | `RX_AVAILABLE` | RO (SPI) | Conservative number of unread bit entries in the FSM-to-host payload FIFO. |
| `0x06` | `READ_REQ` | WO (SPI) | `[6:0]` core register address to read; `[7]` reserved. The request travels through the ordered command queue. |
| `0x07` | `READ_DATA` | RO (SPI) | Most recent completed core-read byte. Read only with `SPI_STATUS.READ_VALID = 1`. Returns zero while invalid. |

`RUN_CONTROL`, `PAD_OE`, and the configuration banks live in the chip-clock domain. Each configuration write directly updates the addressed static CSR in `csr_controller` while both run enables are zero. SRAM writes are allowed while the target FSM is stopped. The host ensures that the required CSRs and SRAM state words have been programmed before setting a run enable.

### `SPI_STATUS` bit layout

| Bit | Name | Meaning |
|---:|---|---|
| 0 | `TX_READY` | At least one free bit entry in the MOSI-to-TX FIFO |
| 1 | `RX_VALID` | At least one readable bit in the RX-to-MISO FIFO |
| 2 | `CMD_READY` | At least one free entry in the configuration command FIFO |
| 3 | `READ_PENDING` | A core-register read request is outstanding |
| 4 | `READ_VALID` | `READ_DATA` holds a completed response |
| 5 | `STREAM_OVERFLOW` | Sticky MOSI payload overflow |
| 6 | `STREAM_UNDERRUN` | Sticky MISO payload underrun |
| 7 | `CMD_DROPPED` | Sticky indicator of a dropped write or rejected overlapping read request |

The transport error flags clear on chip reset. Payload FIFO levels are in **bits**, because the payload FIFOs use one-bit data entries. Each payload FIFO holds 64 bits (eight bytes). `CMD_FREE` counts complete register-write commands; the command FIFO holds 16 entries. The response FIFO holds two bytes. `async_fifo` reports conservative local occupancy from the synchronized Gray-code pointers, respecting the registered full/empty flags. Budget one command entry per written register byte in a burst. The current FIFO depths fit within the eight-bit level registers; if the depths are increased beyond 255 entries, the read mux must saturate or extend the level registers.

### Deferred core-register read

The current SPI peripheral needs `rdata` before the falling SCLK edge that starts the data byte; it cannot wait for an arbitrary chip-clock-domain response. The read mailbox keeps the SPI-side data mux entirely in the SCLK domain.

1. Write the target core address to `READ_REQ` (`0x06`). For example, write `0x57` to request the low byte of the TX clock period.
2. The command FIFO delivers the request to the core decoder after all earlier writes. The read response crosses back to the SPI domain through a response FIFO or a stable-data mailbox.
3. Poll `SPI_STATUS` (`0x03`) until `READ_VALID` is high. Each polling frame supplies SCLK edges needed by the CDC synchronizers.
4. Read `READ_DATA` (`0x07`). The result remains available for repeated reads until the next accepted `READ_REQ` or chip reset.

Accept only one outstanding SPI read request at a time. Accepting a new request clears `READ_VALID`; completing it clears `READ_PENDING` and sets `READ_VALID`. An overlapping request is rejected and sets `CMD_DROPPED`.

For example, MOSI transactions (each bracketed sequence is one CS_N-low frame) to read core register `0x57` are `[0x86, 0x57]`, repeated `[0x03, 0x00]` until bit 4 of the second MISO byte is set, and finally `[0x07, 0x00]`. The second MISO byte of the final frame is the result.

Only the SPI-local RO registers support immediate SPI register reads. Read all core registers using the mailbox. An invalid or prohibited core read returns zero and sets `CORE_ERROR`. A future JTAG interface can use the same core address decoder directly, without the SPI read mailbox.

## Common RX and TX setup registers

The RX bank starts at `0x08`; the TX bank starts at `0x40`. Both directions share a common layout for datapath mapping, counter limits and the cycle preset. These fields feed `rx_fsm_csr_t` and `tx_fsm_csr_t`.

All implemented registers in these setup banks are R/W static configuration. Writes are accepted only while both FSMs are disabled; reads return the stored values during configuration or execution. The existing address assignments have been retained, with the former runtime-initialization addresses reserved for future use.

| RX address | TX address | Register | Width | Description |
|---|---|---|---:|---|
| `0x08–0x0A` | `0x40–0x42` | `BIT_ORDER_MAP` | 24 | Eight packed three-bit physical pad indices |
| `0x0B` | `0x43` | `DATAPATH_CFG` | 3 | `[2:0]` width (lanes minus one), `[7:3]` reserved |
| `0x0C–0x14` | `0x44–0x4C` | Reserved | — | Available for future runtime debug access |
| `0x15–0x16` | `0x4D–0x4E` | `BIT_COUNT_LIMIT` | 16 | Bit-counter comparison threshold |
| `0x17–0x18` | `0x4F–0x50` | `CYCLE_COUNT_LIMIT` | 16 | Cycle-counter comparison threshold |
| `0x19–0x1A` | `0x51–0x52` | `AUX0_COUNT_LIMIT` | 16 | Auxiliary counter 0 threshold |
| `0x1B–0x1C` | `0x53–0x54` | `AUX1_COUNT_LIMIT` | 16 | Auxiliary counter 1 threshold |
| `0x1D–0x1E` | `0x55–0x56` | `CYCLE_COUNT_PRESET` | 16 | Value loaded by `CYCLE_LOAD_PRESET` during execution |

The common group occupies 23 addresses per direction, of which 14 contain static CSRs and nine are reserved. The width field ranges from 0 (one lane) through 7 (eight lanes).

For `BIT_ORDER_MAP`, physical pad `map[i]` occupies bits `[3*i+2 : 3*i]` of the 24-bit value, with lane 0 in bits 2:0. Write the three bytes least significant first. Only lanes 0 through the configured width are active. RX may observe output pads; TX data, clock and enabled control assignments must use distinct physical pads.

Counter limit conditions are unsigned `count >= limit`, so a zero limit is immediately true. The `CYCLE_LOAD_PRESET` action copies the preset into the live cycle counter; it leaves the limit unchanged.

## RX pattern setup (`0x1F–0x39`)

All three entries share one rolling 32-bit receive window and comparator. The RX action's `match_sel` selects one of the three entries. Selecting a different entry preserves the window. Both FSMs observe the selected result through `misc.pattern_match`.

| Address | Register | Width | Access |
|---|---|---:|---|
| `0x1F–0x22` | `PATTERN1_VALUE` | 32 | R/W |
| `0x23–0x26` | `PATTERN1_MASK` | 32 | R/W |
| `0x27` | `PATTERN1_LENGTH` | 6 | R/W |
| `0x28–0x2B` | `PATTERN2_VALUE` | 32 | R/W |
| `0x2C–0x2F` | `PATTERN2_MASK` | 32 | R/W |
| `0x30` | `PATTERN2_LENGTH` | 6 | R/W |
| `0x31–0x34` | `PATTERN3_VALUE` | 32 | R/W |
| `0x35–0x38` | `PATTERN3_MASK` | 32 | R/W |
| `0x39` | `PATTERN3_LENGTH` | 6 | R/W |

The pattern and mask are right-aligned; the most recent accepted RX bit occupies bit 0. Mask bits set to one participate in the match. Lengths 1–32 enable matching; zero and 33–63 disable it. Length register bits 7:6 are reserved. Match selection `0`, `1`, and `2` selects patterns 1, 2, and 3 respectively. `MATCH_CRC` (selection 3) currently returns false.

For an eight-bit pattern `0xA0` with an ignored low bit, write `0x000000A0` to `PATTERN1_VALUE`, `0x000000FE` to `PATTERN1_MASK`, and `0x08` to `PATTERN1_LENGTH`.

## TX clock, control GPIO, and electrical setup (`0x57–0x5D`)

| Address | Register | Width | Fields and behavior |
|---|---|---:|---|
| `0x57–0x58` | `CLOCK_PERIOD` | 16 | System-clock cycles per clock *toggle* (half period). Zero disables automatic toggling. |
| `0x59` | `CLOCK_CONFIG` | 5 | `[2:0]` clock pad index, `[3]` clock pad enable, `[4]` idle level, `[7:5]` reserved |
| `0x5A–0x5B` | `CONTROL_PAD_MAP` | 12 | Four packed three-bit control-channel pad indices; upper four bits reserved |
| `0x5C` | `CONTROL_CONFIG` | 8 | `[3:0]` control channel enables; `[7:4]` initial logical levels for channels 3:0 |
| `0x5D` | `OPEN_DRAIN_MASK` | 8 | One bit per physical UIO pad. Set a bit to enable open-drain behavior. |

All entries are R/W static configuration. The TX FSM's `clock_cmd` controls the clock generator, and `control_level[3:0]` sets the enabled logical control-channel levels. `CONTROL_PAD_MAP[3*i+2:3*i]` assigns channel `i` to its physical pad. Clock and GPIO mappings are independent of the TX payload lanes.

`PAD_OE` is the global output-permission mask. A clock or control pad must be enabled in its own configuration AND permitted by `PAD_OE`. The remaining enabled pads form the payload drive mask in the current RTL, so include only intended output pads in `PAD_OE`. `data_mode` further enables/releases those payload pads. `OPEN_DRAIN_MASK` applies after all logical drive sources are combined: a logical one releases an open-drain pad, and a logical zero drives it low. Each pad's input remains observable. Configuration writes can enable clock and GPIO outputs before the TX FSM starts. Write `PAD_OE` last if the pads should remain released while configuring. Stopping execution holds the last commanded output levels and drive mode.

Configuration should assign distinct active TX data, clock and GPIO pads. Current RTL gives clock priority over GPIO and GPIO priority over payload for overlapping assignments; overlaps are a host configuration error. A future debug diagnostic can report mapping conflicts.

## State SRAM programming window (`0x60–0x70`)

Each direction owns 64 × 128-bit state words, for 1,024 bytes per direction. State SRAM contents are programmed by the host before execution. Chip reset inhibits accesses and clears runtime validity; it does not erase SRAM contents.

| Address | Register | Width | Access |
|---|---|---:|---|
| `0x60` | `SRAM_SELECT` | 7 | R/W; `[5:0]` state word address, `[6]` bank (0 RX, 1 TX), `[7]` reserved |
| `0x61–0x70` | `SRAM_BYTE[0..15]` | 8 each | R/W; bytes of the selected state word, least significant first |

Each write to the window programs one byte using the SRAM's per-bit write mask. For byte offset `i = address - 0x61`, drive the selected SRAM's `state_mem_*_en` and `state_mem_*_we`, with `state_mem_*_addr = SRAM_SELECT[5:0]`, data byte at `[8*i+7:8*i]`, and mask `0xFF` at those same bit positions. All other mask bits are zero. No 128-bit assembly buffer is required for this programming scheme.

A single SPI write frame starting at `0x60` can set the bank/state selector and then program all sixteen bytes through auto-incremented addresses. For example, `[0xE0, 0x45, b0, ..., b15]` writes TX state 5. This frame requires capacity for 17 commands if no queue entries are consumed during the transfer. For smaller available capacity, split the burst into a selector write followed by writes starting at the appropriate byte-window addresses. A subsequent frame can select another state. The SRAM state address itself does not auto-increment.

To read a byte using SPI, write `SRAM_SELECT` first, then use `READ_REQ` with the desired byte address (`0x61` through `0x70`). The core controller issues a synchronous SRAM read, waits for `state_word_*_valid`, selects the requested byte, and returns it in `READ_DATA`. Only the corresponding stopped FSM's SRAM can be externally read or written. A running FSM owns its SRAM port internally.

### State word format

This is the logical layout of each 128-bit `cfg_word_t`, independent of any later physical SRAM bit permutation.

| State word bits | Field |
|---|---|
| 127:113 | LUT 1 input indices (three five-bit indices) |
| 112:98 | LUT 2 input indices (three five-bit indices) |
| 97:90 | LUT 1 truth table |
| 89:82 | LUT 2 truth table |
| 81:76 | Branch 1 jump target |
| 75:70 | Branch 2 jump target |
| 69 | Default advance (increment state if both LUTs are false) |
| 68:46 | Default branch action |
| 45:23 | Branch 2 action |
| 22:0 | Branch 1 action |

The selected 23-bit action is interpreted as `rx_action_t` or `tx_action_t`, as defined in [`fsm_ctrl_pkg.sv`](../src/pkg/fsm_ctrl_pkg.sv). LUT 1 has branch priority over LUT 2. Serialize the whole state word little endian, with byte 0 carrying bits 7:0.

## Additional status and debug space (`0x71–0x7E`)

| Address | Register | Access | Description |
|---|---|---|---|
| `0x71` | `CMD_FREE` | RO (SPI) | Conservative number of free entries in the ordered configuration command FIFO |
| `0x72` | `CORE_STATUS` | RO (core) | `[0]` reserved, `[1]` RX run enable, `[2]` TX run enable, `[3]` sticky core command error, `[7:4]` reserved |
| `0x73` | `RX_STATE` | RO (core) | `[5:0]` current RX state address |
| `0x74` | `TX_STATE` | RO (core) | `[5:0]` current TX state address |
| `0x75–0x7E` | Reserved | — | Future debug/status extensions |

`CORE_ERROR` is set by rejected core commands, including configuration writes during execution, SRAM accesses while the selected FSM is running, accesses to reserved addresses, and writes to read-only registers. Invalid reads return zero. The error clears on chip reset. The state-address registers describe runtime state. Live counters and flags can be exposed in reserved addresses later for debugging.

The `host_event_rx` and `host_event_tx` outputs are independent registered levels driven by each FSM's `host_event` action. They are routed to `uo_out[1]` and `uo_out[2]`, respectively. Each output clears on reset and when its FSM stops executing the event action.

## Full-duplex payload access

Send command byte `0xFF` with CS_N low. The rest of that selected frame transfers one payload bit in each direction per SCLK rising edge. MOSI writes the TX FIFO and MISO reads the RX FIFO; the header is not payload. Raise CS_N to return to register-command decoding on the next frame. FIFO contents persist across frames and clear on chip reset.

For a valid full-duplex burst, limit the number of payload bits to the smaller of `TX_FREE` and `RX_AVAILABLE` from explicit status reads. The SPI clock can be stopped between frames, so status values may be conservative until subsequent clocks synchronize the pointers. For a byte-oriented host, use only complete bytes within the available bit count. MOSI payload is dropped when the TX FIFO is full; if the RX FIFO is empty, MISO sends zero. Both conditions set sticky transport error flags.

The current streaming command always attempts both directions. For example, to prime the TX FIFO before any RX data is available, the host can budget using `TX_FREE`, discard the MISO bits, and expect `STREAM_UNDERRUN` to become set. A future direction-only mode could avoid enqueuing dummy MOSI bits during reads and raising expected underruns during TX-only writes. Such an extension would require allocating another reserved command encoding or adding a streaming mode CSR.

## Startup and configuration access rules

1. Assert and release hardware reset with CS_N high. Reset clears FIFO pointers, configuration storage, and FSM execution state. Both clocks have two-stage reset synchronizers; supply at least two rising edges of `clk` and SCLK with CS_N high before the first command. Program required SRAM words because the memory itself is not reset.
2. Keep `RUN_CONTROL = 0x00`. Write the RX, TX, and pad configuration bytes relevant to the protocol. Unwritten fields retain their reset values. Use `CMD_FREE` or `CMD_READY` to avoid overflowing the command queue.
3. Program the RX/TX SRAM state words through the programming window. Steps 2 and 3 may be exchanged while the run enables are zero. Optional readback uses the mailbox.
4. Write `0x01` for RX-only, `0x02` for TX-only, or `0x03` for both to `RUN_CONTROL`. Each FSM starts at state 0 after reset. The runtime state-fetch logic inside `fsm_main` gates actions until a valid fetched word is available.
5. Exchange payload through `STREAM_CMD`. Stop either direction by updating `RUN_CONTROL`. Re-enabling a stopped direction resumes its retained runtime state. For a fresh configuration and datapath state, reset and repeat the setup sequence.

## Static and dynamic register storage

The static configuration contains 481 meaningful bits: 317 RX bits, 156 TX bits, and eight pad-enable bits. The byte-aligned map uses 63 implemented setup bytes: 41 RX bytes, 21 TX bytes, and one shared pad-mask byte. `csr_controller` owns this single bank and continuously drives `cfg_rx`, `cfg_tx`, and `cfg_uio_oe` into `fsm_main`. In particular, `misc` uses the static counter limits and cycle preset directly.

The dynamic FSM registers contain 144 bits: four 16-bit counters, two one-bit flags, and one six-bit state address per direction. `fsm_main` and its `misc` instances reset these registers to zero and update them through runtime actions. The initial state is therefore always state 0, and programmed actions can set flags or load the cycle preset. Setup writes are complete before the run-enable command is processed, so a separate configuration commit strobe and duplicate configuration bank are unnecessary.

## Main-module interface and future JTAG

The core register decoder operates in the chip `clk` domain independently of how a command arrives. Its request interface is `req_valid`, `req_ready`, `req_write`, `req_addr[6:0]`, and `req_wdata[7:0]`. A request is accepted on a rising `clk` edge with both valid and ready asserted. Every read returns one byte on `rsp_rdata[7:0]`, held with `rsp_valid` until `rsp_ready` is asserted. Writes have no response; failed commands set `CORE_ERROR`. During an outstanding SRAM read or an unconsumed response the controller deasserts `req_ready`.

The SPI frontend provides an ordered async write-command FIFO carrying `{addr[6:0], wdata[7:0]}`; `READ_REQ` is decoded into a core read operation on the chip-clock side. The response FIFO returns read results to the SCLK-domain mailbox. Run enables are processed in that same command order, after all preceding configuration and SRAM writes.

A future JTAG frontend can enqueue the same core read/write requests, arbitrate access with SPI, and route replies to the requesting frontend. Core configuration addresses, state SRAM access, run control, and runtime debug addresses remain the same for both transports. SPI-local status and the SPI read mailbox belong only to the SPI frontend. The unused dedicated pins can support JTAG later.

The top level asserts reset in both FIFO domains together and releases it synchronously to each clock. CS transitions reset SPI frame state only. The SRAM hierarchy paths in `src/config.json` match the four synthesized macros, placed in two bottom-aligned columns at the left and right edges of the tile. `src/timing.sdc` constrains the independent 50 MHz chip clock and provisional 50 MHz SCLK. The crossing maximum delay is the shorter clock period, with cross-clock hold checks excluded. The SPI IO budget and target SCLK period should match the intended host before physical signoff.
