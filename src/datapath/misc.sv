// One instance per FSM. Compile fsm_ctrl_pkg and fsm_misc_pkg before this file.
module misc import fsm_ctrl_pkg::*, fsm_misc_pkg::*; #(
    parameter int unsigned CYCLE_CNT_W = 16  // May be widened to 24.
) (
    input logic clk,
    input logic rst_n,
    input logic en,                         // Pauses counters and owned flags.
    input logic [ACTION_W-1:0] action,       // One branch-selected RX/TX action.

    // Count accepted work, not capture/advance requests. RX supplies 1 per
    // processed serialized bit; TX supplies 1..8 per accepted payload launch.
    // Supply zero when no bits were accepted. bit_clear wins on the same edge.
    input logic [3:0] bit_count_inc,

    // One setup write latches all limits and seeds the live counters and flags.
    // Writes are accepted only while !en.
    input logic cfg_we,
    input logic [15:0] cfg_bit_cnt_lim,
    input logic [CYCLE_CNT_W-1:0] cfg_cyc_cnt_lim,
    // input logic [CYCLE_CNT_W-1:0] cfg_cyc_cnt_preset,
    input logic [15:0] cfg_aux0_cnt_lim,
    input logic [15:0] cfg_aux1_cnt_lim,
    input logic [15:0] cfg_bit_cnt,
    input logic [CYCLE_CNT_W-1:0] cfg_cyc_cnt,
    input logic [15:0] cfg_aux0_cnt,
    input logic [15:0] cfg_aux1_cnt,
    input logic cfg_flag0,
    input logic cfg_flag1,

    // These are live status inputs, independent of the selected action.
    // Both instances receive the same RX selected-match result (zero for
    // unavailable CRC). Readiness must include the direction's full capacity.
    input logic ready,              // RX: rx_in_stream_ready, TX: tx_out_stream_valid
    input logic pattern_match,      // From pattern match engine, compares selected RX pattern or future CRC match
    input logic partner_flag1,      // Incoming flag1 from other FSM
    output logic flag1_out,         // Outgoing flag1 to other FSM
    output misc_t misc_out          // 8b vector
);

misc_action_t misc_action;
assign misc_action = misc_action_t'(action[MISC_ACTION_LSB +: MISC_ACTION_W]);

// Direction-specific actions and reserved bits have no effect here.
wire _unused = &{1'b0, action[ACTION_W-1:MISC_ACTION_LSB+MISC_ACTION_W],
                action[MISC_ACTION_LSB-1:0], misc_action.direction_specific};

logic [15:0] bit_cnt_lim, aux0_cnt_lim, aux1_cnt_lim;
logic [CYCLE_CNT_W-1:0] cyc_cnt_lim;
// logic [CYCLE_CNT_W-1:0] cyc_cnt_preset;
logic [15:0] bit_cnt, aux0_cnt, aux1_cnt;
logic [CYCLE_CNT_W-1:0] cyc_cnt;
logic flag0;

always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
        bit_cnt_lim <= '0;
        cyc_cnt_lim <= '0;
        // cyc_cnt_preset <= '0;
        aux0_cnt_lim <= '0;
        aux1_cnt_lim <= '0;
    end else if (cfg_we && !en) begin
        bit_cnt_lim <= cfg_bit_cnt_lim;
        cyc_cnt_lim <= cfg_cyc_cnt_lim;
        // cyc_cnt_preset <= cfg_cyc_cnt_preset;
        aux0_cnt_lim <= cfg_aux0_cnt_lim;
        aux1_cnt_lim <= cfg_aux1_cnt_lim;
    end
end

// Counters wrap modulo their width. Limit flags are live >= comparisons,
// not sticky events: after overflow they can deassert until the next limit.
always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
        bit_cnt <= '0;
        cyc_cnt <= '0;
        aux0_cnt <= '0;
        aux1_cnt <= '0;
        flag0 <= 1'b0;
        flag1_out <= 1'b0;
    end else if (cfg_we && !en) begin
        bit_cnt <= cfg_bit_cnt;
        cyc_cnt <= cfg_cyc_cnt;
        aux0_cnt <= cfg_aux0_cnt;
        aux1_cnt <= cfg_aux1_cnt;
        flag0 <= cfg_flag0;
        flag1_out <= cfg_flag1;
    end else if (en) begin
        if (misc_action.bit_clear)
            bit_cnt <= '0;
        else
            bit_cnt <= bit_cnt + {12'b0, bit_count_inc};

        case (misc_action.cycle_cmd)
            CYCLE_INCREMENT:   cyc_cnt <= cyc_cnt + 1'b1;
            CYCLE_CLEAR:       cyc_cnt <= '0;
            // CYCLE_LOAD_PRESET: cyc_cnt <= cyc_cnt_preset;
            default: ;  // HOLD
        endcase

        case (misc_action.aux0_cmd)
            AUX_INCREMENT: aux0_cnt <= aux0_cnt + 1'b1;
            AUX_CLEAR:     aux0_cnt <= '0;
            default: ;  // HOLD, including AUX_RESERVED
        endcase

        case (misc_action.aux1_cmd)
            AUX_INCREMENT: aux1_cnt <= aux1_cnt + 1'b1;
            AUX_CLEAR:     aux1_cnt <= '0;
            default: ;
        endcase

        case (misc_action.flag0_cmd)
            FLAG_CLEAR:  flag0 <= 1'b0;
            FLAG_SET:    flag0 <= 1'b1;
            FLAG_TOGGLE: flag0 <= ~flag0;
            default: ;
        endcase

        case (misc_action.flag1_cmd)
            FLAG_CLEAR:  flag1_out <= 1'b0;
            FLAG_SET:    flag1_out <= 1'b1;
            FLAG_TOGGLE: flag1_out <= ~flag1_out;
            default: ;
        endcase
    end
end

// Flags describe the current registered counts; an action changes them after
// its clock edge, so no branch-selected action feeds its own LUT condition.
assign misc_out.bit_count_lim = (bit_cnt >= bit_cnt_lim);
assign misc_out.cyc_count_lim = (cyc_cnt >= cyc_cnt_lim);
assign misc_out.pattern_match = pattern_match;
assign misc_out.aux0_lim = (aux0_cnt >= aux0_cnt_lim);
assign misc_out.aux1_lim = (aux1_cnt >= aux1_cnt_lim);
assign misc_out.ready = ready;
assign misc_out.flag0 = flag0;
assign misc_out.flag1 = partner_flag1;

endmodule
