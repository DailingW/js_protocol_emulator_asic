module fsm_main import fsm_ctrl_pkg::*, fsm_misc_pkg::*; (
    input logic clk,
    input logic rx_en,
    input logic tx_en,
    input logic rst_n,

    input logic [7:0] uio_in,               // input pads
    output logic [7:0] uio_out,             // physical pad data
    output logic [7:0] uio_oe,              // physical pad output enables
    output logic host_event_rx, host_event_tx,

    // Static setup from csr_controller, synchronous to clk.
    // Reset before configuring; change these values while both FSMs are disabled.
    input rx_fsm_csr_t cfg_rx,
    input tx_fsm_csr_t cfg_tx,
    input logic [7:0] cfg_uio_oe,

    output state_t state_rx, state_tx,

    // Shared programming bus from the CSR controller. A stopped engine
    // uses these signals to access one of its three configuration banks.
    input logic mem_rx_prog_en,
    input logic mem_tx_prog_en,
    input logic mem_wr_en,
    input logic [1:0] mem_bank,
    input logic [4:0] mem_addr,
    input logic [MEM_WORD_W-1:0] mem_wdata,
    output logic [MEM_WORD_W-1:0] mem_rx_rdata,
    output logic [MEM_WORD_W-1:0] mem_tx_rdata,

    // Output async fifo rx for rx out stream to push to
    // Input async fifo tx for tx in stream to pull from
    // Stream endpoints for the future FIFO interface.
    output logic rx_out_stream, rx_out_stream_valid, 
    input logic rx_out_stream_ready,
    input logic tx_in_stream, tx_in_stream_valid,
    output logic tx_in_stream_ready
);

// Each direction has its own state, LUT and action configuration tables.
logic rx_execute, tx_execute;
logic rx_run_q, tx_run_q;
state_t next_state_rx, next_state_tx;
lut_cfg_t lut1_cfg_rx, lut2_cfg_rx, lut1_cfg_tx, lut2_cfg_tx;
state_t jump_target1_rx, jump_target2_rx, jump_target1_tx, jump_target2_tx;
logic default_advance_rx, default_advance_tx;
logic [1:0] action_sel_rx, action_sel_tx;
logic [ACTION_W-1:0] action_rx, action_tx;

// The existing one-cycle startup delay also primes the prefetch registers
// with the current state's instruction before the first execution edge.
assign rx_execute = rst_n && rx_en && rx_run_q && !mem_rx_prog_en;
assign tx_execute = rst_n && tx_en && tx_run_q && !mem_tx_prog_en;

fsm_mem u_state_mem_rx (
    .clk(clk),
    .rst_n(rst_n),
    .prog_en(mem_rx_prog_en && !rx_en),
    .wr_en(mem_wr_en),
    .prog_bank(mem_bank),
    .prog_addr(mem_addr),
    .wr_data(mem_wdata),
    .prog_rdata(mem_rx_rdata),
    .fetch_addr(next_state_rx),
    .action_sel(action_sel_rx),
    .lut1_cfg(lut1_cfg_rx),
    .lut2_cfg(lut2_cfg_rx),
    .jump_target1(jump_target1_rx),
    .jump_target2(jump_target2_rx),
    .default_advance(default_advance_rx),
    .action(action_rx)
);

fsm_mem u_state_mem_tx (
    .clk(clk),
    .rst_n(rst_n),
    .prog_en(mem_tx_prog_en && !tx_en),
    .wr_en(mem_wr_en),
    .prog_bank(mem_bank),
    .prog_addr(mem_addr),
    .wr_data(mem_wdata),
    .prog_rdata(mem_tx_rdata),
    .fetch_addr(next_state_tx),
    .action_sel(action_sel_tx),
    .lut1_cfg(lut1_cfg_tx),
    .lut2_cfg(lut2_cfg_tx),
    .jump_target1(jump_target1_tx),
    .jump_target2(jump_target2_tx),
    .default_advance(default_advance_tx),
    .action(action_tx)
);

logic [7:0] uio_in_prev;  // last sampled pad state
logic uio_in_prev_valid;  // initial settling on startup doesn't count
logic [7:0] rise, fall;   // rising edge, falling edge detection
assign rise = uio_in_prev_valid ? (uio_in & ~uio_in_prev) : 8'b0;
assign fall = uio_in_prev_valid ? (~uio_in & uio_in_prev) : 8'b0;

always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
        uio_in_prev <= 8'b0;
        uio_in_prev_valid <= 1'b0;
    end else begin
        uio_in_prev <= uio_in;
        uio_in_prev_valid <= 1'b1;
    end
end

