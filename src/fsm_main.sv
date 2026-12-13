module fsm_main import fsm_ctrl_pkg::*, fsm_misc_pkg::*; (
    input logic clk,
    input logic rx_en,
    input logic tx_en,
    input logic rst_n,

    input logic [7:0] uio_in,               // input pads

    // Parallel setup write from the SPI controller, synchronous to clk.
    // Present all values with cfg_we high while both FSMs are disabled.
    input logic cfg_we,
    input fsm_csr_t cfg_rx,
    input fsm_csr_t cfg_tx,
    input logic [7:0] cfg_uio_oe,

    output logic [5:0] state_rx,              // 64 states
    output logic [5:0] state_tx,              // 64 states

    // Single-port state memory; addresses select one of 64 128-bit words.
    // Keep this interface explicit until the FSM fetch/loader logic is added.
    input logic state_mem_rx_en,
    input logic state_mem_rx_we,
    input logic [5:0] state_mem_rx_addr,
    input logic [127:0] state_mem_rx_wdata,
    input logic [127:0] state_mem_rx_wmask,    // 1 = write this bit
    output wire [127:0] state_word_rx,        // clocked SRAM read output
    output wire state_word_rx_valid,

    input logic state_mem_tx_en,
    input logic state_mem_tx_we,
    input logic [5:0] state_mem_tx_addr,
    input logic [127:0] state_mem_tx_wdata,
    input logic [127:0] state_mem_tx_wmask,    // 1 = write this bit
    output wire [127:0] state_word_tx,        // clocked SRAM read output
    output wire state_word_tx_valid,

    // Output async fifo rx for rx out stream to push to
    // Input async fifo tx for tx in stream to pull from
    // Stream endpoints for the future FIFO interface.
    output logic rx_out_stream, rx_out_stream_valid, 
    input logic rx_out_stream_ready,
    input logic tx_in_stream, tx_in_stream_valid,
    output logic tx_in_stream_ready
);

// SRAM memory
// - State memory for the FSM 2x 64x64 per FSM, 4 total (RX and TX FSM)

// Each fsm_main owns two 64x64 macros. A read completes after the accepting
// rising edge with state_word_valid high; writes/idle hold state_word.
// Reset blocks accesses without clearing SRAM. Program words before use.
// The future fetch controller must account for the synchronous read latency.
sram_logic u_state_mem_rx (
    .clk(clk),
    .rst_n(rst_n),
    .en(state_mem_rx_en),
    .we(state_mem_rx_we),
    .word_addr(state_mem_rx_addr),
    .wdata(state_mem_rx_wdata),
    .wmask(state_mem_rx_wmask),
    .rdata(state_word_rx),
    .rvalid(state_word_rx_valid)
);

