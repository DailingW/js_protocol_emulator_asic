// Timing experiment: one RX/TX engine's instruction storage and real misc
// feedback logic. All variants use the same runtime sources and consumers.
module timing_engine import fsm_ctrl_pkg::*, fsm_misc_pkg::*; #(
    parameter SRAM = 0,
    parameter PRECOMPUTE = 1,
    parameter PARALLEL_ACTIONS = 0,
    parameter LATCH_STORAGE = 0
) (
    input logic clk, rst_n, run,
    input logic [7:0] pads,
    input logic [2:0] status,
    input logic [3:0] accepted_bits,
    input logic [15:0] bit_limit, cycle_limit, aux0_limit, aux1_limit, cycle_preset,
    input logic [5:0] write_addr,
    input logic state_we, pred_we, action_we,
    input logic [127:0] write_data,
    output logic [5:0] state_q,
    output logic [22:0] action_q,
    output logic partner_flag
);
    logic [7:0] pads_q, pads_previous;
    logic [2:0] status_q;
    logic [3:0] accepted_q;
    logic valid, execute;
    logic [5:0] next_state;
    logic [22:0] action;
    misc_t misc_signals;
    wire [7:0] rise = pads_q & ~pads_previous;
    wire [7:0] fall = ~pads_q & pads_previous;
    wire [31:0] signals = {misc_signals, fall, rise, pads_q};

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            pads_q <= 0;
            pads_previous <= 0;
            status_q <= 0;
            accepted_q <= 0;
            state_q <= 0;
            action_q <= 0;
            valid <= 0;
        end else begin
            pads_q <= pads;
            pads_previous <= pads_q;
            status_q <= status;
            accepted_q <= accepted_bits;
            valid <= run;
            if (execute) begin
                state_q <= next_state;
                action_q <= action;
            end
        end
    end

    misc u_misc (
        .clk(clk), .rst_n(rst_n), .en(execute), .action(action),
        .bit_count_inc(accepted_q), .cfg_bit_cnt_lim(bit_limit),
        .cfg_cyc_cnt_lim(cycle_limit), .cfg_cyc_cnt_preset(cycle_preset),
        .cfg_aux0_cnt_lim(aux0_limit), .cfg_aux1_cnt_lim(aux1_limit),
        .ready(status_q[0]), .pattern_match(status_q[1]),
        .partner_flag1(status_q[2]), .flag1_out(partner_flag),
        .misc_out(misc_signals)
    );

    if (SRAM) begin : original
        logic [127:0] cfg;
        logic read_valid;
        assign execute = run && valid && read_valid;
        sram_logic u_memory (
            .clk(clk), .rst_n(rst_n), .en(run || state_we),
            .we(!run && state_we),
            .word_addr(run ? (execute ? next_state : state_q) : write_addr),
            .wdata(write_data), .wmask({128{1'b1}}),
            .rdata(cfg), .rvalid(read_valid)
        );
        fsm u_decode (
            .clk(clk), .rst(!rst_n), .en(execute), .uio_in(pads_q),
            .rise_edge(rise), .fall_edge(fall), .misc(misc_signals),
            .cfg(cfg), .state(state_q), .next_state(next_state), .action(action)
        );
    end else begin : compressed
        // Five-bit IDs: P1, P2, A1, A2, A3, target1, target2, advance.
        logic [35:0] program_mem [0:31];
        logic [22:0] predicate_mem [0:31];
        logic [22:0] action_mem [0:31];
        if (LATCH_STORAGE) begin : latch_storage
            // Exploratory configuration programming mode. Each write strobe
            // is asserted only while the core is stopped and the address/data
            // are stable, then deasserted before a new address/data arrives.
            for (genvar row=0; row<32; row++) begin : rows
                always_latch begin
                    if (!run && state_we && write_addr[4:0] == row)
                        program_mem[row] <= write_data[35:0];
                    if (!run && pred_we && write_addr[4:0] == row)
                        predicate_mem[row] <= write_data[22:0];
                    if (!run && action_we && write_addr[4:0] == row)
                        action_mem[row] <= write_data[22:0];
                end
            end
        end else begin : ff_storage
            always_ff @(posedge clk) begin
                if (!run && state_we) program_mem[write_addr[4:0]] <= write_data[35:0];
                if (!run && pred_we) predicate_mem[write_addr[4:0]] <= write_data[22:0];
                if (!run && action_we) action_mem[write_addr[4:0]] <= write_data[22:0];
            end
        end
        assign execute = run && valid;
        wire [35:0] cfg = program_mem[state_q[4:0]];
        wire [4:0] p1 = cfg[4:0], p2 = cfg[9:5];
        wire [4:0] a1 = cfg[14:10], a2 = cfg[19:15], a3 = cfg[24:20];
        wire [4:0] t1 = cfg[29:25], t2 = cfg[34:30];
        wire advance = cfg[35];
        function automatic logic eval_pred(input logic [22:0] desc, input logic [31:0] sig);
            logic [2:0] index;
            index = {sig[desc[22:18]], sig[desc[17:13]], sig[desc[12:8]]};
            return desc[index];
        endfunction
        logic c1, c2;
        if (PRECOMPUTE) begin : precompute
            wire [31:0] results;
            for (genvar j=0; j<32; j++) begin : evaluations
                assign results[j] = eval_pred(predicate_mem[j], signals);
            end
            assign c1 = results[p1];
            assign c2 = results[p2];
        end else begin : on_demand
            assign c1 = eval_pred(predicate_mem[p1], signals);
            assign c2 = eval_pred(predicate_mem[p2], signals);
        end
        always_comb begin
            next_state = state_q;
            if (execute && rst_n) begin
                if (c1) next_state = {1'b0, t1};
                else if (c2) next_state = {1'b0, t2};
                else if (advance) next_state = {1'b0, state_q[4:0] + 5'd1};
            end
        end
        if (PARALLEL_ACTIONS) begin : parallel_actions
            wire [22:0] action1 = action_mem[a1];
            wire [22:0] action2 = action_mem[a2];
            wire [22:0] action3 = action_mem[a3];
            assign action = !execute || !rst_n ? 23'b0 : c1 ? action1 : c2 ? action2 : action3;
        end else begin : selected_action
            wire [4:0] index = c1 ? a1 : c2 ? a2 : a3;
            assign action = execute && rst_n ? action_mem[index] : 23'b0;
        end
    end
endmodule