/*
Dynamic FSM registers (per fsm_main, 1 RX + 1 TX FSM)
Initialization: reset to zero; update through FSM actions during execution.
  - Bit, cycle, aux0, aux1 counters, 4x 16b per FSM, 128b total
  - State counter, 5b per FSM, 10b total
  - Flags, 2b per FSM, 4b total (local flag and outgoing handshake flag)
  Total: 142b. Static CSRs reside in csr_controller and feed this module directly.

NOTE: TX modes (selected through tx_width and bit_order_map):
  - Serial (width = 0): stream one payload bit per accepted advance, e.g. UART or SPI.
  - Parallel (width = 1..7): assemble 2..8 payload bits and launch them together.
        - Width = 7 also supports a raw 8b pad image packaged by the host, assembled
          over eight clk cycles with each bit mapped to its desired output pad.
  - Planned clock_cmd and four-bit control_level actions drive the configured
    clock/control pads independently of payload data (e.g. SCLK/CS_N). Keep their pad assignments
    outside the active data-pad map. Host supplies payload, timing and start control.
  - data_mode action selects payload, constant 0/1, or release on data pads
    (e.g. UART start/stop bits or I2C turnaround).
  - Generalized READY/VALID/BUSY-to-pad routing deferred for now.
 */

logic [2:0] rx_width, tx_width;
logic [7:0][2:0] bit_order_map_rx, bit_order_map_tx;
wire [2:0] rx_index_map [7:0], tx_index_map [7:0];
// output enable mask: which pads TX is allowed to drive
// open_drain_mask: which pads are open drain
logic [7:0] output_enable_mask, open_drain_mask;
// RX pattern configs with masks trimmed to their configured lengths.
rx_pattern_csr_t [2:0] rx_patterns;
// TX clock generator output for master control
logic [15:0] tx_clk_period;
logic tx_clk_en, tx_clk_idle;
logic [2:0] tx_clk_pad;
// TX 4 GPIO pads for driving output signals
logic [3:0][2:0] tx_control_pad_map;
logic [3:0] tx_control_pad_en;
logic [3:0] tx_control_initial_level;

assign rx_width = cfg_rx.width;
assign tx_width = cfg_tx.width;
assign bit_order_map_rx = cfg_rx.bit_order_map;
assign bit_order_map_tx = cfg_tx.bit_order_map;
assign output_enable_mask = cfg_uio_oe;
assign open_drain_mask = cfg_tx.open_drain_mask;
// These CSRs are static during execution, so prepare each effective mask
// before the selected action chooses the next pattern.
for (genvar p = 0; p < 3; p++) begin : gen_pattern_config
    assign rx_patterns[p].value = cfg_rx.patterns[p].value;
    assign rx_patterns[p].length = cfg_rx.patterns[p].length;
    assign rx_patterns[p].mask = cfg_rx.patterns[p].mask &
                                 (32'hffff_ffff >> (6'd32 - cfg_rx.patterns[p].length));
end
assign tx_clk_period = cfg_tx.clk_period;
assign tx_clk_en = cfg_tx.clk_en;
assign tx_clk_idle = cfg_tx.clk_idle;
assign tx_clk_pad = cfg_tx.clk_pad;
assign tx_control_pad_map = cfg_tx.control_pad_map;
assign tx_control_pad_en = cfg_tx.control_pad_en;
assign tx_control_initial_level = cfg_tx.control_initial_level;

// Register the successor on the same edge that consumes the selected action.
always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
        state_rx <= '0;
        rx_run_q <= 1'b0;
    end else begin
        rx_run_q <= rx_en;
        if (rx_execute)
            state_rx <= next_state_rx;
    end
end

always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
        state_tx <= '0;
        tx_run_q <= 1'b0;
    end else begin
        tx_run_q <= tx_en;
        if (tx_execute)
            state_tx <= next_state_tx;
    end
end

for (genvar lane = 0; lane < 8; lane++) begin : gen_index_map
    assign rx_index_map[lane] = bit_order_map_rx[lane];
    assign tx_index_map[lane] = bit_order_map_tx[lane];
end

rx_action_t rx_action;
tx_action_t tx_action;
misc_t misc_rx, misc_tx;
logic flag1_rx, flag1_tx;
logic rx_bit_accepted;
logic pattern_match_rx;
match_sel_e rx_match_sel, next_match_sel;
rx_pattern_csr_t selected_pattern, pattern_fetch;
logic [3:0] bit_count_inc_rx, bit_count_inc_tx;
logic rx_capacity_ready;
logic tx_parallelizer_ready, tx_out_stream_ready, tx_out_stream_valid, tx_group_available;
// payload_pad_out: last payload transmitted by tx parallelizer
// payload_pad_mask: what pads belong to payload datapath besides clock and GPIO
// Before data_mode is applied, raw payload pads + mask
logic [7:0] payload_pad_out, payload_pad_mask;
// payload_drive_out: desired signal levels for the payload pads
// payload_drive_mask: mask indicating which payload pads are actively driven
// After data_mode is applied,  actual drive levels + mask
logic [7:0] payload_drive_out, payload_drive_mask;
data_mode_e tx_data_mode;
logic [7:0] clock_pad_mask, clock_pad_out;
logic [7:0] gpio_pad_mask, gpio_pad_out;
logic [7:0] logical_pad_out;    // Desired signal levels generated by TX datapath

