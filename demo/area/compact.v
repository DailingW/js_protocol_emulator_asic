// Exploratory logic-area prototype. Tables use writable DFFs; only the
// state decoder and tables are modeled. No SRAM, host bridge, or P&R.
module compact #(parameter NP=16, parameter NA=32, parameter PRECOMPUTE=1)(
 input clk, pred_we, act_we, input [3:0] pred_addr, input [4:0] act_addr,
 input [22:0] config_data, input [31:0] signals, input [31:0] cfg,
 input [5:0] state, input en, rst,
 output reg [5:0] next_state, output reg [22:0] action
);
reg [22:0] predicates [0:NP-1];
reg [22:0] actions [0:NA-1];
always @(posedge clk) begin
 if(pred_we && pred_addr<NP) predicates[pred_addr]<=config_data;
 if(act_we && act_addr<NA) actions[act_addr]<=config_data;
end
function eval_pred;
 input [22:0] desc;
 input [31:0] sig;
 reg [2:0] idx;
 begin idx={sig[desc[22:18]],sig[desc[17:13]],sig[desc[12:8]]}; eval_pred=desc[idx]; end
endfunction
wire c1,c2;
generate if(PRECOMPUTE) begin
 wire [NP-1:0] vals;
 genvar p;
 for(p=0;p<NP;p=p+1)begin:pe
  assign vals[p]=eval_pred(predicates[p],signals);
 end
 assign c1=cfg[3:0]<NP ? vals[cfg[3:0]]:1'b0;
 assign c2=cfg[7:4]<NP ? vals[cfg[7:4]]:1'b0;
end else begin
 assign c1=cfg[3:0]<NP ? eval_pred(predicates[cfg[3:0]],signals):1'b0;
 assign c2=cfg[7:4]<NP ? eval_pred(predicates[cfg[7:4]],signals):1'b0;
end endgenerate
wire [5:0] implicit_target=state+cfg[30];
wire [5:0] t1=cfg[29]?implicit_target:cfg[28:23];
wire [5:0] t2=cfg[29]?cfg[28:23]:implicit_target;
reg [4:0] ai;
always @* begin
 ai=cfg[22:18]; next_state=state; action=0;
 if(en&&!rst) begin
  if(c1)begin next_state=t1; ai=cfg[12:8];end
  else if(c2)begin next_state=t2;ai=cfg[17:13];end
  else if(cfg[31])next_state=state+1;
  action=ai<NA ? actions[ai]:0;
 end
end
endmodule
