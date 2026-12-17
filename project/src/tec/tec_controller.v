//====================================================================================
//                        ------->  Revision History  <------
//====================================================================================
//
//   Date     Who   Ver  Changes
//====================================================================================
// 15-Dec-26  DWW     1  Initial creation
//====================================================================================

/*
    This is the top-level module that controls a TEC, either manually or via a PID
    loop.
*/


module tec_controller #
(
    parameter FREQ_HZ  = 200000000,
    parameter PWM_FREQ = 100000
)
(
    (* X_INTERFACE_INFO      = "xilinx.com:signal:clock:1.0 clk CLK" *)
    (* X_INTERFACE_PARAMETER = "ASSOCIATED_RESET resetn:pid_resetn" *)
    input clk,
    input resetn,

    // This is asserted if the TEC-driver is controlling PWM
    input tec_controlling,

    // 0 = Idle, 1 = Manual, 2 = PID
    input[1:0] control_mode,
    
    // In manual mode, this is the duty cycle we drive
    input[11:0] manual_duty_cycle,

    // The measured temperature of the sensor-module
    output reg signed [17:0] sensor_temp, // Q12.6 format

    // Controls for the PID computation
    output reg          pid_start_stb,
    input               pid_complete_stb,
    input signed [17:0] pid_result, // Q12.6 format
    output reg          pid_resetn,
    output reg   [11:0] pid_duty_cycle,


    // 1 = Use external_temp_0
    // 2 = Use external_temp 1
    // 3 = Average the two external temps
    input[1:0] sensor_select,

    // These temperatures are from our temperature sensors and are in Q8.2
    input [9:0] external_temp_0, external_temp_1,
    input [1:0] external_err_0,  external_err_1,

    // Goes to the TEC-driver to tell it about fault conditions
    output ext_fault,

    // The duty cycle for the TEC-driver, clamped to a safe range
    output reg [11:0] clamped_duty_cycle
);

// All of our parameters need to be expressed in Q12.6
localparam INT_BITS  = 12;
localparam FRAC_BITS = 6;
localparam WIDTH = INT_BITS + FRAC_BITS;

// This is the number of clock cycles in a single PWM cycle
localparam CLOCKS_PER_PWM_PERIOD = FREQ_HZ / PWM_FREQ;

// The exact mid-scale of the duty-cycle
localparam DUTY_CYCLE_MIDPOINT = CLOCKS_PER_PWM_PERIOD / 2;

// We must never drive the duty-cycle at 0% or 100%, so establish the minimum
// and maximum legal duty-cycle values.
localparam FIVE_PERCENT = (CLOCKS_PER_PWM_PERIOD / 20);
localparam MIN_SAFE_DUTY = 0 + FIVE_PERCENT;
localparam MAX_SAFE_DUTY = CLOCKS_PER_PWM_PERIOD - FIVE_PERCENT;

// Possible values of the "control_mode" port
localparam MODE_MANUAL = 1;
localparam MODE_PID    = 2;

// The PID frequency is 10 Hz
localparam PID_PERIOD = (FREQ_HZ / 10);

//=============================================================================
// "duty_cycle" is either the manual duty cycle, the PID-computed duty-cycle
// or just the neutral midpoint that is neither heating nor cooling
//=============================================================================
reg signed[12:0] duty_cycle; // Not 11:0 because it needs a sign bit
//-----------------------------------------------------------------------------
always @(posedge clk) begin
    if (resetn == 0)
        duty_cycle <= DUTY_CYCLE_MIDPOINT;
    
    else if (!tec_controlling)
        duty_cycle <= DUTY_CYCLE_MIDPOINT;

    else if (control_mode == MODE_MANUAL)
        duty_cycle <= manual_duty_cycle;
        
    else if (control_mode == MODE_PID)
        duty_cycle <= pid_duty_cycle;
    
    else
        duty_cycle <= DUTY_CYCLE_MIDPOINT;
end