assign rx_action = rx_action_t'(action_rx);
assign tx_action = tx_action_t'(action_tx);

// The host can monitor each registered action level on a dedicated output.
always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
        host_event_rx <= 1'b0;
        host_event_tx <= 1'b0;
    end else begin
        host_event_rx <= rx_execute && rx_action.host_event;
        host_event_tx <= tx_execute && tx_action.host_event;
    end
end

assign rx_bit_accepted = rx_out_stream_valid && rx_out_stream_ready;
assign bit_count_inc_rx = rx_bit_accepted ? 4'd1 : 4'd0;
assign tx_out_stream_ready = tx_action.advance && (tx_action.data_mode == DATA_TX);
assign bit_count_inc_tx = (tx_execute && tx_out_stream_valid && tx_out_stream_ready)
                        ? ({1'b0, tx_width} + 4'd1) : 4'd0;

// Qualify both sides of the TX FIFO handshake with the same load request.
assign tx_in_stream_ready = tx_action.load && tx_parallelizer_ready;

// FSM Logic
fsm u_fsm_rx (
    .rst(~rst_n),
    .en(rx_execute),
    .uio_in(uio_in),
    .rise_edge(rise),
    .fall_edge(fall),
    .misc(misc_rx),
    .lut1_cfg(lut1_cfg_rx),
    .lut2_cfg(lut2_cfg_rx),
    .jump_target1(jump_target1_rx),
    .jump_target2(jump_target2_rx),
    .default_advance(default_advance_rx),
    .state(state_rx),
    .action_sel(action_sel_rx),
    .next_state(next_state_rx)
);
fsm u_fsm_tx (
    .rst(~rst_n),
    .en(tx_execute),
    .uio_in(uio_in),
    .rise_edge(rise),
    .fall_edge(fall),
    .misc(misc_tx),
    .lut1_cfg(lut1_cfg_tx),
    .lut2_cfg(lut2_cfg_tx),
    .jump_target1(jump_target1_tx),
    .jump_target2(jump_target2_tx),
    .default_advance(default_advance_tx),
    .state(state_tx),
    .action_sel(action_sel_tx),
    .next_state(next_state_tx)
);

// MISC Logic
misc u_misc_rx (
    .clk(clk),
    .rst_n(rst_n),
    .en(rx_execute),
    .action(action_rx),
    .bit_count_inc(bit_count_inc_rx),
    .cfg_bit_cnt_lim(cfg_rx.bit_cnt_lim),
    .cfg_cyc_cnt_lim(cfg_rx.cyc_cnt_lim),
    .cfg_cyc_cnt_preset(cfg_rx.cyc_cnt_preset),
    .cfg_aux0_cnt_lim(cfg_rx.aux0_cnt_lim),
    .cfg_aux1_cnt_lim(cfg_rx.aux1_cnt_lim),
    .ready(rx_capacity_ready),  // Serializer capacity only until RX staging is connected.
    .pattern_match(pattern_match_rx),
    .partner_flag1(flag1_tx),
    .flag1_out(flag1_rx),
    .misc_out(misc_rx)
);
misc u_misc_tx (
    .clk(clk),
    .rst_n(rst_n),
    .en(tx_execute),
    .action(action_tx),
    .bit_count_inc(bit_count_inc_tx),
    .cfg_bit_cnt_lim(cfg_tx.bit_cnt_lim),
    .cfg_cyc_cnt_lim(cfg_tx.cyc_cnt_lim),
    .cfg_cyc_cnt_preset(cfg_tx.cyc_cnt_preset),
    .cfg_aux0_cnt_lim(cfg_tx.aux0_cnt_lim),
    .cfg_aux1_cnt_lim(cfg_tx.aux1_cnt_lim),
    .ready(tx_group_available),
    .pattern_match(pattern_match_rx),
    .partner_flag1(flag1_rx),
    .flag1_out(flag1_tx),
    .misc_out(misc_tx)
);

// RX Serializer
rx_serializer u_rx_serializer (
    .clk(clk),
    .rst_n(rst_n),
    .rx_en(rx_execute),
    .reset_data(rx_action.reset_data),  // clears remaining bits of buffered pad snapshot
    .rx_width(rx_width),
    .uio_in(uio_in),
    .rx_index_map(rx_index_map),
    .rx_in_stream_valid(rx_action.capture),
    .rx_out_stream_ready(rx_out_stream_ready),
    .rx_out_stream(rx_out_stream),
    .rx_in_stream_ready(),
    .rx_out_stream_valid(rx_out_stream_valid),
    .rx_capacity_ready(rx_capacity_ready)
);

// RX pattern matcher observes the same accepted bits as the RX bit counter.
rx_pattern #(.MASK_PRETRIMMED(1'b1)) u_rx_pattern (
    .clk(clk),
    .rst_n(rst_n),
    .rx_bit(rx_out_stream),
    .rx_bit_valid(rx_bit_accepted),
    .pattern(selected_pattern.value),
    .pattern_mask(selected_pattern.mask),
    .pattern_length(selected_pattern.length),
    .pattern_match(pattern_match_rx)
);

