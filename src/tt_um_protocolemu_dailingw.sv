/*
 * Copyright (c) 2026 Dailing Wu
 * SPDX-License-Identifier: Apache-2.0
 */

`default_nettype none

module tt_um_protocolemu_dailingw (
    input  wire [7:0] ui_in,    // Dedicated inputs
    output wire [7:0] uo_out,   // Dedicated outputs
    input  wire [7:0] uio_in,   // IOs: Input path
    output wire [7:0] uio_out,  // IOs: Output path
    output wire [7:0] uio_oe,   // IOs: Enable path (active high: 0=input, 1=output)
    input  wire       ena,      // always 1 when the design is powered, so you can ignore it
    input  wire       clk,      // clock
    input  wire       rst_n     // reset_n - low to reset
);

  // Dedicated pins for the host SPI interface and RX/TX host event signals.
  // Leave the remaining dedicated pins available for future debug/JTAG.
  wire spi_mosi = ui_in[0];
  wire spi_clk  = ui_in[1];
  wire spi_cs_n = ui_in[2];
  wire spi_miso, host_event_rx, host_event_tx;
  assign uo_out = {5'b0, host_event_tx, host_event_rx, spi_miso};

  // Chip reset flushes both sides of the async FIFOs. Release reset
  // synchronously in each clock domain; CS_N only resets SPI frame state.
  (* async_reg = "true" *) logic core_reset_meta, core_rst_n;
  (* async_reg = "true" *) logic spi_reset_meta, spi_rst_n;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      core_reset_meta <= 1'b0;
      core_rst_n <= 1'b0;
    end else begin
      core_reset_meta <= 1'b1;
      core_rst_n <= core_reset_meta;
    end
  end

  always_ff @(posedge spi_clk or negedge rst_n) begin
    if (!rst_n) begin
      spi_reset_meta <= 1'b0;
      spi_rst_n <= 1'b0;
    end else begin
      spi_reset_meta <= 1'b1;
      spi_rst_n <= spi_reset_meta;
    end
  end

  // Synchronize external protocol pad levels before FSM edge detection.
  (* async_reg = "true" *) logic [7:0] uio_sync1, uio_sync2;
  always_ff @(posedge clk or negedge core_rst_n) begin
    if (!core_rst_n) begin
      uio_sync1 <= '0;
      uio_sync2 <= '0;
    end else begin
      uio_sync1 <= uio_in;
      uio_sync2 <= uio_sync1;
    end
  end

  // SPI register and stream interfaces (SCLK domain).
  logic spi_wr_rdn, spi_we, spi_re, stream_active;
  logic [6:0] spi_addr;
  logic [7:0] spi_wdata, spi_rdata, spi_status, status_snapshot;
  logic mosi_stream_data, mosi_stream_valid, mosi_stream_ready;
  logic miso_stream_data, miso_stream_valid, miso_stream_ready;
  logic stream_overflow, stream_underrun;

  spi_peripheral u_spi (
    .rstb(spi_rst_n),
    .ena(ena),
    .spi_mosi(spi_mosi),
    .spi_miso(spi_miso),
    .spi_clk(spi_clk),
    .spi_cs_n(spi_cs_n),
    .status(status_snapshot),
    .wr_rdn(spi_wr_rdn),
    .addr(spi_addr),
    .rdata(spi_rdata),
    .wdata(spi_wdata),
    .we(spi_we),
    .re(spi_re),
    .stream_active(stream_active),
    .mosi_stream_data(mosi_stream_data),
    .mosi_stream_valid(mosi_stream_valid),
    .mosi_stream_ready(mosi_stream_ready),
    .miso_stream_data(miso_stream_data),
    .miso_stream_valid(miso_stream_valid),
    .miso_stream_ready(miso_stream_ready),
    .stream_overflow(stream_overflow),
    .stream_underrun(stream_underrun)
  );

  // Payload FIFOs: 64 individual bits per direction. RX runs from FSM to
  // MISO; TX runs from MOSI to FSM. Neither FIFO is flushed between SPI frames.
  localparam int PAYLOAD_ADDR_W = 6;
  logic tx_full, tx_empty, rx_full, rx_empty;
  logic [PAYLOAD_ADDR_W:0] tx_free, rx_available;
  logic tx_in_stream, tx_in_stream_valid, tx_in_stream_ready;
  logic rx_out_stream, rx_out_stream_valid, rx_out_stream_ready;

  assign mosi_stream_ready = spi_rst_n && !tx_full;
  assign tx_in_stream_valid = core_rst_n && !tx_empty;
  assign rx_out_stream_ready = core_rst_n && !rx_full;
  assign miso_stream_valid = spi_rst_n && !rx_empty;

  async_fifo #(.DATA_WIDTH(1), .ADDR_WIDTH(PAYLOAD_ADDR_W)) u_tx_fifo (
    .w_clk(spi_clk),
    .w_rst_n(spi_rst_n),
    .w_en(mosi_stream_valid && mosi_stream_ready),
    .w_data(mosi_stream_data),
    .w_full(tx_full),
    .w_free(tx_free),
    .r_clk(clk),
    .r_rst_n(core_rst_n),
    .r_en(tx_in_stream_valid && tx_in_stream_ready),
    .r_data(tx_in_stream),
    .r_empty(tx_empty),
    .r_used()
  );

  async_fifo #(.DATA_WIDTH(1), .ADDR_WIDTH(PAYLOAD_ADDR_W)) u_rx_fifo (
    .w_clk(clk),
    .w_rst_n(core_rst_n),
    .w_en(rx_out_stream_valid && rx_out_stream_ready),
    .w_data(rx_out_stream),
    .w_full(rx_full),
    .w_free(),
    .r_clk(spi_clk),
    .r_rst_n(spi_rst_n),
    .r_en(miso_stream_valid && miso_stream_ready),
    .r_data(miso_stream_data),
    .r_empty(rx_empty),
    .r_used(rx_available)
  );

  // Ordered register commands from SPI to the core. READ_REQ (0x06)
  // carries a core read address in its data byte; all other writes carry
  // the register address and write data. SPI cannot backpressure the master.
  localparam int CMD_ADDR_W = 4;  // 16 queued commands
  logic cmd_full, cmd_empty, cmd_push;
  logic [CMD_ADDR_W:0] cmd_free;
  logic [6:0] cmd_addr;
  logic [7:0] cmd_wdata;
  logic core_req_valid, core_req_ready, core_req_write;
  logic [6:0] core_req_addr;
  logic core_rsp_valid, core_rsp_ready;
  logic [7:0] core_rsp_data;
  logic read_pending, read_valid, cmd_dropped;
  logic [7:0] read_data;
  wire is_read_req = (spi_addr == 7'h06);

  assign cmd_push = spi_we && !cmd_full && !(is_read_req && read_pending);
  assign core_req_valid = core_rst_n && !cmd_empty;
  assign core_req_write = (cmd_addr != 7'h06);
  assign core_req_addr = core_req_write ? cmd_addr : cmd_wdata[6:0];

  async_fifo #(.DATA_WIDTH(15), .ADDR_WIDTH(CMD_ADDR_W)) u_cmd_fifo (
    .w_clk(spi_clk),
    .w_rst_n(spi_rst_n),
    .w_en(cmd_push),
    .w_data({spi_addr, spi_wdata}),
    .w_full(cmd_full),
    .w_free(cmd_free),
    .r_clk(clk),
    .r_rst_n(core_rst_n),
    .r_en(core_req_valid && core_req_ready),
    .r_data({cmd_addr, cmd_wdata}),
    .r_empty(cmd_empty),
    .r_used()
  );

  // Read responses cross back into SCLK. SPI supports one outstanding
  // READ_REQ; the returned byte is held locally for READ_DATA (0x07).
  logic rsp_full, rsp_empty, rsp_pop;
  logic [7:0] rsp_data;
  assign core_rsp_ready = core_rst_n && !rsp_full;
  assign rsp_pop = spi_rst_n && !rsp_empty;

  async_fifo #(.DATA_WIDTH(8), .ADDR_WIDTH(1)) u_rsp_fifo (
    .w_clk(clk),
    .w_rst_n(core_rst_n),
    .w_en(core_rsp_valid && core_rsp_ready),
    .w_data(core_rsp_data),
    .w_full(rsp_full),
    .w_free(),
    .r_clk(spi_clk),
    .r_rst_n(spi_rst_n),
    .r_en(rsp_pop),
    .r_data(rsp_data),
    .r_empty(rsp_empty),
    .r_used()
  );

  always_ff @(posedge spi_clk or negedge spi_rst_n) begin
    if (!spi_rst_n) begin
      read_pending <= 1'b0;
      read_valid <= 1'b0;
      read_data <= '0;
      cmd_dropped <= 1'b0;
    end else begin
      if (rsp_pop) begin
        read_data <= rsp_data;
        read_valid <= 1'b1;
        read_pending <= 1'b0;
      end
      if (cmd_push && is_read_req) begin
        read_pending <= 1'b1;
        read_valid <= 1'b0;
      end
      if (spi_we && !cmd_push)
        cmd_dropped <= 1'b1;
    end
  end

  // SPI-local CSRs. Read requests to core CSRs/SRAM use the mailbox
  // because their responses may not be ready for the next falling SCLK edge.
  assign spi_status = {cmd_dropped, stream_underrun, stream_overflow,
                       read_valid, read_pending, !cmd_full,
                       miso_stream_valid, mosi_stream_ready};

  // Hold the command-word status through the first falling edge. Explicit
  // SPI_STATUS reads see the current SCLK-domain status.
  always_ff @(negedge spi_clk or negedge spi_rst_n) begin
    if (!spi_rst_n)
      status_snapshot <= '0;
    else
      status_snapshot <= spi_status;
  end

  always_comb begin
    case (spi_addr)
      7'h03: spi_rdata = spi_status;
      7'h04: spi_rdata = 8'(tx_free);
      7'h05: spi_rdata = 8'(rx_available);
      7'h07: spi_rdata = read_valid ? read_data : 8'b0;
      7'h71: spi_rdata = 8'(cmd_free);
      default: spi_rdata = '0;
    endcase
  end

  // Static CSR setup, independent RX/TX run controls and state SRAM ports
  // are shared between the core register controller and fsm_main.
  // Packed buses match the typed CSR ports in fsm_ctrl_pkg. Keep this top
  // file package-independent for Tiny Tapeout's standalone Yosys port check.
  logic rx_en, tx_en;
  logic [316:0] cfg_rx;
  logic [155:0] cfg_tx;
  logic [7:0] cfg_uio_oe;
  logic [5:0] state_rx, state_tx;

  logic state_mem_rx_en, state_mem_rx_we, state_word_rx_valid;
  logic [5:0] state_mem_rx_addr;
  logic [127:0] state_mem_rx_wdata, state_mem_rx_wmask, state_word_rx;
  logic state_mem_tx_en, state_mem_tx_we, state_word_tx_valid;
  logic [5:0] state_mem_tx_addr;
  logic [127:0] state_mem_tx_wdata, state_mem_tx_wmask, state_word_tx;

  csr_controller u_csr (
    .clk(clk),
    .rst_n(core_rst_n),
    .req_valid(core_req_valid),
    .req_ready(core_req_ready),
    .req_write(core_req_write),
    .req_addr(core_req_addr),
    .req_wdata(cmd_wdata),
    .rsp_valid(core_rsp_valid),
    .rsp_ready(core_rsp_ready),
    .rsp_rdata(core_rsp_data),
    .rx_en(rx_en),
    .tx_en(tx_en),
    .cfg_rx(cfg_rx),
    .cfg_tx(cfg_tx),
    .cfg_uio_oe(cfg_uio_oe),
    .state_rx(state_rx),
    .state_tx(state_tx),
    .state_mem_rx_en(state_mem_rx_en),
    .state_mem_rx_we(state_mem_rx_we),
    .state_mem_rx_addr(state_mem_rx_addr),
    .state_mem_rx_wdata(state_mem_rx_wdata),
    .state_mem_rx_wmask(state_mem_rx_wmask),
    .state_word_rx(state_word_rx),
    .state_word_rx_valid(state_word_rx_valid),
    .state_mem_tx_en(state_mem_tx_en),
    .state_mem_tx_we(state_mem_tx_we),
    .state_mem_tx_addr(state_mem_tx_addr),
    .state_mem_tx_wdata(state_mem_tx_wdata),
    .state_mem_tx_wmask(state_mem_tx_wmask),
    .state_word_tx(state_word_tx),
    .state_word_tx_valid(state_word_tx_valid)
  );

  fsm_main u_fsm (
    .clk(clk),
    .rx_en(rx_en),
    .tx_en(tx_en),
    .rst_n(core_rst_n),
    .uio_in(uio_sync2),
    .uio_out(uio_out),
    .uio_oe(uio_oe),
    .host_event_rx(host_event_rx),
    .host_event_tx(host_event_tx),
    .cfg_rx(cfg_rx),
    .cfg_tx(cfg_tx),
    .cfg_uio_oe(cfg_uio_oe),
    .state_rx(state_rx),
    .state_tx(state_tx),
    .state_mem_rx_en(state_mem_rx_en),
    .state_mem_rx_we(state_mem_rx_we),
    .state_mem_rx_addr(state_mem_rx_addr),
    .state_mem_rx_wdata(state_mem_rx_wdata),
    .state_mem_rx_wmask(state_mem_rx_wmask),
    .state_word_rx(state_word_rx),
    .state_word_rx_valid(state_word_rx_valid),
    .state_mem_tx_en(state_mem_tx_en),
    .state_mem_tx_we(state_mem_tx_we),
    .state_mem_tx_addr(state_mem_tx_addr),
    .state_mem_tx_wdata(state_mem_tx_wdata),
    .state_mem_tx_wmask(state_mem_tx_wmask),
    .state_word_tx(state_word_tx),
    .state_word_tx_valid(state_word_tx_valid),
    .rx_out_stream(rx_out_stream),
    .rx_out_stream_valid(rx_out_stream_valid),
    .rx_out_stream_ready(rx_out_stream_ready),
    .tx_in_stream(tx_in_stream),
    .tx_in_stream_valid(tx_in_stream_valid),
    .tx_in_stream_ready(tx_in_stream_ready)
  );

  // List all unused inputs and diagnostic signals to prevent warnings.
  wire _unused = &{ui_in[7:3], spi_wr_rdn, spi_re, stream_active, 1'b0};

endmodule

`default_nettype wire
