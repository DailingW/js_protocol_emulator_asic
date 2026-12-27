// Dual-clock, first-word fall-through FIFO for short streams.
// Assert both resets together to flush the queue. Release each reset
// synchronously to its local clock before using that side's interface.
module async_fifo #(
    parameter int DATA_WIDTH = 1,
    parameter int ADDR_WIDTH = 4  // At least 1. Depth is 2**ADDR_WIDTH.
) (
    input  logic                  w_clk,
    input  logic                  w_rst_n,
    input  logic                  w_en,
    input  logic [DATA_WIDTH-1:0] w_data,
    output logic                  w_full,

    input  logic                  r_clk,
    input  logic                  r_rst_n,
    input  logic                  r_en,
    output logic [DATA_WIDTH-1:0] r_data,  // Current head, valid when !r_empty.
    output logic                  r_empty,

    // Conservative levels in each local clock domain (entries, not bytes).
    output logic [ADDR_WIDTH:0]   w_free,
    output logic [ADDR_WIDTH:0]   r_used
);

localparam int DEPTH = 2**ADDR_WIDTH;
localparam int PTR_WIDTH = ADDR_WIDTH + 1;
// Advancing by DEPTH flips the two high Gray bits, including at depth two.
localparam logic [PTR_WIDTH-1:0] FULL_MASK = {2'b11, {(ADDR_WIDTH-1){1'b0}}};

(* ram_style = "logic" *) logic [DATA_WIDTH-1:0] mem [0:DEPTH-1];

logic [PTR_WIDTH-1:0] w_bin, w_bin_next, w_gray, w_gray_next;
logic [PTR_WIDTH-1:0] r_bin, r_bin_next, r_gray, r_gray_next;
(* async_reg = "true" *) logic [PTR_WIDTH-1:0] r_gray_sync1, r_gray_sync2;
(* async_reg = "true" *) logic [PTR_WIDTH-1:0] w_gray_sync1, w_gray_sync2;
logic push, pop;

function automatic logic [PTR_WIDTH-1:0] gray_to_bin(input logic [PTR_WIDTH-1:0] gray);
    logic [PTR_WIDTH-1:0] bin;
    bin[PTR_WIDTH-1] = gray[PTR_WIDTH-1];
    for (int i = PTR_WIDTH-2; i >= 0; i--)
        bin[i] = bin[i+1] ^ gray[i];
    return bin;
endfunction

// Only synchronized remote pointers are used for level reporting. Respect
// the registered full/empty flags while they catch up to the synchronized pointers.
assign w_free = w_full ? '0 : PTR_WIDTH'(DEPTH) - (w_bin - gray_to_bin(r_gray_sync2));
assign r_used = r_empty ? '0 : gray_to_bin(w_gray_sync2) - r_bin;

assign push = w_rst_n && w_en && !w_full;
assign w_bin_next = w_bin + PTR_WIDTH'(push);
assign w_gray_next = w_bin_next ^ (w_bin_next >> 1);

always_ff @(posedge w_clk) begin
    if (push) begin
        mem[w_bin[ADDR_WIDTH-1:0]] <= w_data;
    end
end

always_ff @(posedge w_clk or negedge w_rst_n) begin
    if (!w_rst_n) begin
        w_bin <= '0;
        w_gray <= '0;
        w_full <= 1'b0;
        r_gray_sync1 <= '0;
        r_gray_sync2 <= '0;
    end else begin
        w_bin <= w_bin_next;
        w_gray <= w_gray_next;
        w_full <= (w_gray_next == (r_gray_sync2 ^ FULL_MASK));
        r_gray_sync1 <= r_gray;
        r_gray_sync2 <= r_gray_sync1;
    end
end

assign pop = r_rst_n && r_en && !r_empty;
assign r_bin_next = r_bin + PTR_WIDTH'(pop);
assign r_gray_next = r_bin_next ^ (r_bin_next >> 1);
assign r_data = mem[r_bin[ADDR_WIDTH-1:0]];

always_ff @(posedge r_clk or negedge r_rst_n) begin
    if (!r_rst_n) begin
        r_bin <= '0;
        r_gray <= '0;
        r_empty <= 1'b1;
        w_gray_sync1 <= '0;
        w_gray_sync2 <= '0;
    end else begin
        r_bin <= r_bin_next;
        r_gray <= r_gray_next;
        r_empty <= (r_gray_next == w_gray_sync2);
        w_gray_sync1 <= w_gray;
        w_gray_sync2 <= w_gray_sync1;
    end
end

endmodule
