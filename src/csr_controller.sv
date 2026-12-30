module csr_controller import fsm_ctrl_pkg::*; (
    input logic clk,
    input logic rst_n,

    // Byte-addressed core register interface, synchronous to clk.
    // An ordered command queue (SPI or future JTAG) supplies requests.
    input logic req_valid,
    output logic req_ready,
    input logic req_write,
    input logic [6:0] req_addr,
    input logic [7:0] req_wdata,
    // One response per read; held until the requester accepts it.
    output logic rsp_valid,
    input logic rsp_ready,
    output logic [7:0] rsp_rdata,

    output logic rx_en, tx_en,
    output rx_fsm_csr_t cfg_rx,
    output tx_fsm_csr_t cfg_tx,
    output logic [7:0] cfg_uio_oe,

    input state_t state_rx, state_tx,

    // Shared programming bus. Only the selected stopped engine is enabled.
    output logic mem_rx_prog_en,
    output logic mem_tx_prog_en,
    output logic mem_wr_en,
    output logic [1:0] mem_bank,
    output logic [4:0] mem_addr,
    output logic [MEM_WORD_W-1:0] mem_wdata,
    input logic [MEM_WORD_W-1:0] mem_rx_rdata,
    input logic [MEM_WORD_W-1:0] mem_tx_rdata
);

/*
Static flip flop CSRs (per fsm_main, 1 RX + 1 TX FSM)
Initialization: reset to zero, write only needed values while both FSMs are disabled.
  - Bit order map, 8x 3b per FSM, 48b total (data lane to physical pad)
  - RX/TX datapath width, 3b per FSM, 6b total (number of data lanes minus one)
  - Counter limits, 4x 16b per FSM, 128b total
  - Cycle counter preset, 16b per FSM, 32b total (CYCLE_LOAD_PRESET)
  - Three RX patterns, masks and lengths, 3x (32b + 32b + 6b) = 210b
  - TX clock pad index and enable, 3b + 1b; period and idle level, 16b + 1b = 21b total
  - TX control pad map, 4x 3b; enables and initial levels, 4b + 4b = 20b total
  - TX data pad output-enable mask, 8b
  - Physical pad open-drain enable mask, 8b (e.g. I2C)
  Total: cfg_rx (317b) + cfg_tx (156b) + cfg_uio_oe (8b) = 481b

Dynamic counters, flags and state counters (142b) reside in fsm_main and its
misc instances. They reset to zero and update through FSM actions.
Static configuration feeds fsm_main directly; enabling an FSM starts execution.

Additional initialization CSRs (planned):
  - (optional) Alternate counter limits, 4x 16b per FSM, 128b per additional bank
  - (optional) Manual control-pad override enable/value, 2b (initialize override disabled)

Controller registers: RX/TX run enables, 2b (initialize disabled).
Latch memory programming and runtime status are accessed through the same address map.
SPI transport status (FIFO levels, overflow/underrun) belongs to the SPI frontend.
*/

// Memory selector and byte staging window (0x60..0x66).
// The selector is {RX/TX, bank[1:0], row[4:0]}. Writes to 0x61..0x65
// fill the staging buffer; bit 0 of 0x66 commits a complete word.
logic [7:0] mem_select;
logic [39:0] mem_staging;
logic [4:0] mem_byte_valid;
logic mem_byte_access, mem_selected_running, mem_bank_valid, mem_word_complete;
logic [2:0] mem_byte_offset;
logic mem_write_active, mem_write_hold, mem_read_pending;
logic [2:0] mem_read_offset;
logic mem_access_active;
logic [39:0] selected_word;

logic core_error;
logic request_accepted;
logic [7:0] core_rdata;
logic core_readable;

// Block subsequent queued commands while the latch write strobe is open,
// for a full hold cycle after it closes, or while a read is outstanding.
assign req_ready = rst_n && !mem_write_active && !mem_write_hold &&
                   !mem_read_pending && !rsp_valid;
