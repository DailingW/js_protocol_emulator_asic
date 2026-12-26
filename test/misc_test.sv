module misc_test;
    bit clk;
    wire done16, done24;
    initial begin
        clk = 0;
        forever #5 clk = ~clk;
    end
    misc_test_case #(.CYCLE_CNT_W(16)) case16 (.clk(clk), .done(done16));
    misc_test_case #(.CYCLE_CNT_W(24)) case24 (.clk(clk), .done(done24));
    initial begin
        wait (done16 && done24);
        $display("PASS: misc RX/TX layout, setup, counters, flags, pause, reset, 16/24-bit wrap");
        $finish;
    end
    initial begin
        #1000000;
        $fatal(1, "misc test timed out");
    end
endmodule

// Each case drives the public interface and checks the fixed eight-bit vector.
/* verilator lint_off DECLFILENAME */
module misc_test_case import fsm_ctrl_pkg::*, fsm_misc_pkg::*; #(
    parameter int unsigned CYCLE_CNT_W = 16
) (
    input logic clk,
    output bit done
);
    logic rst_n = 1'b1;
    logic en = 1'b0;
    logic [ACTION_W-1:0] action = '0;
    logic [3:0] bit_count_inc = '0;
    logic cfg_we = 1'b0;
    logic [15:0] cfg_bit_cnt_lim = '0;
    logic [CYCLE_CNT_W-1:0] cfg_cyc_cnt_lim = '0;
    logic [CYCLE_CNT_W-1:0] cfg_cyc_cnt_preset = '0;
    logic [15:0] cfg_aux0_cnt_lim = '0;
    logic [15:0] cfg_aux1_cnt_lim = '0;
    logic [15:0] cfg_bit_cnt = '0;
    logic [CYCLE_CNT_W-1:0] cfg_cyc_cnt = '0;
    logic [15:0] cfg_aux0_cnt = '0;
    logic [15:0] cfg_aux1_cnt = '0;
    logic cfg_flag0 = 1'b0;
    logic cfg_flag1 = 1'b0;
    logic ready = 1'b0;
    logic pattern_match = 1'b0;
    logic partner_flag1 = 1'b0;
    logic flag1_out;
    misc_t misc_out;
    rx_action_t rx;
    tx_action_t tx;

    misc #(.CYCLE_CNT_W(CYCLE_CNT_W)) dut (.*);

    task automatic tick;
        @(posedge clk);
        #1;
    endtask

    task automatic check(input logic [7:0] expected, input logic outgoing,
                         input string label_text);
        if (misc_out !== expected || flag1_out !== outgoing)
            $fatal(1, "%0d-bit cycle: %s: misc=%02h expected=%02h flag1=%b expected=%b",
                   CYCLE_CNT_W, label_text, misc_out, expected, flag1_out, outgoing);
    endtask

    initial begin
        done = 1'b0;
        if ($bits(rx_action_t) != ACTION_W || $bits(tx_action_t) != ACTION_W ||
            $bits(cfg_word_t) != 128 || $bits(rx_pattern_csr_t) != 70 ||
            $bits(rx_fsm_csr_t) != 389 ||
            $bits(tx_fsm_csr_t) != 228)
            $fatal(1, "Unexpected action, state word, or CSR width");
        tx = '0;
        tx.control_level = 4'b1010;
        tx.host_event = 1'b1;
        tx.data_mode = DATA_ONE;
        action = tx;
        if (action[22:19] !== 4'b1010 || !action[18] || action[11:10] !== DATA_ONE ||
            action[17:12] !== '0 || action[9:0] !== '0)
            $fatal(1, "TX control, event, or data-mode layout changed");
        action = '0;
        #1;
        rst_n = 1'b0;
        #1;
        check(8'h1b, 0, "reset: all zero limits are true");
        tick();
        rst_n = 1'b1;

        cfg_bit_cnt_lim = 16'd9;
        cfg_cyc_cnt_lim = CYCLE_CNT_W'(3);
        cfg_aux0_cnt_lim = 16'd2;
        cfg_aux1_cnt_lim = 16'd3;
        cfg_we = 1'b1;
        tick();
        cfg_we = 1'b0;
        check(0, 0, "boot loads limits, leaves counts zero");
        // Changing the input values without a write must not change saved setup.
        cfg_bit_cnt_lim = 0;
        cfg_cyc_cnt_lim = 0;
        cfg_aux0_cnt_lim = 0;
        cfg_aux1_cnt_lim = 0;

        // Fully populated RX-specific fields must not affect misc behavior.
        rx = '1;
        rx.flag1_cmd = FLAG_SET;
        rx.flag0_cmd = FLAG_SET;
        rx.aux1_cmd = AUX_INCREMENT;
        rx.aux0_cmd = AUX_INCREMENT;
        rx.cycle_cmd = CYCLE_INCREMENT;
        rx.bit_clear = 0;
        action = rx;
        bit_count_inc = 4'd8;
        tick();
        check(0, 0, "disabled execution pauses all owned registers");
        en = 1;
        cfg_we = 1; // Simultaneous execution rejects the attempted zero-limit write.
        tick();
        cfg_we = 0;
        check(8'h40, 1, "RX increments once; outgoing flag is not misc bit 7");
        // Requests held high with no accepted payload must not count bits.
        bit_count_inc = 0;
        tick();
        check(8'h48, 1, "saved limits; second aux0 increment reaches equality");

        // TX uses the same physical misc positions; other fields (including
        // data_mode in the ignored gap) must not affect misc behavior.
        tx = '1;
        tx.flag1_cmd = FLAG_TOGGLE;
        tx.flag0_cmd = FLAG_TOGGLE;
        tx.aux1_cmd = AUX_INCREMENT;
        tx.aux0_cmd = AUX_RESERVED;
        tx.cycle_cmd = CYCLE_INCREMENT;
        tx.bit_clear = 0;
        action = tx;
        bit_count_inc = 1;
        tick();
        check(8'h1b, 0, "TX layout; bit/cycle/aux1 equality; reserved aux0 holds");
        bit_count_inc = 8;
        tick();
        check(8'h5b, 1, "above-limit comparisons; held action toggles on every edge");

        // External statuses remain live even while paused.
        en = 0;
        bit_count_inc = 0;
        ready = 1;
        #1;
        check(8'h7b, 1, "ready is bit 5");
        ready = 0;
        pattern_match = 1;
        #1;
        check(8'h5f, 1, "RX selected-match result is bit 2");
        ready = 1;
        pattern_match = 1;
        partner_flag1 = 1;
        #1;
        check(8'hff, 1, "ready/match/partner flag route directly to fixed positions");
        tick();
        check(8'hff, 1, "pause holds outgoing and local flags");
        ready = 0;
        pattern_match = 0;
        partner_flag1 = 0;

        en = 1;
        rx = '0;
        rx.flag0_cmd = FLAG_CLEAR;
        rx.flag1_cmd = FLAG_CLEAR;
        rx.aux0_cmd = AUX_CLEAR;
        rx.aux1_cmd = AUX_CLEAR;
        rx.cycle_cmd = CYCLE_CLEAR;
        rx.bit_clear = 1;
        action = rx;
        bit_count_inc = 8;
        tick();
        check(0, 0, "clear overrides accepted bit increment; all clear commands");
        bit_count_inc = 0;

        rx = '0;
        rx.aux0_cmd = AUX_RESERVED;
        rx.aux1_cmd = AUX_RESERVED;
        action = rx;
        repeat (4) tick();
        check(0, 0, "reserved aux commands hold below limits");

        en = 0;
        cfg_bit_cnt_lim = 9;
        cfg_cyc_cnt_lim = 3;
        cfg_aux0_cnt_lim = 2;
        cfg_aux1_cnt_lim = 3;
        cfg_bit_cnt = 9;
        cfg_cyc_cnt = 2;
        cfg_aux0_cnt = 2;
        cfg_aux1_cnt = 3;
        cfg_flag0 = 1;
        cfg_flag1 = 1;
        cfg_we = 1;
        tick();
        check(8'h59, 1, "setup write seeds live counts and flags");
        cfg_we = 0;
        cfg_bit_cnt = 0;
        cfg_cyc_cnt = 0;
        cfg_aux0_cnt = 0;
        cfg_aux1_cnt = 0;
        cfg_flag0 = 0;
        cfg_flag1 = 0;
        en = 1;
        rx = '0;
        rx.cycle_cmd = CYCLE_INCREMENT;
        action = rx;
        tick();
        check(8'h5b, 1, "increment after setup reaches saved limit");
        action = '0;
        repeat (3) tick();
        check(8'h5b, 1, "all HOLD commands retain state");

        if (CYCLE_CNT_W > 16) begin
            en = 0;
            cfg_bit_cnt_lim = 1;
            cfg_aux0_cnt_lim = 1;
            cfg_aux1_cnt_lim = 1;
            cfg_cyc_cnt_lim = CYCLE_CNT_W'(24'h010001);
            cfg_cyc_cnt = CYCLE_CNT_W'(24'h00ffff);
            cfg_cyc_cnt_preset = CYCLE_CNT_W'(24'h010000);
            cfg_we = 1;
            tick();
            cfg_we = 0;
            en = 1;
            check(0, 0, "24-bit limit is above 65535");
            rx.cycle_cmd = CYCLE_INCREMENT;
            action = rx;
            tick();
            check(0, 0, "24-bit increment crosses 65535 without wrapping");
            tick();
            check(8'h02, 0, "24-bit counter reaches limit 65537");
            rx.cycle_cmd = CYCLE_LOAD_PRESET;
            action = rx;
            tick();
            check(0, 0, "24-bit preset preserves upper bits");
            rx.cycle_cmd = CYCLE_INCREMENT;
            action = rx;
            tick();
            check(8'h02, 0, "24-bit preset reaches its limit after one increment");
        end

        // Check unsigned max comparisons and natural wrap without forcing registers.
        en = 0;
        cfg_bit_cnt_lim = '1;
        cfg_aux0_cnt_lim = '1;
        cfg_aux1_cnt_lim = '1;
        cfg_cyc_cnt_lim = '1;
        cfg_cyc_cnt = '1;
        cfg_we = 1;
        tick();
        cfg_we = 0;
        en = 1;
        rx = '0;
        check(8'h02, 0, "full-width cycle count and limit, including high 24 bits");
        rx.cycle_cmd = CYCLE_INCREMENT;
        action = rx;
        tick();
        check(0, 0, "cycle wraps at configured width");
        rx.cycle_cmd = CYCLE_HOLD;
        rx.aux0_cmd = AUX_INCREMENT;
        rx.aux1_cmd = AUX_INCREMENT;
        action = rx;
        bit_count_inc = 1;
        repeat (65534) tick();
        check(0, 0, "16-bit counters below unsigned maximum");
        tick();
        check(8'h19, 0, "16-bit counters reach unsigned maximum");
        tick();
        check(0, 0, "16-bit counters wrap; comparisons are not sticky");

        // Zero thresholds are true for nonzero counts as well as reset counts.
        en = 0;
        cfg_bit_cnt_lim = 0;
        cfg_cyc_cnt_lim = 0;
        cfg_cyc_cnt = 0;
        cfg_aux0_cnt_lim = 0;
        cfg_aux1_cnt_lim = 0;
        cfg_we = 1;
        tick();
        cfg_we = 0;
        check(8'h1b, 0, "explicit zero limits");
        en = 1;
        tick();
        check(8'h1b, 0, "zero limits after increments");

        // Reset must clear flags, counts, and limits asynchronously.
        rx.flag0_cmd = FLAG_SET;
        rx.flag1_cmd = FLAG_SET;
        action = rx;
        tick();
        check(8'h5b, 1, "flags set before reset");
        rst_n = 0;
        #1;
        check(8'h1b, 0, "asynchronous reset during execution");
        en = 0;
        tick();
        rst_n = 1;
        cfg_bit_cnt_lim = 1;
        cfg_cyc_cnt_lim = CYCLE_CNT_W'(50);
        cfg_cyc_cnt_preset = CYCLE_CNT_W'(25);
        cfg_aux0_cnt_lim = 1;
        cfg_aux1_cnt_lim = 1;
        cfg_we = 1;
        tick();
        cfg_we = 0;
        cfg_cyc_cnt_preset = CYCLE_CNT_W'(49);
        check(0, 0, "new nonzero limits reveal reset counts");
        en = 1;
        bit_count_inc = 0;
        rx = '0;
        rx.cycle_cmd = CYCLE_LOAD_PRESET;
        action = rx;
        tick();
        check(0, 0, "cycle preset loads the configured half-bit value");
        rx.cycle_cmd = CYCLE_INCREMENT;
        action = rx;
        repeat (24) tick();
        check(0, 0, "cycle count remains below the limit before the sample point");
        tick();
        check(8'h02, 0, "cycle preset reaches the configured limit after 25 increments");
        rx.cycle_cmd = CYCLE_LOAD_PRESET;
        action = rx;
        tick();
        check(0, 0, "preset reload restarts timing");
        en = 0;
        done = 1;
    end
endmodule
