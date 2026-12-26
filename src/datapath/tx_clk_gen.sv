module tx_clk_gen import fsm_ctrl_pkg::*; (
    input logic clk,
    input logic rst_n,
    input logic tx_en,
    input logic clk_en,
    input logic [15:0] clk_period,
    input logic clk_idle,
    input logic [2:0] clk_pad,
    input clock_cmd_e clock_cmd,
    output logic [7:0] pad_mask,
    output logic [7:0] pad_out
);

logic [15:0] clk_count;
logic clk_phase;
logic clk_level;

assign clk_level = clk_idle ^ clk_phase;
assign pad_mask = clk_en ? (8'b1 << clk_pad) : 8'b0;
assign pad_out = clk_level ? pad_mask : 8'b0;

always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
        clk_count <= '0;
        clk_phase <= 1'b0;
    end else if (tx_en && clk_en) begin
        case (clock_cmd)
            CLOCK_LOW: begin
                clk_count <= '0;
                clk_phase <= clk_idle;
            end
            CLOCK_HIGH: begin
                clk_count <= '0;
                clk_phase <= ~clk_idle;
            end
            CLOCK_TOGGLE: begin
                if (clk_period == 0) begin
                    clk_count <= '0;
                end else if (clk_count == clk_period - 16'd1) begin
                    clk_count <= '0;
                    clk_phase <= ~clk_phase;
                end else begin
                    clk_count <= clk_count + 1'b1;
                end
            end
            CLOCK_HOLD: ;
            default: ;
        endcase
    end
end

endmodule
