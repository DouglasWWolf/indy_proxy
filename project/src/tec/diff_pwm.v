//====================================================================================
//                        ------->  Revision History  <------
//====================================================================================
//
//   Date     Who   Ver  Changes
//====================================================================================
// 12-Dec-26  DWW     1  Initial creation
//====================================================================================

/*
    This is a differential PWM generator.   There are two outputs, "pwm_a" and "pwm_b".
    Regardless of what the duty cycle of pwm_a is, the duty cycle of pwm_b is always
    "period - pwm_a".   This is useful for driving an H-bridge power stage.

    As pwm_a grows, pwm_b shrinks, and vice versa.  

    This module ensures that both pwm pulses are centered in the period so that switching 
    losses are minimized.        

    FREQ_HZ (the input clock frequency) must always be an integer multiple of PWM_FREQ
    (the desired PWM frequency).

    Assume an example PWM period of 100 clock-cycles.  A 50% duty cycle looks lile:

            |<--------- Period 1 ---------->|<--------- Period 2 ---------->|
    count   0       25              75      0       25              75      0
                     _______________                 _______________
    pwm_a   ________|               |_______________|               |________
                     _______________                 _______________
    pwm_b   ________|               |_______________|               |________



    An 80% duty cycle would look like:

            |<-------- Period 1 --------->|<-------- Period 2 --------->|
    count   0  10       40    60       90 0  10       40    60       90 0
                _______________________       _______________________
    pwm_a   ___|                       |_____|                       |___
                         _____                         _____
    pwm_b   ____________|     |_______________________|     |____________



    When output_en transitions from 0 to 1 (or when we come out of reset), we 
    don't immediately drive pwm_a/pwm_b outputs to the specified duty cycle. 
    Instead, we slowly ramp the pulse width of both outputs to minimize the
    amount of in-rush current to the H-bridge.  After the pulse-width reaches
    half of the PWM period, we start driving the actualy duty cycle specified
    by the "duty_cycle" port.
*/


module diff_pwm # (parameter FREQ_HZ=200000000, PWM_FREQ = 100000)
(
    input clk, resetn,

    // Duty cycle of pwm_a    
    input[11:0] duty_cycle,

    // If this is 0, pwm_a and pwm_b are driven to 0.
    input       output_en,

    // The PWM output signals
    output reg pwm_a, pwm_b,

    // This is asserted after the initial ramp-up is complete
    // but only while "output_en" is true
    output controlling 
);


// Determine the period of our PWM signal in clock cycles
localparam PERIOD = FREQ_HZ / PWM_FREQ;

// The width of the period counter    
localparam W = $clog2(PERIOD+1); 

// Counts up the PWM period
reg[W-1:0] period_counter;

// The duty cycle of pwm_a and pwm_b 
reg[W-1:0] duty_cycle_a, duty_cycle_b;

//=============================================================================
// This counts from 0 to PERIOD-1, then wraps back to 0.
//=============================================================================
always @(posedge clk) begin
    if (resetn == 0)
        period_counter <= 0;
    else if (period_counter == PERIOD-1)
        period_counter <= 0;
    else
        period_counter <= period_counter + 1;
end
//=============================================================================


//=============================================================================
// When we first turn on the power, we want to slowly ramp up the pulse-width
// in order to minimize the in-rush current.
//
// We increase "ramp_duty_cycle" by 1 at the end of each period until we
// reach a pulse width that is 50% of the PWM period
//=============================================================================
reg        ramp_up;
reg[W-1:0] ramp_duty_cycle;
//-----------------------------------------------------------------------------
always @(posedge clk) begin
    if (resetn == 0 || output_en == 0) begin
        ramp_up         <= 1;
        ramp_duty_cycle <= 1;
    end else if (ramp_up && period_counter == PERIOD-1) begin
        if (ramp_duty_cycle == PERIOD/2)
            ramp_up <= 0;
        else
            ramp_duty_cycle <= ramp_duty_cycle + 1;
    end
end

// "Controlling" is asserted after the ramp up is complete
assign controlling = (resetn == 1) & (output_en == 1) & (ramp_up == 0);
//=============================================================================


//=============================================================================
// "duty_cycle_a" and "duty_cycle_b" are updated at the end of each PWM period.
//=============================================================================
always @(posedge clk) begin
    if (resetn == 0 || output_en == 0) begin
        duty_cycle_a <= 0;
        duty_cycle_b <= 0;
    end
    
    else if (period_counter == PERIOD-1) begin

        if (ramp_up) begin
            duty_cycle_a <= ramp_duty_cycle;
            duty_cycle_b <= ramp_duty_cycle;
        end
    
        else if (duty_cycle > PERIOD) begin
            duty_cycle_a <= PERIOD;
            duty_cycle_b <= 0;
        end
        
        else begin
            duty_cycle_a <= duty_cycle;
            duty_cycle_b <= PERIOD - duty_cycle;
        end
    end
end
//=============================================================================


//=============================================================================
// pwm_a and pwm_b pulses are centered in the PWM period
//=============================================================================
wire[W-1:0] start_a = PERIOD/2 - duty_cycle_a / 2;
wire[W-1:0]   end_a = start_a + duty_cycle_a - 1;
wire[W-1:0] start_b = PERIOD/2 - duty_cycle_b / 2;
wire[W-1:0]   end_b = start_b + duty_cycle_b - 1;
//=============================================================================



//=============================================================================
// Drive the differential PWM outputs 
//=============================================================================
always @(posedge clk) begin
    if (resetn == 0 || output_en == 0) begin
        pwm_a <= 0;
        pwm_b <= 0;
    end
    
    else begin        
        pwm_a <= (period_counter >= start_a) && (period_counter <= end_a);
        pwm_b <= (period_counter >= start_b) && (period_counter <= end_b);
    end
end
//=============================================================================


endmodule