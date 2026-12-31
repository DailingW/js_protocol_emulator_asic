`default_nettype none

// Configuration memory for one RX or TX engine. The LUT definitions are
// available in parallel, with one ordinary read port for host readback.
module fsm_mem import fsm_ctrl_pkg::*; (
    input  logic        rst_n,
    input  logic        run_en,

    // Program or read back a whole word while the engine is stopped.
    // Keep prog_bank, prog_addr and wr_data stable during the write strobe.
    input  logic        prog_en,
    input  logic        wr_en,
    input  logic [1:0]  prog_bank,
    input  logic [4:0]  prog_addr,
    input  logic [MEM_WORD_W-1:0] wr_data,
    output logic [MEM_WORD_W-1:0] prog_rdata,

    // Runtime reads are combinational. The FSM evaluates both LUTs and
    // drives action_sel: 0 = A1, 1 = A2, 2 = default, 3 = no action.
    input  state_t      state_addr,
    input  logic [1:0]  action_sel,
    output lut_table_t  lut_cfgs,
    output logic [4:0]  lut1_idx,
    output logic [4:0]  lut2_idx,
    output state_t      jump_target1,
    output state_t      jump_target2,
    output logic        default_advance,
    output logic [ACTION_W-1:0] action
);
    cfg_word_t state_word;
    logic [4:0] action_addr;
    lut_cfg_t lut_rd_data;
    logic [ACTION_W-1:0] action_rd_data;
    logic prog_access;

    assign prog_access = prog_en && !run_en;
    assign default_advance = state_word.default_advance;
    assign jump_target1 = state_word.jump_target1;
    assign jump_target2 = state_word.jump_target2;
    assign lut1_idx = state_word.lut1_idx;
    assign lut2_idx = state_word.lut2_idx;

    latch_mem_32 #(
        .DATA_WIDTH(MEM_WORD_W),
        .READ_PORTS(1)
    ) u_state_mem (
        .rst_n   (rst_n),
        .prog_en (prog_access && prog_bank == fsm_ctrl_pkg::MEM_STATE_BANK),
        .wr_en   (wr_en),
        .wr_addr (prog_addr),
        .wr_data (wr_data),
        .rd_addr (run_en ? state_addr : prog_addr),
        .rd_data (state_word),
        .all_words ()
    );

    // Evaluate all stored LUTs independently of the state address. The
    // normal read mux is used only for programming readback.
    latch_mem_32 #(
        .DATA_WIDTH(LUT_CFG_W),
        .READ_PORTS(1)
    ) u_lut_mem (
        .rst_n   (rst_n),
        .prog_en (prog_access && prog_bank == fsm_ctrl_pkg::MEM_LUT_BANK),
        .wr_en   (wr_en),
        .wr_addr (prog_addr),
        .wr_data (wr_data[22:0]),
        .rd_addr (prog_addr),
        .rd_data (lut_rd_data),
        .all_words (lut_cfgs)
    );

    // Only the winning action needs to be read from memory.
    always_comb begin
        case (action_sel)
            2'd0: action_addr = state_word.action1_idx;
            2'd1: action_addr = state_word.action2_idx;
            default: action_addr = state_word.action3_idx;
        endcase
    end

    latch_mem_32 #(
        .DATA_WIDTH(ACTION_W),
        .READ_PORTS(1)
    ) u_action_mem (
        .rst_n   (rst_n),
        .prog_en (prog_access && prog_bank == fsm_ctrl_pkg::MEM_ACTION_BANK),
        .wr_en   (wr_en),
        .wr_addr (prog_addr),
        .wr_data (wr_data[22:0]),
        .rd_addr (run_en ? action_addr : prog_addr),
        .rd_data (action_rd_data),
        .all_words ()
    );

    assign action = (run_en && action_sel != 2'd3) ? action_rd_data : '0;

    // Bank 3 is reserved. Shorter config words are zero-extended.
    always_comb begin
        prog_rdata = '0;
        if (prog_access) begin
            case (prog_bank)
                fsm_ctrl_pkg::MEM_STATE_BANK:  prog_rdata = state_word;
                fsm_ctrl_pkg::MEM_LUT_BANK:    prog_rdata = {13'b0, lut_rd_data};
                fsm_ctrl_pkg::MEM_ACTION_BANK: prog_rdata = {13'b0, action_rd_data};
                default:     prog_rdata = '0;
            endcase
        end
    end
endmodule

`default_nettype wire
