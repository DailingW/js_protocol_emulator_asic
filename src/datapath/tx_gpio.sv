module tx_gpio (
    input logic clk,
    input logic rst_n,
    input logic tx_en,
    input logic [3:0][2:0] control_pad_map,
    input logic [3:0] control_pad_en,
    input logic [3:0] control_initial_level,
    input logic [3:0] control_level,
    output logic [7:0] pad_mask,
    output logic [7:0] pad_out
);

logic [3:0] gpio_level;
logic level_written;
logic [3:0] active_level;

assign active_level = level_written ? gpio_level : control_initial_level;

always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
        gpio_level <= '0;
        level_written <= 1'b0;
    end else if (tx_en) begin
        gpio_level <= control_level;
        level_written <= 1'b1;
    end
end

always_comb begin
    pad_mask = '0;
    pad_out = '0;
    for (int channel = 0; channel < 4; channel++) begin
        if (control_pad_en[channel]) begin
            pad_mask[control_pad_map[channel]] = 1'b1;
            pad_out[control_pad_map[channel]] = active_level[channel];
        end
    end
end

endmodule
