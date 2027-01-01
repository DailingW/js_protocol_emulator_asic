`default_nettype none

// Configuration memory for one RX or TX engine. The state and action
// tables each have one read port, and the LUT table has two.
module fsm_mem import fsm_ctrl_pkg::*; (
    input  logic        clk,
    input  logic        rst_n,

    // Program or read back a whole word while the engine is stopped.
    // Keep prog_bank, prog_addr and wr_data stable during the write strobe.
    input  logic        prog_en,
    input  logic        wr_en,
    input  logic [1:0]  prog_bank,
    input  logic [4:0]  prog_addr,
    input  logic [MEM_WORD_W-1:0] wr_data,
    output logic [MEM_WORD_W-1:0] prog_rdata,

    // Fetch the successor's state and LUTs while the current instruction
    // selects its action. The FSM supplies the held state during startup.
    input  state_t      fetch_addr,
    // 0 = A1, 1 = A2, 2 = default, 3 = no action.
    input  logic [1:0]  action_sel,
    output lut_cfg_t    lut1_cfg,
    output lut_cfg_t    lut2_cfg,
    output state_t      jump_target1,
    output state_t      jump_target2,
    output logic        default_advance,
    output logic [ACTION_W-1:0] action
);
    cfg_word_t state_word;
    cfg_word_t current_word;
    logic [4:0] action_addr;
    logic [1:0][4:0] lut_rd_addr;
    logic [1:0][LUT_CFG_W-1:0] lut_rd_data;
    logic [ACTION_W-1:0] action_rd_data;

    assign default_advance = current_word.default_advance;
    assign jump_target1 = current_word.jump_target1;
    assign jump_target2 = current_word.jump_target2;

    latch_mem_32 #(
        .DATA_WIDTH(MEM_WORD_W),
        .READ_PORTS(1)
    ) u_state_mem (
        .rst_n   (rst_n),
        .prog_en (prog_en && prog_bank == fsm_ctrl_pkg::MEM_STATE_BANK),
        .wr_en   (wr_en),
        .wr_addr (prog_addr),
        .wr_data (wr_data),
        .rd_addr (prog_en ? prog_addr : fetch_addr),
        .rd_data (state_word)
    );

    // Both LUT definitions can be fetched at the same time. Reuse port 0
    // for programming readback, which only takes place while stopped.
    assign lut_rd_addr[0] = prog_en ? prog_addr : state_word.lut1_idx;
    assign lut_rd_addr[1] = state_word.lut2_idx;

    latch_mem_32 #(
        .DATA_WIDTH(LUT_CFG_W),
        .READ_PORTS(2)
    ) u_lut_mem (
        .rst_n   (rst_n),
        .prog_en (prog_en && prog_bank == fsm_ctrl_pkg::MEM_LUT_BANK),
        .wr_en   (wr_en),
        .wr_addr (prog_addr),
        .wr_data (wr_data[22:0]),
        .rd_addr (lut_rd_addr),
        .rd_data (lut_rd_data)
    );

    // Register the successor and its LUT definitions on the same edge
    // that executes the current action. During programming these registers
    // may hold readback data, so fsm_main waits one cycle after enabling
    // an engine to load the current instruction before executing it.
    always_ff @(posedge clk) begin
        current_word <= state_word;
        lut1_cfg <= lut_rd_data[0];
        lut2_cfg <= lut_rd_data[1];
    end

    // Only the winning action needs to be read from memory.
    always_comb begin
        case (action_sel)
            2'd0: action_addr = current_word.action1_idx;
            2'd1: action_addr = current_word.action2_idx;
            default: action_addr = current_word.action3_idx;
        endcase
    end

    latch_mem_32 #(
        .DATA_WIDTH(ACTION_W),
        .READ_PORTS(1)
    ) u_action_mem (
        .rst_n   (rst_n),
        .prog_en (prog_en && prog_bank == fsm_ctrl_pkg::MEM_ACTION_BANK),
        .wr_en   (wr_en),
        .wr_addr (prog_addr),
        .wr_data (wr_data[22:0]),
        .rd_addr (prog_en ? prog_addr : action_addr),
        .rd_data (action_rd_data)
    );

    assign action = (prog_en || action_sel == 2'd3) ? '0 : action_rd_data;

    // Bank 3 is reserved. Shorter config words are zero-extended.
    always_comb begin
        prog_rdata = '0;
        if (prog_en) begin
            case (prog_bank)
                fsm_ctrl_pkg::MEM_STATE_BANK:  prog_rdata = state_word;
                fsm_ctrl_pkg::MEM_LUT_BANK:    prog_rdata = {13'b0, lut_rd_data[0]};
                fsm_ctrl_pkg::MEM_ACTION_BANK: prog_rdata = {13'b0, action_rd_data};
                default:     prog_rdata = '0;
            endcase
        end
    end
endmodule

`default_nettype wire
