// Rolling matcher for the serialized RX stream, with a 1..32-bit pattern.
// The pattern and mask are right-aligned; the newest received bit is bit 0.
module rx_pattern #(
    parameter bit MASK_PRETRIMMED = 1'b0
)(
    input logic clk,
    input logic rst_n,
    input logic rx_bit,
    input logic rx_bit_valid,        // One accepted serialized bit on this edge.
    input logic [31:0] pattern,
    input logic [31:0] pattern_mask, // 1 = compare this bit, 0 = don't care.
    input logic [5:0] pattern_length,
    output logic pattern_match
);

logic [31:0] window;
logic [5:0] valid_count;
logic [31:0] active_mask;
logic length_valid;

assign length_valid = (pattern_length >= 6'd1) && (pattern_length <= 6'd32);
// Only the specified number of most recent bits belongs to the pattern.
assign active_mask = MASK_PRETRIMMED ? pattern_mask :
                     (pattern_mask & (32'hffff_ffff >> (6'd32 - pattern_length)));
assign pattern_match = length_valid && (valid_count >= pattern_length) &&
                       (((window ^ pattern) & active_mask) == 32'b0);

always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
        window <= '0;
        valid_count <= '0;
    end else if (rx_bit_valid) begin
        window <= {window[30:0], rx_bit};
        // Saturate rather than wrap after the complete window is valid.
        if (valid_count < 6'd32) begin
            valid_count <= valid_count + 1'b1;
        end
    end
end

endmodule
