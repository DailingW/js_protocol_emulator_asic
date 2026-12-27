# Register map and host interface

This is the proposed host-interface specification for the single `fsm_main` instance, which contains one RX FSM and one TX FSM. The register addresses below are the interface to implement in the main-module configuration controller. The SPI peripheral and FSM datapaths already exist; the address decoder, CDC command transport, mailbox, and FIFO level reporting are still to be implemented.

## Addressing and transport

- The register address space is byte-addressed (7-bit addresses, `0x00`–`0x7F`).
- All multi-byte values use little-endian byte order. The least significant byte is at the lowest register address.
- Each byte on SPI is transmitted MSB first, in SPI mode 0. Assert CS_N low before the first clock edge and deassert it to end a transaction.
- Write command = `0x80 | address`. Subsequent MOSI bytes are written to consecutive addresses.
- Read command = `address`. Subsequent MISO bytes return consecutive SPI-local registers. For registers in the chip-clock domain, use the deferred read procedure below.
- `0xFF` is the full-duplex streaming command. Address `0x7F` is reserved so it cannot collide with that command.
- Reserved bits are written as zero, ignored on writes, and returned as zero on reads. Reserved addresses are unavailable for normal access. Split bursts before reaching a reserved address.

The first MISO command byte returns a snapshot of `SPI_STATUS`. The implementation should register that snapshot so it is stable from CS assertion through the first falling SCLK edge, when the shifter captures the remaining status bits. A header snapshot can be stale when SCLK has been idle; use an explicit status read for flow control.

## Address-space overview

| Address range | Group | Location |
|---|---|---|
| `0x00–0x02` | Run control, configuration commit, pad output permissions | Chip clock |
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
| `0x00` | `RUN_CONTROL` | R/W | `[0]` RX enable, `[1]` TX enable, `[7:2]` reserved. Reset is `0x00`. Nonzero enables require a committed configuration. |
| `0x01` | `CFG_COMMIT` | WO | Write `0x01` to load all setup CSRs into `fsm_main` on one qualified `cfg_we` edge. Both run enables must be zero. A zero write does nothing. |
| `0x02` | `PAD_OE` | R/W | `[7:0]` maps directly to `cfg_uio_oe`; each bit grants output permission to that physical UIO pad. |
| `0x03` | `SPI_STATUS` | RO (SPI) | SPI-local status bits defined below. |
| `0x04` | `TX_FREE` | RO (SPI) | Conservative number of free bit entries in the host-to-FSM payload FIFO. |
| `0x05` | `RX_AVAILABLE` | RO (SPI) | Conservative number of unread bit entries in the FSM-to-host payload FIFO. |
| `0x06` | `READ_REQ` | WO (SPI) | `[6:0]` core register address to read; `[7]` reserved. The request travels through the ordered command queue. |
| `0x07` | `READ_DATA` | RO (SPI) | Most recent completed core-read byte. Read only with `SPI_STATUS.READ_VALID = 1`. Returns zero while invalid. |

`RUN_CONTROL`, `PAD_OE`, and the configuration banks live in the chip-clock domain. Configuration writes update a shadow register bank; `CFG_COMMIT` transfers its values to the active FSM registers. A configuration write marks the shadow configuration as uncommitted. SRAM writes can occur before or after commit, while the target FSM is stopped. A valid commit does not attest that the required SRAM state words have been programmed; the host ensures that before starting the FSM.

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

The transport error flags clear on chip reset. Payload FIFO levels are in **bits**, because the payload FIFOs use one-bit data entries. `CMD_FREE` counts complete register-write commands. The level registers saturate at 255 if a future FIFO is deeper. The current `async_fifo` only exposes full/empty; integration must add conservative occupancy reporting from the synchronized Gray-code pointers for `TX_FREE`, `RX_AVAILABLE`, and `CMD_FREE`, respecting the registered full/empty flags. Budget one command entry per written register byte in a burst.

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

The RX bank starts at `0x08`; the TX bank starts at `0x40`. Both directions share a common layout for datapath mapping, initial FSM state, counters, and flags. These fields feed `rx_fsm_csr_t` and `tx_fsm_csr_t`.

All registers in these setup banks are R/W shadow configuration. Writes and commits are accepted only while both FSMs are disabled. Reads return the configured initial values and limits; live counters are separate runtime state.

