module fsm import fsm_ctrl_pkg::*, fsm_misc_pkg::*; (
    input logic clk,
    input logic rst,
    input logic en,

    input logic [7:0] uio_in,               // input pads
    input logic [7:0] rise_edge,
    input logic [7:0] fall_edge,
    input misc_t misc,
    input cfg_word_t cfg,
    input state_t state,

    output logic [ACTION_W-1:0] action,
    output state_t next_state
);

logic [31:0] signals;
assign signals = {misc, fall_edge, rise_edge, uio_in};

logic [2:0] lut1_idx, lut2_idx;
logic [7:0] lut1_truth, lut2_truth;

assign lut1_idx = {signals[cfg.lut1_addr[2]],
                   signals[cfg.lut1_addr[1]],
                   signals[cfg.lut1_addr[0]]};
assign lut2_idx = {signals[cfg.lut2_addr[2]],
                   signals[cfg.lut2_addr[1]],
                   signals[cfg.lut2_addr[0]]};

// Index plain vectors because Icarus rejects variable indexing of these struct fields.
assign lut1_truth = cfg.lut1_truth;
assign lut2_truth = cfg.lut2_truth;

always_comb begin
    action = '0;
    next_state = state;
    if (en && !rst) begin
        if (lut1_truth[lut1_idx]) begin
            action = cfg.action[0];
            next_state = cfg.jump_target1;
        end else if (lut2_truth[lut2_idx]) begin
            action = cfg.action[1];
            next_state = cfg.jump_target2;
        end else begin
            action = cfg.action[2];
            if (cfg.default_advance) begin
                next_state = state + 1'b1;
            end
        end
    end
end

endmodule