sram_logic u_state_mem_tx (
    .clk(clk),
    .rst_n(rst_n),
    .en(state_mem_tx_en),
    .we(state_mem_tx_we),
    .word_addr(state_mem_tx_addr),
    .wdata(state_mem_tx_wdata),
    .wmask(state_mem_tx_wmask),
    .rdata(state_word_tx),
    .rvalid(state_word_tx_valid)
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

// Flip Flop CSRs (?)
// - Bit order map 8x 3b per FSM, 48b total
// - Counter 4x 16b per FSM, 128b total
// - Counter limit 4x 16b per FSM, 128b total
// - (optional) Counter alternate limits 4x 16b per counter limit, 256b total
// - RX pattern match register 32b per FSM, 64b total
// - State counter 6b per FSM, 12b total
// - Flags, 2b per FSM, 4b total
// - Datapath width, 3b per FSM, 6b total
// - TX pad output-enable mask, 8b

logic [2:0] rx_width, tx_width;
logic [7:0][2:0] bit_order_map_rx, bit_order_map_tx;
wire [2:0] rx_index_map [7:0], tx_index_map [7:0];
logic [7:0] uio_oe;
logic [31:0] pattern_word_rx, pattern_word_tx;
logic csr_write;

// The same qualified strobe loads the registers owned by both misc instances.
assign csr_write = cfg_we && !rx_en && !tx_en;

always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
        rx_width <= '0;
        tx_width <= '0;
        bit_order_map_rx <= '0;
        bit_order_map_tx <= '0;
        uio_oe <= '0;
        pattern_word_rx <= '0;
        pattern_word_tx <= '0;
        state_rx <= '0;
        state_tx <= '0;
    end else if (csr_write) begin
        rx_width <= cfg_rx.width;
        tx_width <= cfg_tx.width;
        bit_order_map_rx <= cfg_rx.bit_order_map;
        bit_order_map_tx <= cfg_tx.bit_order_map;
        uio_oe <= cfg_uio_oe;
        pattern_word_rx <= cfg_rx.pattern;
        pattern_word_tx <= cfg_tx.pattern;
        state_rx <= cfg_rx.state_cnt;
        state_tx <= cfg_tx.state_cnt;
    end
end

for (genvar lane = 0; lane < 8; lane++) begin : gen_index_map
    assign rx_index_map[lane] = bit_order_map_rx[lane];
    assign tx_index_map[lane] = bit_order_map_tx[lane];
end

logic [ACTION_W-1:0] action_rx, action_tx;
rx_action_t rx_action;
tx_action_t tx_action;
misc_t misc_rx, misc_tx;
logic flag1_rx, flag1_tx;
logic pattern_match_rx;  // Live result from the future RX matcher, shared by both FSMs.
logic [3:0] bit_count_inc_rx, bit_count_inc_tx;
logic rx_in_stream_ready;
logic tx_parallelizer_ready, tx_out_stream_ready, tx_out_stream_valid;
logic [7:0] uio_out;

assign rx_action = rx_action_t'(action_rx);
assign tx_action = tx_action_t'(action_tx);

assign bit_count_inc_rx = (rx_out_stream_valid && rx_out_stream_ready) ? 4'd1 : 4'd0;
assign tx_out_stream_ready = tx_action.advance;
assign bit_count_inc_tx = (tx_en && tx_out_stream_valid && tx_out_stream_ready)
                        ? ({1'b0, tx_width} + 4'd1) : 4'd0;

// Qualify both sides of the TX FIFO handshake with the same load request.
assign tx_in_stream_ready = tx_action.load && tx_parallelizer_ready;

// FSM Logic
fsm u_fsm_rx (
    .clk(clk),
    .rst(~rst_n),
    .en(rx_en),
    .uio_in(uio_in),
    .rise_edge(rise),
    .fall_edge(fall),
    .action(action_rx),
    .cfg(state_word_rx),
    .misc(misc_rx)
);
fsm u_fsm_tx (
    .clk(clk),
    .rst(~rst_n),
    .en(tx_en),
    .uio_in(uio_in),
    .rise_edge(rise),
    .fall_edge(fall),
    .action(action_tx),
    .cfg(state_word_tx),
    .misc(misc_tx)
);

// MISC Logic
misc u_misc_rx (
    .clk(clk),
    .rst_n(rst_n),
    .en(rx_en),
    .action(action_rx),
    .bit_count_inc(bit_count_inc_rx),
    .cfg_we(csr_write),
    .cfg_bit_cnt_lim(cfg_rx.bit_cnt_lim),
    .cfg_cyc_cnt_lim(cfg_rx.cyc_cnt_lim),
    .cfg_aux0_cnt_lim(cfg_rx.aux0_cnt_lim),
    .cfg_aux1_cnt_lim(cfg_rx.aux1_cnt_lim),
    .cfg_bit_cnt(cfg_rx.bit_cnt),
    .cfg_cyc_cnt(cfg_rx.cyc_cnt),
    .cfg_aux0_cnt(cfg_rx.aux0_cnt),
    .cfg_aux1_cnt(cfg_rx.aux1_cnt),
    .cfg_flag0(cfg_rx.flag0),
    .cfg_flag1(cfg_rx.flag1),
    .ready(rx_in_stream_ready),  // Serializer capacity only until RX staging is connected.
    .pattern_match(pattern_match_rx),
    .partner_flag1(flag1_tx),
    .flag1_out(flag1_rx),
    .misc_out(misc_rx)
);
misc u_misc_tx (
    .clk(clk),
    .rst_n(rst_n),
    .en(tx_en),
    .action(action_tx),
    .bit_count_inc(bit_count_inc_tx),
    .cfg_we(csr_write),
    .cfg_bit_cnt_lim(cfg_tx.bit_cnt_lim),
    .cfg_cyc_cnt_lim(cfg_tx.cyc_cnt_lim),
    .cfg_aux0_cnt_lim(cfg_tx.aux0_cnt_lim),
    .cfg_aux1_cnt_lim(cfg_tx.aux1_cnt_lim),
    .cfg_bit_cnt(cfg_tx.bit_cnt),
    .cfg_cyc_cnt(cfg_tx.cyc_cnt),
    .cfg_aux0_cnt(cfg_tx.aux0_cnt),
    .cfg_aux1_cnt(cfg_tx.aux1_cnt),
    .cfg_flag0(cfg_tx.flag0),
    .cfg_flag1(cfg_tx.flag1),
    .ready(tx_out_stream_valid),
    .pattern_match(pattern_match_rx),
    .partner_flag1(flag1_rx),
    .flag1_out(flag1_tx),
    .misc_out(misc_tx)
);

// RX Serializer
rx_serializer u_rx_serializer (
    .clk(clk),
    .rst_n(rst_n),
    .rx_en(rx_en),
    .rx_width(rx_width),
    .uio_in(uio_in),
    .rx_index_map(rx_index_map),
    .rx_in_stream_valid(rx_action.capture),
    .rx_out_stream_ready(rx_out_stream_ready),
    .rx_out_stream(rx_out_stream),
    .rx_in_stream_ready(rx_in_stream_ready),
    .rx_out_stream_valid(rx_out_stream_valid)
);

// TX Parallelizer
tx_parallelizer u_tx_parallelizer (
    .clk(clk),
    .rst_n(rst_n),
    .tx_en(tx_en),
    .tx_width(tx_width),
    .tx_in_stream(tx_in_stream),
    .uio_oe(uio_oe),
    .tx_index_map(tx_index_map),
    .tx_in_stream_valid(tx_action.load && tx_in_stream_valid),
    .tx_out_stream_ready(tx_out_stream_ready),
    .uio_out(uio_out),
    .tx_in_stream_ready(tx_parallelizer_ready),
    .tx_out_stream_valid(tx_out_stream_valid)
);

endmodule