// Prefetch the next pattern from the current RX action. Capturing it on
// the action's execution edge keeps the comparator aligned with the old
// registered selector, with no pattern mux on its input path.
always_comb begin
    next_match_sel = rx_match_sel;
    if (rx_execute)
        next_match_sel = rx_action.match_sel;
    case (next_match_sel)
        MATCH_PATTERN1: pattern_fetch = rx_patterns[0];
        MATCH_PATTERN2: pattern_fetch = rx_patterns[1];
        MATCH_PATTERN3: pattern_fetch = rx_patterns[2];
        default: pattern_fetch = '0;
    endcase
end

// Keep the held selection up to date during programming as well. The
// existing startup cycle gives the fetched pattern time to settle.
always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
        rx_match_sel <= MATCH_PATTERN1;
        selected_pattern <= '0;
    end else begin
        rx_match_sel <= next_match_sel;
        selected_pattern <= pattern_fetch;
    end
end

// TX Parallelizer
tx_parallelizer u_tx_parallelizer (
    .clk(clk),
    .rst_n(rst_n),
    .tx_en(tx_execute),
    .reset_data(tx_action.reset_data),  // clears last staged group and preserves last TX output state
    .tx_width(tx_width),
    .tx_in_stream(tx_in_stream),
    .uio_oe(payload_pad_mask),
    .tx_index_map(tx_index_map),
    .tx_in_stream_valid(tx_action.load && tx_in_stream_valid),
    .tx_out_stream_ready(tx_out_stream_ready),
    .uio_out(payload_pad_out),
    .tx_in_stream_ready(tx_parallelizer_ready),
    .tx_out_stream_valid(tx_out_stream_valid),
    .tx_group_available(tx_group_available)
);

tx_clk_gen u_tx_clk_gen (
    .clk(clk),
    .rst_n(rst_n),
    .tx_en(tx_execute),
    .clk_en(tx_clk_en),
    .clk_period(tx_clk_period),
    .clk_idle(tx_clk_idle),
    .clk_pad(tx_clk_pad),
    .clock_cmd(tx_action.clock_cmd),
    .pad_mask(clock_pad_mask),
    .pad_out(clock_pad_out)
);

tx_gpio u_tx_gpio (
    .clk(clk),
    .rst_n(rst_n),
    .tx_en(tx_execute),
    .control_pad_map(tx_control_pad_map),
    .control_pad_en(tx_control_pad_en),
    .control_initial_level(tx_control_initial_level),
    .control_level(tx_action.control_level),
    .pad_mask(gpio_pad_mask),
    .pad_out(gpio_pad_out)
);

assign payload_pad_mask = output_enable_mask & ~(clock_pad_mask | gpio_pad_mask);

always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
        tx_data_mode <= DATA_RELEASE;
    end else if (tx_execute) begin
        tx_data_mode <= tx_action.data_mode;
    end
end

always_comb begin
    payload_drive_out = '0;
    payload_drive_mask = payload_pad_mask;
    case (tx_data_mode)
        DATA_TX: payload_drive_out = payload_pad_out & payload_pad_mask;
        DATA_ZERO: ;
        DATA_ONE: payload_drive_out = payload_pad_mask;
        DATA_RELEASE: payload_drive_mask = '0;
        default: payload_drive_mask = '0;
    endcase
end

assign logical_pad_out = payload_drive_out |
                         (gpio_pad_out & ~clock_pad_mask) | clock_pad_out;

// Apply the electrical drive mode at the pad boundary, after the logical
// output selection. Future clock/control outputs will also feed this stage.
// Open-drain high releases the pad; open-drain low drives zero. The configured
// enable mask remains independent of the effective electrical enable so a
// released pad can still be updated by the TX parallelizer.
assign uio_out = logical_pad_out & ~open_drain_mask;
assign uio_oe = output_enable_mask & (payload_drive_mask | clock_pad_mask | gpio_pad_mask) &
                ~(logical_pad_out & open_drain_mask);

endmodule
