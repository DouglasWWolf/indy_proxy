module pid #
(
    parameter integer INT_BITS    = 12,    // Signed integer bits (includes sign bit)
    parameter integer FRAC_BITS   = 6      // Fractional bits (default: Q12.6 -> 18-bit)
)
(
    input  wire                                  clk,
    input  wire                                  resetn,
    input  wire                                  start_stb,     // Single-cycle trigger (ignored when busy)
    input  wire signed [INT_BITS+FRAC_BITS-1:0]  setpoint,      // Q(INT_BITS).(FRAC_BITS)
    input  wire signed [INT_BITS+FRAC_BITS-1:0]  measured,      // Q(INT_BITS).(FRAC_BITS)
    input  wire signed [INT_BITS+FRAC_BITS-1:0]  kp,            // Q(INT_BITS).(FRAC_BITS)
    input  wire signed [INT_BITS+FRAC_BITS-1:0]  ki,            // Q(INT_BITS).(FRAC_BITS)
    input  wire signed [INT_BITS+FRAC_BITS-1:0]  kd,            // Q(INT_BITS).(FRAC_BITS)
    input  wire signed [INT_BITS-1:0]            out_max,       // Signed integer upper limit
    input  wire signed [INT_BITS-1:0]            out_min,       // Signed integer lower limit
    output reg  signed [INT_BITS+FRAC_BITS-1:0]  u_out,         // Q(INT_BITS).(FRAC_BITS)
    output reg                                   out_valid_stb, // Pulses high for 1 clk when u_out updates
    output wire                                  busy           // High while pipeline is computing (3 cycles)
);

// =========================================================================
// Derived Fixed-Point Widths & Signed Constants
// =========================================================================
localparam integer WIDTH      = INT_BITS + FRAC_BITS;
localparam integer ERR_WIDTH  = WIDTH + 1;        // +1 bit for subtraction borrow/carry
localparam integer PROD_WIDTH = 2 * WIDTH;        // Product & integrator width (e.g., Q24.12)
localparam integer CAND_WIDTH = PROD_WIDTH + 1;   // +1 bit for integrator addition
localparam integer SUM_WIDTH  = PROD_WIDTH + 2;   // +2 bits for 3-term sum (P + I + D)
localparam integer SHFT_WIDTH = SUM_WIDTH - FRAC_BITS;

// Output Q(INT).(FRAC) full-scale signed bounds (for error saturation)
localparam signed [WIDTH-1:0]      MAX_VAL = {1'b0, {(WIDTH-1){1'b1}}};
localparam signed [WIDTH-1:0]      MIN_VAL = {1'b1, {(WIDTH-1){1'b0}}};

// Widened error thresholds for clean signed comparisons
localparam signed [ERR_WIDTH-1:0]  ERR_MAX_EXT  = MAX_VAL;
localparam signed [ERR_WIDTH-1:0]  ERR_MIN_EXT  = MIN_VAL;

// =========================================================================
// Saturating Arithmetic Helper Functions
// =========================================================================
function signed [WIDTH-1:0] sat_err(input signed [ERR_WIDTH-1:0] val);
    begin
        if (val > ERR_MAX_EXT)
            sat_err = MAX_VAL;
        else if (val < ERR_MIN_EXT)
            sat_err = MIN_VAL;
        else
            sat_err = $signed(val[WIDTH-1:0]);
    end
endfunction

function signed [PROD_WIDTH-1:0] sat_acc
(
    input signed [CAND_WIDTH-1:0] val,
    input signed [CAND_WIDTH-1:0] lim_max_ext,
    input signed [CAND_WIDTH-1:0] lim_min_ext
);
    begin
        if (val > lim_max_ext)
            sat_acc = $signed(lim_max_ext[PROD_WIDTH-1:0]);
        else if (val < lim_min_ext)
            sat_acc = $signed(lim_min_ext[PROD_WIDTH-1:0]);
        else
            sat_acc = $signed(val[PROD_WIDTH-1:0]);
    end
endfunction

// =========================================================================
// Pipeline Handshake Guard
// =========================================================================
reg vld_s1, vld_s2, vld_s3;
assign busy = vld_s1 | vld_s2 | vld_s3;
wire accept_sample = start_stb && !busy;

// =========================================================================
// STAGE 1: Error & Delta-Error Subtraction + Startup Kick Suppression
// =========================================================================
wire signed [ERR_WIDTH-1:0] err_sub   = $signed(setpoint) - $signed(measured);
wire signed [WIDTH-1:0]     err_s1_c  = sat_err(err_sub);

reg                         first_sample;
reg  signed [WIDTH-1:0]     err_prev;
wire signed [ERR_WIDTH-1:0] derr_sub  = $signed(err_s1_c) - $signed(err_prev);
wire signed [WIDTH-1:0]     derr_s1_c = first_sample ? 0 : sat_err(derr_sub);

reg  signed [WIDTH-1:0]     err_r;
reg  signed [WIDTH-1:0]     derr_r;
reg  signed [WIDTH-1:0]     kp_r, ki_r, kd_r;
reg  signed [INT_BITS-1:0]  out_max_r, out_min_r;

always @(posedge clk) begin
    if (!resetn) begin
        vld_s1       <= 1'b0;
        first_sample <= 1'b1;
        err_prev     <= 0;
        err_r        <= 0;
        derr_r       <= 0;
        kp_r         <= 0;
        ki_r         <= 0;
        kd_r         <= 0;
        out_max_r    <= 0;
        out_min_r    <= 0;
    end else begin
        vld_s1 <= accept_sample;
        if (accept_sample) begin
            first_sample <= 1'b0;
            err_prev     <= err_s1_c;
            err_r        <= err_s1_c;
            derr_r       <= derr_s1_c;
            kp_r         <= kp;
            ki_r         <= ki;
            kd_r         <= kd;
            out_max_r    <= out_max;
            out_min_r    <= out_min;
        end
    end
