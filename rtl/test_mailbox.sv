// Report the first debug port write after reset without stopping the core.
module test_mailbox #(
   // Command word to select this mailbox -- 0x000F is in the core specific/private range.
   parameter [15:0] COMMAND = 16'h000F
) (
   input         clk_sys,
   input         reset,
   inout  [35:0] EXT_BUS,
   output reg    debug_enabled = 0,
   input         exit_write,
   input   [7:0] exit_data
);

reg [7:0] result;
reg valid;
wire [15:0] status = valid ? {8'h01, result} :
                     exit_write ? {8'h01, exit_data} : 16'd0;

// A poll sends only the command. A second word sets the mode across core resets.
reg in_command = 0;
reg selected = 0;
wire mode_write = selected && EXT_BUS[34] && EXT_BUS[33];
reg [15:0] reply;
assign EXT_BUS[32] = selected;
assign EXT_BUS[15:0] = reply;

always @(posedge clk_sys) begin
   if (!EXT_BUS[34]) begin
      in_command <= 0;
      selected <= 0;
   end
   else if (EXT_BUS[33]) begin
      in_command <= 1;
      selected <= !in_command && EXT_BUS[31:16] == COMMAND;
      if (mode_write) debug_enabled <= EXT_BUS[16];
      if (!in_command) reply <= reset ? 16'd0 : status;
   end
end

always @(posedge clk_sys) begin
   if (reset || !debug_enabled || mode_write) valid <= 0;
   else if (exit_write && !valid) begin
      valid <= 1;
      result <= exit_data;
   end
end

endmodule