// Clamp the duty cycle to a safe range.  This is what we feed to the TEC driver
always @(posedge clk) begin
    if (resetn == 0)                     clamped_duty_cycle <= DUTY_CYCLE_MIDPOINT;
    else if (duty_cycle < MIN_SAFE_DUTY) clamped_duty_cycle <= MIN_SAFE_DUTY;
    else if (duty_cycle > MAX_SAFE_DUTY) clamped_duty_cycle <= MAX_SAFE_DUTY;
    else                                 clamped_duty_cycle <= duty_cycle[11:0];
end
//=============================================================================

//=============================================================================
// Here we select one of the temperature sensors (or their average) and save
// that value as "sensor_temp".   The incoming temperature sensor values are
// in Q8.2 format, and this routine converts them to the Q12.6 format that we
// use internally.
//
// Be aware that external_temp_0 and external_temp_1 need to have 64 degrees
// subtracted from them in order to be true Celsius
//=============================================================================
reg sensor_err;
//-----------------------------------------------------------------------------

always @(posedge clk) begin
    if (resetn == 0) begin
        sensor_temp <= 0;
        sensor_err  <= 1;
    end else case(sensor_select)

        // Sensor-select 0 = Invalid
        0:  begin
                sensor_temp <= 0;
                sensor_err  <= 1;
            end

        // Sensor-select 1 = Use external_temp_0 as our temperature source
        1:  begin
                sensor_temp <= (external_temp_0 - 256) << (FRAC_BITS - 2);
                sensor_err  <= (external_err_0 != 0);
            end

        // Sensor-select 2 = Use external_temp_1 as our temperature source
        2:  begin
                sensor_temp <= (external_temp_1 - 256) << (FRAC_BITS - 2);
                sensor_err  <= (external_err_1 != 0);
            end

        // Sensor-select 3 = Use the average as our temperature source
        3:  begin
                sensor_temp <= (external_temp_0 + external_temp_1 - 512) << (FRAC_BITS - 3);
                sensor_err  <= (external_err_0 != 0) | (external_err_1 != 0);
            end
    endcase

end

// Tell the TEC driver about sensor faults
assign ext_fault = (control_mode == MODE_PID) & sensor_err;
//=============================================================================


//=============================================================================
// This is our primary PID loop.   
//=============================================================================
reg[1:0] psm_state;
localparam PSM_INIT            = 0;
localparam PSM_WAIT_PID_PERIOD = 1;
localparam PSM_WAIT_PID_DONE   = 2;

reg[31:0] pid_period_ctr;
//-----------------------------------------------------------------------------
always @(posedge clk) begin

    // Counts down the PID period
    if (pid_period_ctr) pid_period_ctr <= pid_period_ctr - 1;

    // This will strobe high for a single cycle at a time
    pid_start_stb <= 0;

    if (resetn == 0) begin
        pid_duty_cycle <= DUTY_CYCLE_MIDPOINT;
        pid_resetn     <= 0;
        psm_state      <= PSM_INIT;
    end

    else case (psm_state)
        PSM_INIT:
            begin
                pid_resetn     <= 0;
                pid_duty_cycle <= DUTY_CYCLE_MIDPOINT;
                pid_period_ctr <= PID_PERIOD - 1;
                psm_state      <= PSM_WAIT_PID_PERIOD;
            end

        PSM_WAIT_PID_PERIOD:
            if (pid_period_ctr == 20)
                pid_resetn <= 1;
            else if (pid_period_ctr == 0) begin
                pid_period_ctr <= PID_PERIOD - 1;
                pid_start_stb  <= 1;
                psm_state      <= PSM_WAIT_PID_DONE;
            end

        PSM_WAIT_PID_DONE:
            if (pid_complete_stb) begin
                pid_duty_cycle <= DUTY_CYCLE_MIDPOINT + (pid_result >>> FRAC_BITS);
                psm_state      <= PSM_WAIT_PID_PERIOD;
            end

    endcase

    // If we're not in PID mode or something goes awry, force the PID
    // controller into reset
    if (control_mode != MODE_PID || !tec_controlling) begin
        psm_state <= PSM_INIT;
    end
    
end
//=============================================================================


endmodule