end

// Derived dynamic output and integrator bounds (latched per sample in Stage 1)
wire signed [WIDTH-1:0]      out_max_base = out_max_r;
wire signed [WIDTH-1:0]      out_min_base = out_min_r;
wire signed [WIDTH-1:0]      out_max_q    = out_max_base <<< FRAC_BITS;
wire signed [WIDTH-1:0]      out_min_q    = out_min_base <<< FRAC_BITS;

wire signed [PROD_WIDTH-1:0] out_max_prod = out_max_q;
wire signed [PROD_WIDTH-1:0] out_min_prod = out_min_q;
wire signed [PROD_WIDTH-1:0] i_max        = out_max_prod <<< FRAC_BITS;
wire signed [PROD_WIDTH-1:0] i_min        = out_min_prod <<< FRAC_BITS;

wire signed [CAND_WIDTH-1:0] i_max_ext    = i_max;
wire signed [CAND_WIDTH-1:0] i_min_ext    = i_min;
wire signed [SHFT_WIDTH-1:0] out_max_shft = out_max_q;
wire signed [SHFT_WIDTH-1:0] out_min_shft = out_min_q;

// =========================================================================
// STAGE 2: Parallel DSP Multiplies (WIDTH x WIDTH -> PROD_WIDTH)
// =========================================================================
reg  signed [PROD_WIDTH-1:0] p_prod_r;
reg  signed [PROD_WIDTH-1:0] i_prod_r;
reg  signed [PROD_WIDTH-1:0] d_prod_r;

always @(posedge clk) begin
    if (!resetn) begin
        vld_s2   <= 1'b0;
        p_prod_r <= 0;
        i_prod_r <= 0;
        d_prod_r <= 0;
    end else begin
        vld_s2 <= vld_s1;
        if (vld_s1) begin
            p_prod_r <= kp_r * err_r;
            i_prod_r <= ki_r * err_r;
            d_prod_r <= kd_r * derr_r;
        end
    end
end

// =========================================================================
// STAGE 3: Candidate Integrator & 3-Term Summation (Unclamped Shift)
// =========================================================================
reg  signed [PROD_WIDTH-1:0] i_acc; // Updated in Stage 4

wire signed [CAND_WIDTH-1:0] i_cand_wide     = $signed(i_acc) + $signed(i_prod_r);
wire signed [PROD_WIDTH-1:0] i_cand_c        = sat_acc(i_cand_wide, i_max_ext, i_min_ext);

wire signed [SUM_WIDTH-1:0]  u_sum_wide      = $signed(p_prod_r) + $signed(i_cand_c) + $signed(d_prod_r);
wire signed [SUM_WIDTH-1:0]  u_sum_shft_full = u_sum_wide >>> FRAC_BITS;

// Track sign of actual integrator increment (handles both ki > 0 and ki < 0)
wire i_inc_pos_c       = !i_prod_r[PROD_WIDTH-1] && (i_prod_r != 0);
wire i_inc_neg_c       =  i_prod_r[PROD_WIDTH-1];
wire i_out_of_bounds_c = (i_acc > i_max) || (i_acc < i_min);

reg  signed [PROD_WIDTH-1:0] i_cand_r;
reg  signed [SHFT_WIDTH-1:0] u_sum_shft_r;
reg                          i_inc_pos_r;
reg                          i_inc_neg_r;
reg                          i_out_of_bounds_r;

always @(posedge clk) begin
    if (!resetn) begin
        vld_s3            <= 1'b0;
        i_cand_r          <= 0;
        u_sum_shft_r      <= {SHFT_WIDTH{1'b0}};
        i_inc_pos_r       <= 1'b0;
        i_inc_neg_r       <= 1'b0;
        i_out_of_bounds_r <= 1'b0;
    end else begin
        vld_s3 <= vld_s2;
        if (vld_s2) begin
            i_cand_r          <= i_cand_c;
            u_sum_shft_r      <= $signed(u_sum_shft_full[SHFT_WIDTH-1:0]);
            i_inc_pos_r       <= i_inc_pos_c;
            i_inc_neg_r       <= i_inc_neg_c;
            i_out_of_bounds_r <= i_out_of_bounds_c;
        end
    end
end

// =========================================================================
// STAGE 4: Full-Range Output Clamping & Dynamic Anti-Windup Commit
// =========================================================================
wire sat_high        = (u_sum_shft_r > out_max_shft);
wire sat_low         = (u_sum_shft_r < out_min_shft);
wire hold_integrator = !i_out_of_bounds_r && ((sat_high && i_inc_pos_r) || (sat_low && i_inc_neg_r));

wire signed [WIDTH-1:0] u_clamped_c = sat_high ? out_max_q :
                                      sat_low  ? out_min_q :
                                                 $signed(u_sum_shft_r[WIDTH-1:0]);

always @(posedge clk) begin
    if (!resetn) begin
        i_acc     <= 0;
        u_out     <= 0;
        out_valid_stb <= 1'b0;
    end else begin
        out_valid_stb <= vld_s3;
        if (vld_s3) begin
            u_out <= u_clamped_c;
            if (!hold_integrator)
                i_acc <= i_cand_r;
        end
    end
end

endmodule
