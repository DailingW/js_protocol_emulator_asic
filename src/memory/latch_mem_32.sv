module latch_mem_32 #(
    parameter int DATA_WIDTH = 32,
    parameter int READ_PORTS = 1
)(
    input  logic                                rst_n,
    input  logic                                prog_en, // Programming mode
    input  logic                                wr_en,   // Level-sensitive write strobe
    input  logic [4:0]                          wr_addr,
    input  logic [DATA_WIDTH-1:0]               wr_data,
    input  logic [READ_PORTS-1:0][4:0]          rd_addr,
    output logic [READ_PORTS-1:0][DATA_WIDTH-1:0] rd_data
);

    // 32 entries of DATA_WIDTH-bit words
    logic [DATA_WIDTH-1:0] mem [0:31];
    logic [31:0]           row_we;

    // Hold wr_addr and wr_data stable while wr_en is high. Deassert
    // wr_en before changing either to avoid opening an unintended row.
    // One-hot decoder to generate individual write enables per row
    always_comb begin
        row_we = 32'b0;
        if (prog_en && wr_en) begin
            row_we[wr_addr] = 1'b1;
        end
    end

    // Generate 32 rows of DATA_WIDTH-bit latches
    genvar i;
    generate
        for (i = 0; i < 32; i++) begin : gen_latch_rows
            always_latch begin
                if (!rst_n) begin
                    mem[i] = '0;              // Fills all DATA_WIDTH bits with 0
                end else if (row_we[i]) begin
                    mem[i] = wr_data;
                end
            end
        end
    endgenerate

    // Decode the address once per read port and share the row select
    // across the word. OR the masked rows to get the selected word.
    for (genvar port = 0; port < READ_PORTS; port++) begin : gen_read_ports
        logic [31:0] row_sel;
        logic [DATA_WIDTH-1:0] read_word;

        assign row_sel = 32'b1 << rd_addr[port];

        always_comb begin
            read_word = '0;
            for (int row = 0; row < 32; row++) begin
                read_word |= mem[row] & {DATA_WIDTH{row_sel[row]}};
            end
        end

        assign rd_data[port] = read_word;
    end

endmodule
