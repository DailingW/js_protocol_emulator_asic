module fsm import fsm_ctrl_pkg::*, fsm_misc_pkg::*; (
    input logic rst,
    input logic en,

    input logic [7:0] uio_in,               // input pads
    input logic [7:0] rise_edge,
    input logic [7:0] fall_edge,
    input misc_t misc,
    // All LUT definitions are available directly from the latch memory.
    // The state selects two of their continuously evaluated results.
    input lut_table_t lut_cfgs,
    input logic [4:0] lut1_idx,
    input logic [4:0] lut2_idx,
    input state_t jump_target1,
    input state_t jump_target2,
    input logic default_advance,
    input state_t state,

    // Select the action to read from fsm_mem. 3 disables the action.
    output logic [1:0] action_sel,
    output state_t next_state
);

logic [31:0] signals;
assign signals = {misc, fall_edge, rise_edge, uio_in};

logic [31:0] lut_results;

// The input selection and truth-table lookup can settle independently
// of the state memory. Select two single-bit results after state fetch.
for (genvar i = 0; i < 32; i++) begin : gen_lut_eval
    lut_cfg_t cfg;
    logic [2:0] input_idx;
    logic [7:0] truth;
    assign cfg = lut_cfgs[i];
    assign input_idx = {signals[cfg[22:18]], signals[cfg[17:13]],
                        signals[cfg[12:8]]};
    assign truth = cfg[7:0];
    assign lut_results[i] = truth[input_idx];
end

always_comb begin
    action_sel = 2'd3;
    next_state = state;
    if (en && !rst) begin
        if (lut_results[lut1_idx]) begin
            action_sel = 2'd0;
            next_state = jump_target1;
        end else if (lut_results[lut2_idx]) begin
            action_sel = 2'd1;
            next_state = jump_target2;
        end else begin
            action_sel = 2'd2;
            if (default_advance) begin
                next_state = state + 1'b1;
            end
        end
    end
end

endmodule