| RX address | TX address | Register | Width | Description |
|---|---|---|---:|---|
| `0x08–0x0A` | `0x40–0x42` | `BIT_ORDER_MAP` | 24 | Eight packed three-bit physical pad indices |
| `0x0B` | `0x43` | `DATAPATH_CFG` | 5 | `[2:0]` width (lanes minus one), `[3]` initial `flag0`, `[4]` initial `flag1` |
| `0x0C` | `0x44` | `INITIAL_STATE` | 6 | `[5:0]` initial SRAM state address |
| `0x0D–0x0E` | `0x45–0x46` | `BIT_COUNT_INIT` | 16 | Initial bit counter |
| `0x0F–0x10` | `0x47–0x48` | `CYCLE_COUNT_INIT` | 16 | Initial system-clock cycle counter |
| `0x11–0x12` | `0x49–0x4A` | `AUX0_COUNT_INIT` | 16 | Initial auxiliary counter 0 |
| `0x13–0x14` | `0x4B–0x4C` | `AUX1_COUNT_INIT` | 16 | Initial auxiliary counter 1 |
| `0x15–0x16` | `0x4D–0x4E` | `BIT_COUNT_LIMIT` | 16 | Bit-counter comparison threshold |
| `0x17–0x18` | `0x4F–0x50` | `CYCLE_COUNT_LIMIT` | 16 | Cycle-counter comparison threshold |
| `0x19–0x1A` | `0x51–0x52` | `AUX0_COUNT_LIMIT` | 16 | Auxiliary counter 0 threshold |
| `0x1B–0x1C` | `0x53–0x54` | `AUX1_COUNT_LIMIT` | 16 | Auxiliary counter 1 threshold |
| `0x1D–0x1E` | `0x55–0x56` | `CYCLE_COUNT_PRESET` | 16 | Value loaded by `CYCLE_LOAD_PRESET` during execution |

The common group occupies 23 addresses per direction. In `DATAPATH_CFG`, bits 7:5 are reserved. In `INITIAL_STATE`, bits 7:6 are reserved. The width field ranges from 0 (one lane) through 7 (eight lanes).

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

All entries are R/W shadow configuration. The TX FSM's `clock_cmd` controls the clock generator, and `control_level[3:0]` sets the enabled logical control-channel levels. `CONTROL_PAD_MAP[3*i+2:3*i]` assigns channel `i` to its physical pad. Clock and GPIO mappings are independent of the TX payload lanes.

`PAD_OE` is the global output-permission mask. A clock or control pad must be enabled in its own configuration AND permitted by `PAD_OE`. The remaining enabled pads form the payload drive mask in the current RTL, so include only intended output pads in `PAD_OE`. `data_mode` further enables/releases those payload pads. `OPEN_DRAIN_MASK` applies after all logical drive sources are combined: a logical one releases an open-drain pad, and a logical zero drives it low. Each pad's input remains observable. Committing the setup can enable clock and GPIO outputs before the TX FSM starts. Stopping execution holds the last commanded output levels and drive mode.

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
| `0x72` | `CORE_STATUS` | RO (core) | `[0]` configuration committed, `[1]` RX run enable, `[2]` TX run enable, `[3]` sticky core command error, `[7:4]` reserved |
| `0x73` | `RX_STATE` | RO (core) | `[5:0]` current RX state address |
| `0x74` | `TX_STATE` | RO (core) | `[5:0]` current TX state address |
| `0x75–0x7E` | Reserved | — | Future debug/status extensions |

`CORE_ERROR` is set by rejected core commands, including configuration writes during execution, SRAM accesses while the selected FSM is running, and nonzero run enables before a configuration commit. It clears on chip reset. The state-address registers describe runtime state, whereas `INITIAL_STATE` in each setup bank describes the configured starting address. Live counters are not exposed at present; reserve the debug region for a later expansion rather than mixing live state into the initialization registers.

The existing `host_event` output is a registered level combining the RX and TX event actions. The top level can route it to a dedicated `uo_out` pin; it is not a sticky state register.

## Full-duplex payload access

Send command byte `0xFF` with CS_N low. The rest of that selected frame transfers one payload bit in each direction per SCLK rising edge. MOSI writes the TX FIFO and MISO reads the RX FIFO; the header is not payload. Raise CS_N to return to register-command decoding on the next frame. FIFO contents persist across frames and clear on chip reset.

