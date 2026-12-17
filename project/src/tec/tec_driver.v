//====================================================================================
//                        ------->  Revision History  <------
//====================================================================================
//
//   Date     Who   Ver  Changes
//====================================================================================
// 12-Dec-26  DWW     1  Initial creation
//====================================================================================

/*
    This module models a thermo-electric cooler (i.e. "TEC") with overcurrent-fault
    protection.   The heating/cooling power of the TEC is determined via a 
    differential PWM.

    Overcurrent faults are subject to transients, so we filter the raw OC input
    and don't signal an overcurrent fault unless the OC signal has been asserted
    for at least 6 microseconds continuously
*/


module tec_driver # (parameter FREQ_HZ=200000000, PWM_FREQ = 100000)
(
    input clk, resetn,

    // A rising edge of this signal turns on the TEC power
    // (but only if there is no existing fault latched)
    input power_en,

    // Asynchronous overcurrent signal
    input async_oc,

    // External fault (i.e., bad temperature sensor)
    input ext_fault,

    // This is a latched overcurrent fault.  Clear it with oc_clear_stb
    output reg oc_latched,

    // This clears "oc_latched"
    input oc_clear_stb,

    // The current (highly filtered) state of the overcurrent-fault input
    output oc_fault,

    // This is asserted after a rising edge on "power_en", but only if 
    // "oc_latched" is not asserted
    output reg tec_enable,

    // Duty cycle of pwm_a    
    input[11:0] duty_cycle,

    // The PWM output signals
    output pwm_a, pwm_b,

    // This is true when the differential PWM is outputting the 
    // commanded duty cycle
    output controlling
);

// This is "async_oc" synchronized to clk
wire raw_oc;

// We require raw_oc to be high for 6 microseconds before we decide
// that "oc_filt" is high.  This helps us avoid transients in the raw
// input signal.
localparam FILTER_PERIOD = 6 * (FREQ_HZ / 1000000);


//=============================================================================
// Here we filter the raw_oc signal into "oc_filt"
//
// Any time raw_oc is low, oc_filt is driven low
// If raw_oc is continuously asserted for more than 6us, ocfilt is asserted
//=============================================================================
reg oc_filt;
reg[15:0] filter_counter;
//-----------------------------------------------------------------------------
always @(posedge clk) begin

    if (resetn == 0 || oc_clear_stb)
        oc_latched <= 0;

    if (resetn == 0 || raw_oc == 0) begin
        filter_counter <= FILTER_PERIOD;
        oc_filt <= 0;
    end

    else if (filter_counter)
        filter_counter <= filter_counter - 1;
    else begin
        oc_filt    <= 1;
        oc_latched <= 1;
    end
end
//=============================================================================




//=============================================================================
// oc_fault is asserted any time oc_filt is asserted, and it remains asserted
// for three seconds after oc_fault clear.  "oc_fault" represents the current
// (highly filtered) state of the over-current input
//=============================================================================
reg [31:0] sustain_counter;
//=============================================================================
always @(posedge clk) begin
    if (resetn == 0)
        sustain_counter <= 0;
    else if (oc_filt)
        sustain_counter <= FREQ_HZ * 3;
    else if (sustain_counter)
        sustain_counter <= sustain_counter - 1;
end

assign oc_fault = (oc_filt == 1) | (sustain_counter != 0);
//=============================================================================


//=============================================================================
// Perform rising edge detection on power_en
//=============================================================================
reg prior_power_en;
reg power_en_edge;
//-----------------------------------------------------------------------------
always @(posedge clk) begin
    if (resetn == 0) begin
        prior_power_en <= 0;
        power_en_edge  <= 0;
    end

    else begin
        prior_power_en <= power_en;
        power_en_edge  <= (prior_power_en == 0) & (power_en == 1);
    end
end
//=============================================================================


//=============================================================================
// "tec_enable" asserts upon the rising edge of "power_en"
//
// It de-asserts immediately upon sensing power_en is off, or an overcurrent
// fault has occured.
//=============================================================================
always @(posedge clk) begin
    if (resetn == 0) begin
        tec_enable <= 0;
    end else if (oc_latched || power_en == 0 || ext_fault)
        tec_enable <= 0;
    else if (power_en_edge)
        tec_enable <= 1;
end
//=============================================================================


//=============================================================================
// Synchronize "async_oc" into "raw_oc"
//=============================================================================
xpm_cdc_single #
(
    .DEST_SYNC_FF   (4),
    .SRC_INPUT_REG  (0)
)
i_sync_raw_oc
(
    .src_clk  (1'b0),
    .src_in   (async_oc),
    .dest_clk (clk),
    .dest_out (raw_oc)
);
//=============================================================================


//=============================================================================
// The differential PWM that drives our TEC output current
//=============================================================================
diff_pwm # (.FREQ_HZ(FREQ_HZ), .PWM_FREQ(PWM_FREQ)) i_tec
(
    .clk            (clk),
    .resetn         (resetn),
    .output_en      (tec_enable),
    .duty_cycle     (duty_cycle),
    .pwm_a          (pwm_a),
    .pwm_b          (pwm_b),
    .controlling    (controlling)
);
//=============================================================================


endmodule