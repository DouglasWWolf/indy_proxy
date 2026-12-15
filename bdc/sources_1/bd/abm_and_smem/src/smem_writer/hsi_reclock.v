//=============================================================================
//                   ------->  Revision History  <------
//=============================================================================
//
//   Date     Who   Ver  Changes
//=============================================================================
// 14-Dec-26  DWW     1  Initial creation
//=============================================================================

/*
    The input signals to this module are are clocked at exactly twice the 
    frequencing of our incoming clk.  We assume that each of the incoming 
    hsi signals is always held steady for two of those clock cycles

    This module re-clocks the hsi_* pins to be synchornous with clk

    This module packs all outputs into IOBs
*/

module hsi_reclock
(
    input          clk,          
    input          resetn,

    input          hsi_valid,
    input          hsi_cmd,
    input  [31:0]  hsi_data,

    output         pin_hsi_pclk,
    output         pin_hsi_valid,
    output         pin_hsi_cmd,
    output [31:0]  pin_hsi_data
);


//-----------------------------------------------------------------------------
// Final IOB Output Stage (synchronous to clk_div2)
//-----------------------------------------------------------------------------
(* IOB = "TRUE" *) reg        iob_valid;
(* IOB = "TRUE" *) reg        iob_cmd;
(* IOB = "TRUE" *) reg [31:0] iob_data;

// Synchronize the "iob_xxx registers to clk
always @(posedge clk) begin
    if (resetn == 0) begin
        iob_valid <= 0;
        iob_cmd   <= 0;
        iob_data  <= 0;
    end else begin
        iob_valid <= hsi_valid;
        iob_cmd   <= hsi_cmd;
        iob_data  <= hsi_data;
    end
end

assign pin_hsi_valid = iob_valid;
assign pin_hsi_cmd   = iob_cmd;
assign pin_hsi_data  = iob_data;


//-----------------------------------------------------------------------------
// Forward clk_div2 to the pin using dedicated UltraScale+ ODDRE1
//   - For edge-aligned output:   D1 = 1'b1, D2 = 1'b0
//   - For center-aligned output: D1 = 1'b0, D2 = 1'b1 (inverts clock by 180 deg)
//-----------------------------------------------------------------------------
ODDRE1 #
(
    .IS_C_INVERTED (1'b0),
    .IS_D1_INVERTED(1'b0),
    .IS_D2_INVERTED(1'b0),
    .SRVAL(1'b0)
)
u_oddr_pclk
(
    .C  (clk),
    .Q  (pin_hsi_pclk),

    .D1 (1'b0),         // Change to 1'b1 for edge-aligned
    .D2 (1'b1),         // Change to 1'b0 for edge-aligned
    .SR (1'b0)
);

endmodule