assign request_accepted = req_valid && req_ready;
assign mem_byte_access = (req_addr >= 7'h61) && (req_addr <= 7'h65);
assign mem_byte_offset = 3'(req_addr - 7'h61);
assign mem_selected_running = mem_select[7] ? tx_en : rx_en;
assign mem_bank_valid = (mem_select[6:5] != 2'd3);
assign mem_word_complete = (mem_select[6:5] == MEM_STATE_BANK)
                         ? (&mem_byte_valid) : (&mem_byte_valid[2:0]);

assign mem_access_active = rst_n && (mem_write_active || mem_write_hold || mem_read_pending);
assign mem_rx_prog_en = mem_access_active && !mem_select[7] && !rx_en;
assign mem_tx_prog_en = mem_access_active && mem_select[7] && !tx_en;
// A registered strobe avoids decode glitches on the latch gate. The bank,
// address and staging data stay unchanged throughout the busy interval.
assign mem_wr_en = mem_write_active;
assign mem_bank = mem_select[6:5];
assign mem_addr = mem_select[4:0];
assign mem_wdata = mem_staging[MEM_WORD_W-1:0];
assign selected_word = {4'b0, (mem_select[7] ? mem_tx_rdata : mem_rx_rdata)};

// Static CSR read mux. Memory-window reads are captured one core clock
// after the programming read address has been selected.
always_comb begin
    core_rdata = '0;
    core_readable = 1'b1;
    case (req_addr)
        7'h00: core_rdata = {6'b0, tx_en, rx_en};
        7'h02: core_rdata = cfg_uio_oe;

        // RX setup (bit order mapping, width, and counter limits)
        7'h08: core_rdata = cfg_rx.bit_order_map[7:0];
        7'h09: core_rdata = cfg_rx.bit_order_map[15:8];
        7'h0A: core_rdata = cfg_rx.bit_order_map[23:16];

        7'h0B: core_rdata = {5'b0, cfg_rx.width};

        7'h15: core_rdata = cfg_rx.bit_cnt_lim[7:0];
        7'h16: core_rdata = cfg_rx.bit_cnt_lim[15:8];

        7'h17: core_rdata = cfg_rx.cyc_cnt_lim[7:0];
        7'h18: core_rdata = cfg_rx.cyc_cnt_lim[15:8];

        7'h19: core_rdata = cfg_rx.aux0_cnt_lim[7:0];
        7'h1A: core_rdata = cfg_rx.aux0_cnt_lim[15:8];

        7'h1B: core_rdata = cfg_rx.aux1_cnt_lim[7:0];
        7'h1C: core_rdata = cfg_rx.aux1_cnt_lim[15:8];

        7'h1D: core_rdata = cfg_rx.cyc_cnt_preset[7:0];
        7'h1E: core_rdata = cfg_rx.cyc_cnt_preset[15:8];

        // RX patterns
        7'h1F: core_rdata = cfg_rx.patterns[0].value[7:0];
        7'h20: core_rdata = cfg_rx.patterns[0].value[15:8];
        7'h21: core_rdata = cfg_rx.patterns[0].value[23:16];
        7'h22: core_rdata = cfg_rx.patterns[0].value[31:24];

        7'h23: core_rdata = cfg_rx.patterns[0].mask[7:0];
        7'h24: core_rdata = cfg_rx.patterns[0].mask[15:8];
        7'h25: core_rdata = cfg_rx.patterns[0].mask[23:16];
        7'h26: core_rdata = cfg_rx.patterns[0].mask[31:24];

        7'h27: core_rdata = {2'b0, cfg_rx.patterns[0].length};

        7'h28: core_rdata = cfg_rx.patterns[1].value[7:0];
        7'h29: core_rdata = cfg_rx.patterns[1].value[15:8];
        7'h2A: core_rdata = cfg_rx.patterns[1].value[23:16];
        7'h2B: core_rdata = cfg_rx.patterns[1].value[31:24];

        7'h2C: core_rdata = cfg_rx.patterns[1].mask[7:0];
        7'h2D: core_rdata = cfg_rx.patterns[1].mask[15:8];
        7'h2E: core_rdata = cfg_rx.patterns[1].mask[23:16];
        7'h2F: core_rdata = cfg_rx.patterns[1].mask[31:24];

        7'h30: core_rdata = {2'b0, cfg_rx.patterns[1].length};

        7'h31: core_rdata = cfg_rx.patterns[2].value[7:0];
        7'h32: core_rdata = cfg_rx.patterns[2].value[15:8];
        7'h33: core_rdata = cfg_rx.patterns[2].value[23:16];
        7'h34: core_rdata = cfg_rx.patterns[2].value[31:24];

        7'h35: core_rdata = cfg_rx.patterns[2].mask[7:0];
        7'h36: core_rdata = cfg_rx.patterns[2].mask[15:8];
        7'h37: core_rdata = cfg_rx.patterns[2].mask[23:16];
        7'h38: core_rdata = cfg_rx.patterns[2].mask[31:24];

        7'h39: core_rdata = {2'b0, cfg_rx.patterns[2].length};

        // TX setup (bit order mapping, width, and counter limits)
        7'h40: core_rdata = cfg_tx.bit_order_map[7:0];
        7'h41: core_rdata = cfg_tx.bit_order_map[15:8];
        7'h42: core_rdata = cfg_tx.bit_order_map[23:16];

        7'h43: core_rdata = {5'b0, cfg_tx.width};

        7'h4D: core_rdata = cfg_tx.bit_cnt_lim[7:0];
        7'h4E: core_rdata = cfg_tx.bit_cnt_lim[15:8];

        7'h4F: core_rdata = cfg_tx.cyc_cnt_lim[7:0];
        7'h50: core_rdata = cfg_tx.cyc_cnt_lim[15:8];

        7'h51: core_rdata = cfg_tx.aux0_cnt_lim[7:0];
        7'h52: core_rdata = cfg_tx.aux0_cnt_lim[15:8];

        7'h53: core_rdata = cfg_tx.aux1_cnt_lim[7:0];
        7'h54: core_rdata = cfg_tx.aux1_cnt_lim[15:8];

        7'h55: core_rdata = cfg_tx.cyc_cnt_preset[7:0];
        7'h56: core_rdata = cfg_tx.cyc_cnt_preset[15:8];

        // TX clock, control GPIO, and electrical setup
        7'h57: core_rdata = cfg_tx.clk_period[7:0];
        7'h58: core_rdata = cfg_tx.clk_period[15:8];

        7'h59: core_rdata = {3'b0, cfg_tx.clk_idle, cfg_tx.clk_en, cfg_tx.clk_pad};

        7'h5A: core_rdata = cfg_tx.control_pad_map[7:0];
        7'h5B: core_rdata = {4'b0, cfg_tx.control_pad_map[11:8]};

        7'h5C: core_rdata = {cfg_tx.control_initial_level, cfg_tx.control_pad_en};

        7'h5D: core_rdata = cfg_tx.open_drain_mask;

        7'h60: core_rdata = mem_select;
        7'h72: core_rdata = {4'b0, core_error, tx_en, rx_en, 1'b0};
        7'h73: core_rdata = {3'b0, state_rx};
        7'h74: core_rdata = {3'b0, state_tx};
        default: core_readable = 1'b0;
    endcase
