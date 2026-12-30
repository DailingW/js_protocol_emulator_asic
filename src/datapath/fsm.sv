module fsm import fsm_ctrl_pkg::*, fsm_misc_pkg::*; (
    input logic rst,
    input logic en,

    input logic [7:0] uio_in,               // input pads
    input logic [7:0] rise_edge,
    input logic [7:0] fall_edge,
    input misc_t misc,
    // LUT configs are {input2 selector, input1 selector, input0 selector,
    // truth table}. Selectors address the live 32-bit decision bus.
    input lut_cfg_t lut1_cfg,
    input lut_cfg_t lut2_cfg,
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

logic [2:0] lut1_idx, lut2_idx;
logic [7:0] lut1_truth, lut2_truth;

assign lut1_idx = {signals[lut1_cfg[22:18]],
                   signals[lut1_cfg[17:13]],
                   signals[lut1_cfg[12:8]]};
assign lut2_idx = {signals[lut2_cfg[22:18]],
                   signals[lut2_cfg[17:13]],
                   signals[lut2_cfg[12:8]]};

assign lut1_truth = lut1_cfg[7:0];
assign lut2_truth = lut2_cfg[7:0];

always_comb begin
    action_sel = 2'd3;
    next_state = state;
    if (en && !rst) begin
        if (lut1_truth[lut1_idx]) begin
            action_sel = 2'd0;
            next_state = jump_target1;
        end else if (lut2_truth[lut2_idx]) begin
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
