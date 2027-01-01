module csr_test import fsm_ctrl_pkg::*; ();
    timeunit 1ns;
    timeprecision 1ps;

    bit clk;
    always #5 clk = ~clk;
    logic rst_n = 1'b1;
    logic req_valid = 0, req_ready, req_write = 0;
    logic [6:0] req_addr = '0;
    logic [7:0] req_wdata = '0;
    logic rsp_valid, rsp_ready = 0;
    logic [7:0] rsp_rdata;
    logic rx_en, tx_en;
    rx_fsm_csr_t cfg_rx;
    tx_fsm_csr_t cfg_tx;
    logic [7:0] cfg_uio_oe;
    state_t state_rx, state_tx;
    logic mem_rx_prog_en, mem_tx_prog_en, mem_wr_en;
    logic [1:0] mem_bank;
    logic [4:0] mem_addr;
    logic [MEM_WORD_W-1:0] mem_wdata, mem_rx_rdata, mem_tx_rdata;
    logic host_event_rx, host_event_tx;
    cfg_word_t rx_initial, rx_next, tx_initial, tx_next;
    rx_action_t rx_action;
    tx_action_t tx_action;
    logic [35:0] rx_data, tx_data;

    csr_controller controller (.*);
    fsm_main dut (
        .uio_in(8'b0), .uio_out(), .uio_oe(),
        .rx_out_stream(), .rx_out_stream_valid(), .rx_out_stream_ready(1'b1),
        .tx_in_stream(1'b0), .tx_in_stream_valid(1'b0), .tx_in_stream_ready(),
        .*
    );

    task automatic reset_chip;
        @(negedge clk);
        rst_n = 0;
        req_valid = 0;
        rsp_ready = 0;
        repeat (2) @(negedge clk);
        rst_n = 1;
        #1;
        if (!req_ready || rsp_valid || rx_en || tx_en || host_event_rx || host_event_tx ||
            state_rx != 0 || state_tx != 0 ||
            cfg_rx != '0 || cfg_tx != '0 || cfg_uio_oe != 0)
            $fatal(1, "Reset did not clear configuration, run control and runtime state");
    endtask

    task automatic request(input bit write, input logic [6:0] addr, input logic [7:0] data);
        @(negedge clk);
        req_valid = 1;
        req_write = write;
        req_addr = addr;
        req_wdata = data;
        do @(posedge clk); while (!req_ready);
        #1;
        req_valid = 0;
    endtask

    task automatic write_byte(input logic [6:0] addr, input logic [7:0] data);
        request(1, addr, data);
        if (rsp_valid) $fatal(1, "Unexpected response to write");
    endtask

    task automatic read_byte(input logic [6:0] addr, input logic [7:0] expected);
        request(0, addr, 0);
        while (!rsp_valid) @(negedge clk);
        // Hold the response while the next request is offered to the controller.
        @(negedge clk);
        req_valid = 1;
        req_write = 1;
        req_addr = 7'h00;
        req_wdata = {6'b0, tx_en, rx_en};
        repeat (2) begin
            @(posedge clk);
            #1;
            if (!rsp_valid || rsp_rdata !== expected || req_ready)
                $fatal(1, "Read %02h: expected %02h got %02h, valid=%b ready=%b",
                       addr, expected, rsp_rdata, rsp_valid, req_ready);
        end
        @(negedge clk);
        rsp_ready = 1;
        @(posedge clk);
        #1;
        rsp_ready = 0;
        if (rsp_valid || !req_ready) $fatal(1, "Response handshake failed");
        @(posedge clk);
        #1;
        req_valid = 0;
        if (rsp_valid) $fatal(1, "Unexpected response to queued write");
    endtask

    // Nonzero masks identify all implemented static setup bytes.
    function automatic logic [7:0] write_mask(input logic [6:0] addr);
        case (addr)
            7'h0B, 7'h43: return 8'h07;
            7'h27, 7'h30, 7'h39: return 8'h3F;
            7'h59: return 8'h1F;
            7'h5B: return 8'h0F;
            default: begin
                if (addr == 7'h02 || (addr >= 7'h08 && addr <= 7'h0A) ||
                    (addr >= 7'h15 && addr <= 7'h39) ||
                    (addr >= 7'h40 && addr <= 7'h42) ||
                    (addr >= 7'h4D && addr <= 7'h5D))
                    return 8'hFF;
                return 8'h00;
            end
        endcase
    endfunction

    function automatic logic [7:0] test_byte(input logic [6:0] addr);
        return 8'(int'(addr)*37 + 165);
    endfunction

    task automatic write_word(input logic [7:0] select, input logic [39:0] word);
        write_byte(7'h60, select);
        for (int i = 0; i < 5; i++)
            write_byte(7'h61 + 7'(i), word[8*i +: 8]);
        write_byte(7'h66, 8'h01);
        // The controller must close the latch before accepting another
        // request. Its bank/address/data remain stable for the hold cycle.
        if (!mem_wr_en || req_ready || mem_bank != select[6:5] ||
            mem_addr != select[4:0] || mem_wdata != word[35:0] ||
            mem_rx_prog_en == select[7] || mem_tx_prog_en != select[7])
            $fatal(1, "Commit did not drive the selected memory");
        @(posedge clk); #1;
        if (mem_wr_en || req_ready || mem_addr != select[4:0] || mem_wdata != word[35:0])
            $fatal(1, "Write strobe or hold cycle incorrect");
        @(posedge clk); #1;
        if (!req_ready || mem_rx_prog_en || mem_tx_prog_en)
            $fatal(1, "Commit failed to release the request queue");
    endtask

    task automatic check_word(input logic [7:0] select, input logic [39:0] word);
        write_byte(7'h60, select);
        for (int i = 0; i < 5; i++)
            read_byte(7'h61 + 7'(i), word[8*i +: 8]);
    endtask

    initial begin
        reset_chip();
        // Round-trip every static setup byte, including reserved bit masking.
        for (int a = 0; a < 128; a++)
            if (write_mask(7'(a)) != 0)
                write_byte(7'(a), test_byte(7'(a)));
        for (int a = 0; a < 128; a++)
            if (write_mask(7'(a)) != 0)
                read_byte(7'(a), test_byte(7'(a)) & write_mask(7'(a)));

        // Check field assignment and byte ordering independently of readback.
        if (cfg_rx.bit_order_map !== {test_byte(7'h0A), test_byte(7'h09), test_byte(7'h08)} ||
            cfg_tx.bit_order_map !== {test_byte(7'h42), test_byte(7'h41), test_byte(7'h40)} ||
            cfg_rx.bit_cnt_lim !== {test_byte(7'h16), test_byte(7'h15)} ||
            cfg_tx.cyc_cnt_preset !== {test_byte(7'h56), test_byte(7'h55)} ||
            cfg_tx.clk_period !== {test_byte(7'h58), test_byte(7'h57)} ||
            cfg_tx.control_pad_map !== {4'(test_byte(7'h5B)), test_byte(7'h5A)})
            $fatal(1, "Incorrect static CSR field mapping");
        for (int p = 0; p < 3; p++) begin
            logic [6:0] base;
            base = 7'h1F + 7'(9*p);
            if (cfg_rx.patterns[p].value !== {test_byte(base+7'd3), test_byte(base+7'd2),
                                            test_byte(base+7'd1), test_byte(base)} ||
                cfg_rx.patterns[p].mask !== {test_byte(base+7'd7), test_byte(base+7'd6),
                                           test_byte(base+7'd5), test_byte(base+7'd4)} ||
                cfg_rx.patterns[p].length !== 6'(test_byte(base+7'd8)))
                $fatal(1, "Incorrect RX pattern %0d mapping", p);
        end
        read_byte(7'h72, 0);
        read_byte(7'h01, 0);
        read_byte(7'h72, 8'h08);

        reset_chip();
        // Program all six independent memories at the same row.
        rx_data = 36'hFEDCBA987;
        tx_data = 36'h13579BDF0;
        write_word(8'h1F, {4'b0, rx_data});
        write_word(8'h9F, {4'b0, tx_data});
        write_word(8'h3F, 40'hFFFF654321);
        write_word(8'hBF, 40'hFFFF123456);
        write_word(8'h5F, 40'hFFFF56789A);
        write_word(8'hDF, 40'hFFFF234567);
        check_word(8'h1F, {4'b0, rx_data});
        check_word(8'h9F, {4'b0, tx_data});
        check_word(8'h3F, 40'h654321);
        check_word(8'hBF, 40'h123456);
        check_word(8'h5F, 40'h56789A);
        check_word(8'hDF, 40'h234567);

        // A partial staging write must not alter memory until commit.
        write_byte(7'h60, 8'h1F);
        write_byte(7'h61, 8'h12);
        read_byte(7'h61, rx_data[7:0]);
        write_byte(7'h66, 8'h01); // Incomplete state word, reject.
        read_byte(7'h72, 8'h08);
        check_word(8'h1F, {4'b0, rx_data});
        write_byte(7'h60, 8'h60); // Reserved bank.
        write_byte(7'h66, 8'h01);
        read_byte(7'h61, 8'h00);
        read_byte(7'h72, 8'h08);

        reset_chip();
        // Start state 0, branch at cycle limit 2, and execute an event in state 1.
        rx_initial = '0;
        rx_initial.lut1_idx = 5'd1;
        rx_initial.jump_target1 = 5'd1;
        rx_initial.action3_idx = 5'd1;
        rx_action = '0;
        rx_action.cycle_cmd = CYCLE_INCREMENT;
        write_word(8'h41, 40'(rx_action));
        write_word(8'h21, 40'({{3{5'd25}}, 8'h80}));
        rx_next = '0;
        rx_next.action3_idx = 5'd2;
        rx_action = '0;
        rx_action.host_event = 1;
        write_word(8'h42, 40'(rx_action));
        write_word(8'h00, 40'(rx_initial));
        write_word(8'h01, 40'(rx_next));
        check_word(8'h00, 40'(rx_initial));
        // Program another stopped TX bank for the running-direction check.
        write_word(8'h9F, {4'b0, tx_data});
        write_byte(7'h17, 8'h02);
        write_byte(7'h00, 8'h01);
        repeat (3) @(posedge clk);
        #1;
        if (state_rx != 0 || state_tx != 0 || host_event_rx || host_event_tx)
            $fatal(1, "Execution advanced before the configured limit");
        @(posedge clk);
        #1;
        if (state_rx != 1 || state_tx != 0) $fatal(1, "Cycle limit did not branch");
        @(posedge clk);
        #1;
        if (!host_event_rx || host_event_tx) $fatal(1, "RX event did not execute independently");

        // A running direction protects static configuration and its own memory.
        write_byte(7'h17, 8'h09);
        read_byte(7'h17, 8'h02);
        write_byte(7'h60, 8'h00);
        write_byte(7'h61, 8'hFF);
        write_byte(7'h66, 8'h01);
        read_byte(7'h61, 8'h00);
        read_byte(7'h72, 8'h0A);
        read_byte(7'h73, 8'h01);
        // The stopped TX bank is still available while RX is running.
        check_word(8'h9F, {4'b0, tx_data});
        write_byte(7'h00, 8'h00);
        check_word(8'h00, 40'(rx_initial));
        write_byte(7'h00, 8'h01);
        repeat (3) @(posedge clk);
        #1;
        if (state_rx != 1 || !host_event_rx || host_event_tx) $fatal(1, "Resume lost runtime state");

        // RX and TX have independent runtime enables and start at state 0.
        tx_initial = '0;
        tx_initial.default_advance = 1;
        tx_next = '0;
        tx_action = '0;
        tx_action.host_event = 1;
        tx_next.action3_idx = 5'd1;
        write_byte(7'h00, 8'h00);
        write_word(8'hC1, 40'(tx_action));
        write_word(8'h80, 40'(tx_initial));
        write_word(8'h81, 40'(tx_next));
        write_byte(7'h00, 8'h02);
        repeat (3) @(posedge clk);
        #1;
        if (state_rx != 1 || state_tx != 1 || host_event_rx || !host_event_tx)
            $fatal(1, "TX-only execution did not advance independently");
        read_byte(7'h74, 8'h01);

        reset_chip();
        check_word(8'h1F, 40'b0);
        check_word(8'h9F, 40'b0);
        check_word(8'h21, 40'b0);
        check_word(8'hC1, 40'b0);
        read_byte(7'h72, 0);

        // Change the stopped engine's current state and LUT configuration.
        // The first execution after resume must use the new instruction,
        // including the new LUT and action index, without a stale prefetch.
        rx_initial = '0;
        rx_initial.lut1_idx = 5'd1;
        rx_initial.jump_target1 = 5'd1;
        write_word(8'h00, 40'(rx_initial));
        write_byte(7'h00, 8'h01);
        repeat (3) @(posedge clk);
        #1;
        if (state_rx != 0 || host_event_rx) $fatal(1, "Initial false LUT did not hold");
        write_byte(7'h00, 8'h00);
        rx_initial.jump_target1 = 5'd2;
        rx_initial.action1_idx = 5'd1;
        rx_action = '0;
        rx_action.host_event = 1;
        write_word(8'h41, 40'(rx_action));
        write_word(8'h21, 40'hFF);
        write_word(8'h00, 40'(rx_initial));
        write_byte(7'h00, 8'h01);
        @(posedge clk); #1;
        if (state_rx != 0 || host_event_rx) $fatal(1, "Resume executed before prefetch");
        @(posedge clk); #1;
        if (state_rx != 2 || !host_event_rx) $fatal(1, "Resume used a stale instruction");
        @(posedge clk); #1;
        if (state_rx != 2 || host_event_rx) $fatal(1, "Successor did not execute on the next cycle");

        // The pattern selected by an RX action must be available immediately
        // after that action's edge, with bits beyond its length masked out.
        reset_chip();
        write_byte(7'h1F, 8'hA5);
        write_byte(7'h23, 8'hFF);
        write_byte(7'h27, 8'h03);
        write_byte(7'h28, 8'hC3);
        write_byte(7'h2C, 8'hFF);
        write_byte(7'h30, 8'h05);
        rx_initial = '0;
        rx_initial.action3_idx = 5'd1;
        rx_action = '0;
        rx_action.match_sel = MATCH_PATTERN2;
        write_word(8'h00, 40'(rx_initial));
        write_word(8'h41, 40'(rx_action));
        write_byte(7'h00, 8'h01);
        @(posedge clk); #1;
        if (dut.selected_pattern !== {32'hA5, 32'h07, 6'd3})
            $fatal(1, "Initial prefetched pattern incorrect");
        @(posedge clk); #1;
        if (dut.selected_pattern !== {32'hC3, 32'h1F, 6'd5})
            $fatal(1, "Action did not prefetch the next pattern");
        write_byte(7'h00, 8'h00);
        write_byte(7'h28, 8'hEE);
        write_byte(7'h30, 8'h02);
        rx_action.match_sel = MATCH_CRC;
        write_word(8'h41, 40'(rx_action));
        write_byte(7'h00, 8'h01);
        @(posedge clk); #1;
        if (dut.selected_pattern !== {32'hEE, 32'h03, 6'd2})
            $fatal(1, "Stopped pattern configuration was not refreshed");
        @(posedge clk); #1;
        if (dut.selected_pattern !== '0 || dut.pattern_match_rx)
            $fatal(1, "Reserved CRC selection did not disable pattern matching");

        $display("PASS: CSR mapping, handshakes, latch memory banks and commit, reset, protection, state execution");
        $finish;
    end

    initial begin
        #100000;
        $fatal(1, "CSR test timed out");
    end
endmodule