end

// Static setup CSRs remain writable only while both FSMs are stopped.
// Configuration-memory programming is allowed for either stopped engine.
always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
        cfg_rx <= '0;
        cfg_tx <= '0;
        cfg_uio_oe <= '0;
        rx_en <= 1'b0;
        tx_en <= 1'b0;
        mem_select <= '0;
        mem_staging <= '0;
        mem_byte_valid <= '0;
        mem_write_active <= 1'b0;
        mem_write_hold <= 1'b0;
        core_error <= 1'b0;
        mem_read_pending <= 1'b0;
        mem_read_offset <= '0;
        rsp_valid <= 1'b0;
        rsp_rdata <= '0;
    end else begin
        if (rsp_valid && rsp_ready)
            rsp_valid <= 1'b0;

        // The strobe opens for one full core cycle. Keep the programming
        // inputs unchanged for another cycle after the strobe closes.
        mem_write_active <= 1'b0;
        mem_write_hold <= mem_write_active;

        if (mem_read_pending) begin
            rsp_rdata <= selected_word[8*mem_read_offset +: 8];
            rsp_valid <= 1'b1;
            mem_read_pending <= 1'b0;
        end

        if (request_accepted) begin
            if (req_write) begin
                if (req_addr == 7'h00) begin
                    {tx_en, rx_en} <= req_wdata[1:0];
                end else if (req_addr == 7'h60) begin
                    mem_select <= req_wdata;
                    mem_staging <= '0;
                    mem_byte_valid <= '0;
                    if (req_wdata[6:5] == 2'd3)
                        core_error <= 1'b1;
                end else if (mem_byte_access) begin
                    if (mem_selected_running || !mem_bank_valid) begin
                        core_error <= 1'b1;
                    end else begin
                        mem_staging[8*mem_byte_offset +: 8] <= req_wdata;
                        mem_byte_valid[mem_byte_offset] <= 1'b1;
                    end
                end else if (req_addr == 7'h66) begin
                    if (req_wdata[0]) begin
                        if (mem_selected_running || !mem_bank_valid || !mem_word_complete) begin
                            core_error <= 1'b1;
                        end else begin
                            mem_write_active <= 1'b1;
                            mem_byte_valid <= '0;
                        end
                    end
                end else if (rx_en || tx_en) begin
                    core_error <= 1'b1;
                end else begin
                    case (req_addr)
                        7'h02: cfg_uio_oe <= req_wdata;

                        // RX setup (bit order mapping, width, and counter limits)
                        7'h08: cfg_rx.bit_order_map[7:0] <= req_wdata;
                        7'h09: cfg_rx.bit_order_map[15:8] <= req_wdata;
                        7'h0A: cfg_rx.bit_order_map[23:16] <= req_wdata;

                        7'h0B: cfg_rx.width <= req_wdata[2:0];

                        7'h15: cfg_rx.bit_cnt_lim[7:0] <= req_wdata;
                        7'h16: cfg_rx.bit_cnt_lim[15:8] <= req_wdata;

                        7'h17: cfg_rx.cyc_cnt_lim[7:0] <= req_wdata;
                        7'h18: cfg_rx.cyc_cnt_lim[15:8] <= req_wdata;

                        7'h19: cfg_rx.aux0_cnt_lim[7:0] <= req_wdata;
                        7'h1A: cfg_rx.aux0_cnt_lim[15:8] <= req_wdata;

                        7'h1B: cfg_rx.aux1_cnt_lim[7:0] <= req_wdata;
                        7'h1C: cfg_rx.aux1_cnt_lim[15:8] <= req_wdata;

                        7'h1D: cfg_rx.cyc_cnt_preset[7:0] <= req_wdata;
                        7'h1E: cfg_rx.cyc_cnt_preset[15:8] <= req_wdata;

                        // RX patterns
                        7'h1F: cfg_rx.patterns[0].value[7:0] <= req_wdata;
                        7'h20: cfg_rx.patterns[0].value[15:8] <= req_wdata;
                        7'h21: cfg_rx.patterns[0].value[23:16] <= req_wdata;
                        7'h22: cfg_rx.patterns[0].value[31:24] <= req_wdata;

                        7'h23: cfg_rx.patterns[0].mask[7:0] <= req_wdata;
                        7'h24: cfg_rx.patterns[0].mask[15:8] <= req_wdata;
                        7'h25: cfg_rx.patterns[0].mask[23:16] <= req_wdata;
                        7'h26: cfg_rx.patterns[0].mask[31:24] <= req_wdata;

                        7'h27: cfg_rx.patterns[0].length <= req_wdata[5:0];

                        7'h28: cfg_rx.patterns[1].value[7:0] <= req_wdata;
                        7'h29: cfg_rx.patterns[1].value[15:8] <= req_wdata;
                        7'h2A: cfg_rx.patterns[1].value[23:16] <= req_wdata;
                        7'h2B: cfg_rx.patterns[1].value[31:24] <= req_wdata;

                        7'h2C: cfg_rx.patterns[1].mask[7:0] <= req_wdata;
                        7'h2D: cfg_rx.patterns[1].mask[15:8] <= req_wdata;
                        7'h2E: cfg_rx.patterns[1].mask[23:16] <= req_wdata;
                        7'h2F: cfg_rx.patterns[1].mask[31:24] <= req_wdata;

                        7'h30: cfg_rx.patterns[1].length <= req_wdata[5:0];

                        7'h31: cfg_rx.patterns[2].value[7:0] <= req_wdata;
                        7'h32: cfg_rx.patterns[2].value[15:8] <= req_wdata;
                        7'h33: cfg_rx.patterns[2].value[23:16] <= req_wdata;
                        7'h34: cfg_rx.patterns[2].value[31:24] <= req_wdata;

                        7'h35: cfg_rx.patterns[2].mask[7:0] <= req_wdata;
                        7'h36: cfg_rx.patterns[2].mask[15:8] <= req_wdata;
                        7'h37: cfg_rx.patterns[2].mask[23:16] <= req_wdata;
                        7'h38: cfg_rx.patterns[2].mask[31:24] <= req_wdata;

                        7'h39: cfg_rx.patterns[2].length <= req_wdata[5:0];

                        // TX setup (bit order mapping, width, and counter limits)
                        7'h40: cfg_tx.bit_order_map[7:0] <= req_wdata;
                        7'h41: cfg_tx.bit_order_map[15:8] <= req_wdata;
                        7'h42: cfg_tx.bit_order_map[23:16] <= req_wdata;

                        7'h43: cfg_tx.width <= req_wdata[2:0];

                        7'h4D: cfg_tx.bit_cnt_lim[7:0] <= req_wdata;
                        7'h4E: cfg_tx.bit_cnt_lim[15:8] <= req_wdata;

                        7'h4F: cfg_tx.cyc_cnt_lim[7:0] <= req_wdata;
                        7'h50: cfg_tx.cyc_cnt_lim[15:8] <= req_wdata;

                        7'h51: cfg_tx.aux0_cnt_lim[7:0] <= req_wdata;
                        7'h52: cfg_tx.aux0_cnt_lim[15:8] <= req_wdata;

                        7'h53: cfg_tx.aux1_cnt_lim[7:0] <= req_wdata;
                        7'h54: cfg_tx.aux1_cnt_lim[15:8] <= req_wdata;

                        7'h55: cfg_tx.cyc_cnt_preset[7:0] <= req_wdata;
                        7'h56: cfg_tx.cyc_cnt_preset[15:8] <= req_wdata;

                        // TX clock, control GPIO, and electrical setup
                        7'h57: cfg_tx.clk_period[7:0] <= req_wdata;
                        7'h58: cfg_tx.clk_period[15:8] <= req_wdata;

                        7'h59: {cfg_tx.clk_idle, cfg_tx.clk_en, cfg_tx.clk_pad} <= req_wdata[4:0];

                        7'h5A: cfg_tx.control_pad_map[7:0] <= req_wdata;
                        7'h5B: cfg_tx.control_pad_map[11:8] <= req_wdata[3:0];

                        7'h5C: {cfg_tx.control_initial_level, cfg_tx.control_pad_en} <= req_wdata;

                        7'h5D: cfg_tx.open_drain_mask <= req_wdata;
                        default: core_error <= 1'b1;
                    endcase
                end
            end else if (mem_byte_access && !mem_selected_running && mem_bank_valid) begin
                mem_read_offset <= mem_byte_offset;
                mem_read_pending <= 1'b1;
            end else begin
                rsp_rdata <= core_rdata;
                rsp_valid <= 1'b1;
                if (!core_readable)
                    core_error <= 1'b1;
            end
        end
    end
end

endmodule