For a valid full-duplex burst, limit the number of payload bits to the smaller of `TX_FREE` and `RX_AVAILABLE` from explicit status reads. The SPI clock can be stopped between frames, so status values may be conservative until subsequent clocks synchronize the pointers. For a byte-oriented host, use only complete bytes within the available bit count. MOSI payload is dropped when the TX FIFO is full; if the RX FIFO is empty, MISO sends zero. Both conditions set sticky transport error flags.

The current streaming command always attempts both directions. For example, to prime the TX FIFO before any RX data is available, the host can budget using `TX_FREE`, discard the MISO bits, and expect `STREAM_UNDERRUN` to become set. A future direction-only mode could avoid enqueuing dummy MOSI bits during reads and raising expected underruns during TX-only writes. Such an extension would require allocating another reserved command encoding or adding a streaming mode CSR.

## Startup and configuration access rules

1. Assert and release hardware reset with CS_N high. Reset clears FIFO pointers, configuration storage, and FSM execution state. Supply enough SCLK edges with CS_N high for the SPI-domain reset synchronizer to release before the first command (for a two-stage synchronizer, at least two rising edges). Program required SRAM words because the memory itself is not reset.
2. Keep `RUN_CONTROL = 0x00`. Write the RX, TX, and pad configuration bytes into the shadow registers. Use `CMD_FREE` or `CMD_READY` to avoid overflowing the command queue.
3. Write `0x01` to `CFG_COMMIT` to issue one `cfg_we` pulse while both FSMs are disabled. Wait for the commit edge to be consumed before any START operation is accepted.
4. Program the RX/TX SRAM state words through the programming window. Steps 3 and 4 may be exchanged while the run enables are zero. Optional readback uses the mailbox.
5. Write `0x01` for RX-only, `0x02` for TX-only, or `0x03` for both to `RUN_CONTROL`. The runtime state-fetch logic inside `fsm_main` fetches the initial state and gates actions until a valid fetched word is available.
6. Exchange payload through `STREAM_CMD`. Stop either direction by updating `RUN_CONTROL`. Re-enabling a stopped direction resumes its retained runtime state. For a fresh configuration and datapath state, reset and repeat the setup sequence; a commit alone reloads setup registers and counters but leaves payload FIFOs, matcher history, and other datapath state intact.

The programmed registers contain 625 meaningful bits: 389 RX bits, 228 TX bits, and eight pad-enable bits. The byte-aligned map occupies 81 bytes: 50 RX bytes, 30 TX bytes, and one shared pad-mask byte. The remaining bits in those bytes are reserved padding. The shadow bank feeds the existing parallel `cfg_we` interface, so its storage is in addition to the active registers inside `fsm_main`. If area becomes tight, the static configuration can later be held in one bank with writes gated while stopped, while retaining this byte-address map.

## Main-module interface and future JTAG

The core register decoder should operate in the chip `clk` domain independently of how a command arrives. Its request interface can carry an address (7 bits), read/write operation, write data (8 bits), and valid/ready handshake. A core read returns an 8-bit response with valid/ready handshake. The SPI frontend provides an ordered async write-command FIFO carrying `{addr[6:0], wdata[7:0]}`; `READ_REQ` is decoded into a core read operation. A response FIFO or bundled-data mailbox returns read results to the SCLK domain. START and CSR commits must be processed in that same command order, with the commit and SRAM operations complete before execution is enabled.

A future JTAG frontend can enqueue the same core read/write requests, arbitrate access with SPI, and route replies to the requesting frontend. Core configuration addresses, state SRAM access, commit semantics, and runtime debug addresses remain the same for both transports. SPI-local status and the SPI read mailbox belong only to the SPI frontend. Reserve the unused dedicated input/output pins for possible JTAG and host-event signals; actual pin assignments can be chosen during top-level hookup.

Implementation dependencies for the main module are the two payload `async_fifo` instances, the ordered command CDC, the shadow CSR bank and address decoder, SRAM byte-write/readback logic, and the SPI-local status/read-response logic. FIFO reset must be asserted in both domains together and released safely with respect to each domain; CS transitions reset SPI frame state only. The current physical-design configuration also needs its four SRAM hierarchy paths updated after the top-level instance is chosen.
