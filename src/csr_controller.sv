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

    // Single-port state memories in fsm_main.
    output logic state_mem_rx_en,
    output logic state_mem_rx_we,
    output logic [5:0] state_mem_rx_addr,
    output logic [127:0] state_mem_rx_wdata,
    output logic [127:0] state_mem_rx_wmask,
    input logic [127:0] state_word_rx,
    input logic state_word_rx_valid,

    output logic state_mem_tx_en,
    output logic state_mem_tx_we,
    output logic [5:0] state_mem_tx_addr,
    output logic [127:0] state_mem_tx_wdata,
    output logic [127:0] state_mem_tx_wmask,
    input logic [127:0] state_word_tx,
    input logic state_word_tx_valid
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

Dynamic counters, flags and state counters (144b) reside in fsm_main and its
misc instances. They reset to zero and update through FSM actions.
Static configuration feeds fsm_main directly; enabling an FSM starts execution.

Additional initialization CSRs (planned):
  - (optional) Alternate counter limits, 4x 16b per FSM, 128b per additional bank
  - (optional) Manual control-pad override enable/value, 2b (initialize override disabled)

Controller registers: RX/TX run enables, 2b (initialize disabled).
SRAM programming and runtime status are accessed through the same address map.
SPI transport status (FIFO levels, overflow/underrun) belongs to the SPI frontend.
*/

// SRAM select and access control signals
logic [6:0] sram_select;    // [6] bank (0 RX, 1 TX), [5:0] state word address
logic sram_byte_access, sram_selected_running, sram_access;
logic [3:0] sram_byte_offset;
// SRAM readback
logic sram_read_pending;
logic [3:0] sram_read_offset;
logic [127:0] selected_word;
logic selected_word_valid;
// Interface
logic core_error;           // Invalid register access or writes
logic request_accepted;       // Indicates if the current request has been accepted by the controller
logic [7:0] core_rdata;       // Read data from the core
logic core_readable;          // Indicates if the current address is readable

assign req_ready = rst_n && !sram_read_pending && !rsp_valid;
assign request_accepted = req_valid && req_ready;

// State SRAM byte window (0x61..0x70). Native per-bit masks allow
// programming one byte at a time without assembling a 128-bit state word.
assign sram_byte_access = (req_addr >= 7'h61) && (req_addr <= 7'h70);
assign sram_byte_offset = 4'(req_addr - 7'h61);
assign sram_selected_running = sram_select[6] ? tx_en : rx_en;
assign sram_access = request_accepted && sram_byte_access && !sram_selected_running;

// FSM main state SRAM memory access control signals
assign state_mem_rx_en = sram_access && !sram_select[6];
assign state_mem_tx_en = sram_access && sram_select[6];

assign state_mem_rx_we = state_mem_rx_en && req_write;
assign state_mem_tx_we = state_mem_tx_en && req_write;

assign state_mem_rx_addr = sram_select[5:0];
assign state_mem_tx_addr = sram_select[5:0];

assign state_mem_rx_wdata = {16{req_wdata}};
assign state_mem_tx_wdata = state_mem_rx_wdata;

assign state_mem_rx_wmask = 128'hFF << {sram_byte_offset, 3'b000};
assign state_mem_tx_wmask = state_mem_rx_wmask;

// The selector is held while a read is outstanding. Wait for the
// selected memory's valid signal before returning the requested byte.
assign selected_word = sram_select[6] ? state_word_tx : state_word_rx;
assign selected_word_valid = sram_select[6] ? state_word_tx_valid : state_word_rx_valid;

// Static CSR read mux. Reserved bits return zero; the SRAM window is
// handled separately because it needs a clocked memory access.
// Non SRAM CSR read is combinational but result is put into rsp_rdata on next clk cycle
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

        7'h60: core_rdata = {1'b0, sram_select};
        7'h72: core_rdata = {4'b0, core_error, tx_en, rx_en, 1'b0};
        7'h73: core_rdata = {2'b0, state_rx};
        7'h74: core_rdata = {2'b0, state_tx};
        default: core_readable = 1'b0;
    endcase
end

// Each accepted write updates its addressed byte. Static CSRs are only
// writable while both FSMs are stopped; a running FSM owns its SRAM port.
// CSR writes and SRAM writes are clocked
always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
        cfg_rx <= '0;
        cfg_tx <= '0;
        cfg_uio_oe <= '0;
        rx_en <= 1'b0;
        tx_en <= 1'b0;
        sram_select <= '0;
        core_error <= 1'b0;
        sram_read_pending <= 1'b0;
        sram_read_offset <= '0;
        rsp_valid <= 1'b0;
        rsp_rdata <= '0;
    end else begin
        if (rsp_valid && rsp_ready)
            rsp_valid <= 1'b0;

        if (sram_read_pending && selected_word_valid) begin
            rsp_rdata <= selected_word[8*sram_read_offset +: 8];
            rsp_valid <= 1'b1;
            sram_read_pending <= 1'b0;
        end

        if (request_accepted) begin
            if (req_write) begin
                if (req_addr == 7'h00) begin
                    {tx_en, rx_en} <= req_wdata[1:0];
                end else if (req_addr == 7'h60) begin
                    sram_select <= req_wdata[6:0];
                end else if (sram_byte_access) begin
                    if (sram_selected_running)
                        core_error <= 1'b1;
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
            end else if (sram_access) begin
                sram_read_offset <= sram_byte_offset;
                sram_read_pending <= 1'b1;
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
