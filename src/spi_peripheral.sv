/*
 * Copyright (c) 2024 Caio Alonso da Costa
 * SPDX-License-Identifier: Apache-2.0
 * Modified to use native SCLK for mode 0 transfers.
 */

module spi_peripheral #(
    parameter int REG_W = 8,
    parameter logic [REG_W-1:0] STREAM_CMD = '1
) (
    // No clk input; SPI clock is used for all synchronous operations
    input  logic rstb,
    input  logic ena,

    // Mode 0, MSB first.
    input  logic spi_mosi,
    output logic spi_miso,
    input  logic spi_clk,
    input  logic spi_cs_n,

    // Status is returned during the command word of every frame.
    // It must be stable from CS assertion through the first falling edge.
    input  logic [REG_W-1:0] status,

    // Register interface, synchronous to spi_clk. Command MSB: 1 = write.
    output logic             wr_rdn,
    output logic [REG_W-2:0] addr,
    input  logic [REG_W-1:0] rdata,
    output logic [REG_W-1:0] wdata,
    output logic             we,
    output logic             re,

    // Bit-stream interfaces, synchronous to spi_clk.
    output logic stream_active,

    // SPI produces MOSI bits for the FSM's TX FIFO.
    output logic mosi_stream_data,      // Same as spi_mosi
    output logic mosi_stream_valid,     // Outgoing data to TX FSM FIFO
    input  logic mosi_stream_ready,     // TX FSM FIFO ready to accept

    // SPI consumes MISO bits from the FSM's RX FIFO.
    input  logic miso_stream_data,      // Same as spi_miso
    input  logic miso_stream_valid,     // RX FIFO data valid
    output logic miso_stream_ready,     // Outgoing data to master ready

    // Sticky transport errors, cleared by chip reset.
    output logic stream_overflow,
    output logic stream_underrun
);

  // Each CS assertion starts a new command. STREAM_CMD selects full-duplex
  // payload bits for the remainder of that frame. FSM run enables belong to
  // the application register controller in the system-clock domain.
  // CS resets frame-local state only; FIFO contents and run enables persist.
  // Assert CS with SCLK low and meet reset recovery before its first rising edge.
  logic frame_rst_n;
  assign frame_rst_n = rstb && ena && !spi_cs_n;

  typedef enum logic [1:0] {
    STATE_ADDR, STATE_RX_DATA, STATE_TX_DATA, STATE_STREAM
  } fsm_state;
  fsm_state state, next_state;

  localparam int COUNT_W = $clog2(REG_W);
  logic [COUNT_W-1:0] buffer_counter;
  logic buffer_counter_empty, buffer_counter_full;
  logic sample_addr, sample_data, sample_read;
  logic [REG_W-2:0] rx_buffer;
  logic [REG_W-1:0] rx_word;
  logic [REG_W-2:0] reg_addr;
  logic reg_rw;
  logic [REG_W-1:0] tx_buffer;
  logic tx_started;
  logic miso_bit_valid;

  assign rx_word = {rx_buffer, spi_mosi};
  assign buffer_counter_empty = (buffer_counter == '0);
  assign buffer_counter_full = (buffer_counter == COUNT_W'(REG_W-1));

  /*
SPI transaction state machine
Command decoding:
   Each CS assertion begins in STATE_ADDR, expecting a command word.
   Register commands select a read or write and a starting address.
   STREAM_CMD selects full-duplex streaming for the remainder of the frame.
Stream mode:
   STATE_STREAM bypasses register address and word handling.
   MOSI feeds the FSM's TX FIFO and MISO drains its RX FIFO.
   stream_active identifies the payload phase of the selected SPI frame.
   Stream errors (overflow/underrun) are sticky until chip reset.
   */
  always_comb begin
    next_state = state;
    sample_addr = 1'b0;
    sample_data = 1'b0;
    sample_read = 1'b0;

    case (state)
      STATE_ADDR: begin
        if (buffer_counter_full) begin
          if (rx_word == STREAM_CMD) begin
            next_state = STATE_STREAM;
          end else begin
            sample_addr = 1'b1;
            if (rx_word[REG_W-1]) begin
              next_state = STATE_RX_DATA;
            end else begin
              next_state = STATE_TX_DATA;
            end
          end
        end
      end
      STATE_RX_DATA: sample_data = buffer_counter_full;
      STATE_TX_DATA: sample_read = buffer_counter_full;
      STATE_STREAM: ; // Hold state with register strobes inactive.
      default: next_state = STATE_ADDR;
    endcase
  end

  // SPI transaction state and register-transfer bit counter
  always_ff @(posedge spi_clk or negedge frame_rst_n) begin
    if (!frame_rst_n) begin
      state <= STATE_ADDR;
      buffer_counter <= '0;
    end else begin
      state <= next_state;
      if (state != STATE_STREAM) begin
        if (buffer_counter_full) begin
          buffer_counter <= '0;
        end else begin
          buffer_counter <= buffer_counter + 1'b1;
        end
      end
    end
  end
  
  // Register RX shift buffer and command/address registers
  always_ff @(posedge spi_clk or negedge frame_rst_n) begin
    if (!frame_rst_n) begin
      rx_buffer <= '0;
      reg_addr <= '0;
      reg_rw <= 1'b0;
    end else begin
      if (state != STATE_STREAM) begin
        rx_buffer <= rx_word[REG_W-2:0];
        if (sample_addr) begin
          reg_addr <= rx_word[REG_W-2:0];
          reg_rw <= rx_word[REG_W-1];
        end else if (sample_data || sample_read) begin
          reg_addr <= reg_addr + 1'b1;
        end
      end
    end
  end

  // Register strobes indicate a completed data word. An application read
  // source must present rdata by the falling edge at the start of the word.
  // Cross the register interface into clk with an ordered CDC bridge, or use
  // an SCLK-domain register bank with an explicit configuration commit.
  assign wr_rdn = reg_rw;
  assign addr = reg_addr;
  assign wdata = rx_word;
  assign we = frame_rst_n && sample_data;
  assign re = frame_rst_n && sample_read;

  // Each payload rising edge attempts one bit transfer in each direction.
  // SPI cannot backpressure the master: MOSI is dropped if its FIFO is full,
  // and MISO sends zero if its FIFO has no valid bit. The host must budget
  // FIFO space and available data before clocking payload.
  assign stream_active = frame_rst_n && (state == STATE_STREAM);
  assign mosi_stream_data = spi_mosi;
  assign mosi_stream_valid = stream_active;
  // Pop only a bit which was available and presented to the master on the
  // preceding falling edge. A late arrival must wait for the next bit slot.
  assign miso_stream_ready = stream_active && miso_bit_valid;

  always_ff @(posedge spi_clk or negedge rstb) begin
    if (!rstb) begin
      stream_overflow <= 1'b0;
      stream_underrun <= 1'b0;
    end else if (stream_active) begin
      if (!mosi_stream_ready) stream_overflow <= 1'b1;
      if (!miso_bit_valid) stream_underrun <= 1'b1;
    end
  end

  // MISO transmit shift buffer
  // MISO changes on falling SCLK edges. During the command word, the first
  // status bit is available before the very first rising edge of SCLK.
  always_ff @(negedge spi_clk or negedge frame_rst_n) begin
    if (!frame_rst_n) begin
      tx_buffer <= '0;
      tx_started <= 1'b0;
      miso_bit_valid <= 1'b0;
    end else begin
      tx_started <= 1'b1;
      miso_bit_valid <= 1'b0;
      if (!tx_started) begin
        tx_buffer <= {status[REG_W-2:0], 1'b0};
      end else if (state == STATE_STREAM) begin
        tx_buffer <= {miso_stream_valid && miso_stream_data, {(REG_W-1){1'b0}}};
        miso_bit_valid <= miso_stream_valid;
      end else if ((state == STATE_TX_DATA) && buffer_counter_empty) begin
        tx_buffer <= rdata;
      end else begin
        tx_buffer <= {tx_buffer[REG_W-2:0], 1'b0};
      end
    end
  end

  assign spi_miso = frame_rst_n ? (tx_started ? tx_buffer[REG_W-1] : status[REG_W-1]) : 1'b0;

endmodule
