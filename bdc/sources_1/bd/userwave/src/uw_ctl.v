//=============================================================================
//                   ------->  Revision History  <------
//=============================================================================
//
//   Date     Who   Ver  Changes
//=============================================================================
// 28-Mar-26  DWW     1  Initial creation
//=============================================================================

/*
    Software accessible control and status registers for the userwave system
*/

module uw_ctl # (parameter AW=8)
(
    input clk, resetn,

    // Asserting this suspends (i.e.,resets) the corresponding fetcher
    output reg       q0_suspend,
    output reg       q1_suspend, 

    // How many free UWC slots are there in the host-RAM buffer?
    input[31:0]      q0_uwc_host_free,
    input[31:0]      q1_uwc_host_free,

    // Address of the userwave buffer in host RAM
    output reg[63:0] q0_uw_host_addr,
    output reg[63:0] q1_uw_host_addr,

    // Number of userwave commands that can fit in the host-RAM buffer
    output reg[31:0] q0_uw_host_capacity,
    output reg[31:0] q1_uw_host_capacity,

    // How many UWCs has the software stuffed into the host-RAM buffer?
    output reg[63:0] q0_uwc_provided,
    output reg[63:0] q1_uwc_provided,

    // Various commands that can be sent to the userwave engine
    output reg[ 2:0] ctl_command,

    // Manual overrides for the DAC values
    output reg[ 3:0] dac_channel,
    input     [15:0] dac_value_rd,
    output reg[15:0] dac_value_wr,
    output reg       dac_write_stb,
    output reg[15:0] dac_mask,

    // Manual overrides for the switches
    output reg[5:0] switch_mask,
    output reg[5:0] manual_switches,

    // A '1' here disconnects the sensor-chips NCAP capacitor
    output disable_ncap,

    // When this is asserted, the userwave engine is halted
    input uw_halted,

    // Which input queue is the userwave engine currently using?
    input q_select,

    // These are asserted if the corresponding input queue has data ready
    // to feed to the engine
    input q0_active,
    input q1_active,

    // Strobes high any time the userwave engine reports an underflow
    input uw_underflow_stb,

    // Strobes high when the userwave engine reports a too-short UWC
    input uw_short_uwc_stb,

    // Strobes high when the fetcher detects an address alignment error
    input q0_alignment_stb,
    input q1_alignment_stb,

    // Strobes high any time the engine reports a stall on the metadata stream
    input uw_md_stall_stb,

    // This is asserted if the pa_sync pulse from the chip is alive and well
    input pa_sync_alive,

    // The metadata timestamp.  Always 0 when the engine is halted.
    input[63:0] md_timestamp,

    //-------------------- Ports related to LIQI-capture ----------------------

    // The total number of LIQI samples we want to record
    output reg[31:0] liqi_max_samples,

    // This strobes high to clear the LIQI FIFO overflow flag
    output reg       liqi_clear_ovr_stb,

    // The sampling period for capturing LIQI samples, in microseconds
    output reg[15:0] liqi_sample_period,

    // The current value of the LIQI ADC
    input     [11:0] liqi_adc,

    // The number of entries in the LIQI FIFO
    input     [31:0] liqi_fifo_count,

    // When this is asserted, the LIQI FIFO has overflowedKs
    input            liqi_fifo_ovr,

    // The FIFO where LIQI samples are stored
    input     [15:0] liqi_fifo_tdata,
    input            liqi_fifo_tvalid,
    output reg       liqi_fifo_tready,

    // This drives the resetn pin of the physical DACs
    output           dac_resetn,

    //------------------------------------------------------------------------

    //================== This is an AXI4-Lite slave interface ==================
        
    // "Specify write address"              -- Master --    -- Slave --
    input[AW-1:0]                           S_AXI_AWADDR,   
    input                                   S_AXI_AWVALID,  
    input[   2:0]                           S_AXI_AWPROT,
    output                                                  S_AXI_AWREADY,


    // "Write Data"                         -- Master --    -- Slave --
    input[31:0]                             S_AXI_WDATA,      
    input                                   S_AXI_WVALID,
    input[ 3:0]                             S_AXI_WSTRB,
    output                                                  S_AXI_WREADY,

    // "Send Write Response"                -- Master --    -- Slave --
    output[1:0]                                             S_AXI_BRESP,
    output                                                  S_AXI_BVALID,
    input                                   S_AXI_BREADY,

    // "Specify read address"               -- Master --    -- Slave --
    input[AW-1:0]                           S_AXI_ARADDR,     
    input[   2:0]                           S_AXI_ARPROT,     
    input                                   S_AXI_ARVALID,
    output                                                  S_AXI_ARREADY,

    // "Read data back to master"           -- Master --    -- Slave --
    output[31:0]                                            S_AXI_RDATA,
    output                                                  S_AXI_RVALID,
    output[ 1:0]                                            S_AXI_RRESP,
    input                                   S_AXI_RREADY
    //==========================================================================
);  

//=========================  AXI Register Map  =============================
/*
    @register Control command for the userwave engine
    @rdesc --------------------------------
    @rdesc 0 = Request a halt    (unsafe)
    @rdesc 1 = Request a halt    (safe)
    @rdesc 2 = Run input queue 0 (safe)
    @rdesc 3 = Run input queue 1 (safe)
    @rdesc 4 = Run input queue 0 (unsafe)
    @rdesc 5 = Run input queue 1 (unsafe)
    @rdesc --------------------------------
    @rdesc Starting a run on a suspended input queue will immediately
    @rdesc cause an undeflow error.  Un-suspend the queue before issuing
    @rdesc a run command for that queue
   
*/

localparam CTL_REQ_UNSAFE_HALT   = 0;
localparam CTL_REQ_SAFE_HALT     = 1;
localparam CTL_REQ_SAFE_RUN_Q0   = 2;
localparam CTL_REQ_SAFE_RUN_Q1   = 3;
localparam CTL_REQ_UNSAFE_RUN_Q0 = 4;
localparam CTL_REQ_UNSAFE_RUN_Q1 = 5;


localparam REG_CTL_COMMAND = 0;

/*
    @register Userwave engine error flags
    @field underflow     1 0 W1C 0  Userwave host-RAM buffer is empty
    @field short_uwc     1 1 W1C 0  UWC with duration less than 4 detected
    @field q0_alignment  1 2 W1C 0  Memory misalignment detected on queue 0
    @field q1_alignment  1 3 W1C 0  Memory misalignment detected on queue 1
    @field md_stall      1 4 W1C 0  Stall detected on metadata stream 
    @field pa_sync_fail  1 5 W1C 0  No pa_sync detected from sensor-chip   
*/
localparam REG_ERRORS = 1;

/*
    @register Userwave engine status flags
    @rtype RO
    @field halted    1 0 RO 0 Userwave engine is halted
    @field queue     1 1 RO 0 Which input queue is selected?
    @field q0_active 1 2 RO 0 Does queue 0 have data ready to feed?
    @field q1_active 1 3 RO 0 Does queue 1 have data ready to feed?
*/
localparam REG_STATUS = 2;

/*
    @register The DAC channel (0 thru 15) to be read/written with UW_DAC_VALUE
*/
localparam REG_DAC_CHANNEL = 3;

/*
    @register  - Read:  Returns the DAC value of the channel specified by UW_DAC_CHANNEL
    @rdesc     - Write: Writes a new values to the channel specified by UW_DAC_CHANNEL.
    @rdesc     -        When writing a value to a DAC channel, the corresponding bit in
    @rdesc     -        UW_DAC_MASK is automatically set to 1.
*/
localparam REG_DAC_VALUE = 4;

/*
    @register A 1 in any bit means the corresponding DAC channel is manually controlled.
*/
localparam REG_DAC_MASK = 5;

/*
    @register 1 = enable  the sensor-chip NCAP capacitor
    @rdesc    0 = disable the sensor-chip NCAP capacitor
*/
localparam REG_ENABLE_NCAP = 6;

/*
    @register The metadata timestamp.  Always 0 when the engine is halted.
    @rsize 64
    @rname REG_TIMESTAMP
    @rtype ro
*/
localparam REG_TIMESTAMP_H = 7;
localparam REG_TIMESTAMP_L = 8;


/*
    @register A 1 in any bit means that the corresponding switch is manually overridden
    @field liq_sw     1 0 RW 0 liq_sw
    @field vpretop_sw 1 1 RW 0 vpretop_sw
    @field vprebot_sw 1 2 RW 0 vprebot_sw
    @field refp_sw    1 3 RW 0 refp_sw
    @field refn_sw    1 4 RW 0 refn_sw
    @field glb_pre_sw 1 5 RW 0 glb_pre_sw                   
*/
localparam REG_SWITCH_MASK = 9;


/*
    @register Override values for the switches
    @field liq_sw     1 0 RW 0 liq_sw         
    @field vpretop_sw 1 1 RW 0 vpretop_sw    
    @field vprebot_sw 1 2 RW 0 vprebot_sw      
    @field refp_sw    1 3 RW 0 refp_sw           
    @field refn_sw    1 4 RW 0 refn_sw                  
    @field glb_pre_sw 1 5 RW 0 glb_pre_sw                   
*/
localparam REG_MANUAL_SWITCHES = 10;

/*
    @register If this is 1, sensor module is generating PA_SYNC
*/
localparam REG_PA_SYNC_ALIVE = 11;

/*
    @register Suspend userwave input queue 0, holding it in reset
    @rdesc    0 = Not suspended, 1 = suspended.
    @rdesc    A queue should be in the suspended state while
    @rdesc    it's being configured
*/
localparam REG_Q0_SUSPEND = 16;


/*
    @register Userwave input queue 0: address of buffer in host-RAM
    @rsize 64
    @rname REG_Q0_HOST_ADDR
*/
localparam REG_Q0_HOST_ADDR_H = 17;
localparam REG_Q0_HOST_ADDR_L = 18;

/*
    @register Userwave input queue 0: capacity of host-RAM buffer
    @reg      This value is measured in UWC.  1 UWC is 64 bytes wide.
*/
localparam REG_Q0_HOST_CAPACITY = 19;


/*
    @register Userwave input queue 0: the number of UWC that have been
    @rdesc    written into the queue since the userwave began
    @rsize 64
    @rname REG_Q0_UWC_PROVIDED
*/
localparam REG_Q0_UWC_PROVIDED_H = 20;
localparam REG_Q0_UWC_PROVIDED_L = 21;

/*
    @register Userwave input queue 0: amount of free space in the host RAM buffer.
    @rdesc    This value is measured in UWC.  1 UWC is 64 bytes
    @rtype    ro
*/
localparam REG_Q0_UWC_HOST_FREE = 22;



/*
    @register Suspend userwave input queue 1, holding it in reset
    @rdesc    0 = Not suspended, 1 = suspended.
    @rdesc    A queue should be in the suspended state while
    @rdesc    it's being configured
*/
localparam REG_Q1_SUSPEND = 32;

/*
    @register Userwave input queue 1: address of buffer in host-RAM
    @rsize 64
    @rname REG_Q1_HOST_ADDR
*/
localparam REG_Q1_HOST_ADDR_H = 33;
localparam REG_Q1_HOST_ADDR_L = 34;


/*
    @register Userwave input queue 1: capacity of host-RAM buffer
    @reg      This value is measured in UWC.  1 UWC is 64 bytes wide.
*/
localparam REG_Q1_HOST_CAPACITY = 35;


/*
    @register Userwave input queue 1: the number of UWC that have been
    @rdesc    written into the queue since the userwave began
    @rsize 64
    @rname REG_Q1_UWC_PROVIDED
*/
localparam REG_Q1_UWC_PROVIDED_H = 36;
localparam REG_Q1_UWC_PROVIDED_L = 37;


/*
    @register Userwave input queue 0: amount of free space in the host RAM buffer.
    @rdesc    This value is measured in UWC.  1 UWC is 64 bytes
    @rtype    ro
*/
localparam REG_Q1_UWC_HOST_FREE = 38;

/*
    @register The maximum number of ADC samples to take during a LIQI capture
*/
localparam REG_LIQI_MAX_SAMPLES = 48;

/*
    @register the LIQI sampling period, in microseconds
*/
localparam REG_LIQI_SAMPLE_PERIOD = 49;

/*
    @register The current value of the LIQI ADC
    @rtype    RO
*/
localparam REG_LIQI_ADC = 50;

/*
    @register The LIQI FIFO.   Returns 0xFFFF if FIFO is empty
    @rtype    RO
*/
localparam REG_LIQI_FIFO = 51;

/*
    @register The number of entries in the LIQI FIFO
    @rtype    RO
*/
localparam REG_LIQI_FIFO_COUNT = 52;

/*
    @register This is 1 if the LIQI FIFO has overflowed.
    @rtype    W1C
*/
localparam REG_LIQI_FIFO_OVR = 53;

//==========================================================================


//==========================================================================
// Errors that can be reported in the error register
//==========================================================================
localparam ERR_UNDERFLOW = 0;
localparam ERR_SHORT_UWC = 1;
localparam ERR_Q0_ALIGN  = 2;
localparam ERR_Q1_ALIGN  = 3;
localparam ERR_MD_STALL  = 4;
localparam ERR_PA_SYNC   = 5;
//==========================================================================


//==========================================================================
// We'll communicate with the AXI4-Lite Slave core with these signals.
//==========================================================================
// AXI Slave Handler Interface for write requests
wire[  31:0]  ashi_windx;     // Input   Write register-index
wire[AW-1:0]  ashi_waddr;     // Input:  Write-address
wire[  31:0]  ashi_wdata;     // Input:  Write-data
wire          ashi_write;     // Input:  1 = Handle a write request
reg [   1:0]  ashi_wresp;     // Output: Write-response (OKAY, DECERR, SLVERR)
wire          ashi_widle;     // Output: 1 = Write state machine is idle

// AXI Slave Handler Interface for read requests
wire[  31:0]  ashi_rindx;     // Input   Read register-index
wire[AW-1:0]  ashi_raddr;     // Input:  Read-address
wire          ashi_read;      // Input:  1 = Handle a read request
reg [  31:0]  ashi_rdata;     // Output: Read data
reg [   1:0]  ashi_rresp;     // Output: Read-response (OKAY, DECERR, SLVERR);
wire          ashi_ridle;     // Output: 1 = Read state machine is idle
//==========================================================================

// The state of the state-machines that handle AXI4-Lite read and AXI4-Lite write
reg ashi_write_state, ashi_read_state;

// The AXI4 slave state machines are idle when in state 0 and their "start" signals are low
assign ashi_widle = (ashi_write == 0) && (ashi_write_state == 0);
assign ashi_ridle = (ashi_read  == 0) && (ashi_read_state  == 0);
   
// These are the valid values for ashi_rresp and ashi_wresp
localparam OKAY   = 0;
localparam SLVERR = 2;
localparam DECERR = 3;

// A '1' in "enable_encap" writes a 0 to "disable_ncap"
reg enable_ncap;
assign disable_ncap = !enable_ncap;

reg[31:0] userwave_errors;

// The high 32-bits of "uwc_provided"
reg[31:0] q0_uwc_provided_h, q1_uwc_provided_h;

// The lower 32-bits of the most recently read md_timestamp.
reg[31:0] md_timestamp_l;

// When we're in reset, hold the DACs in reset
assign dac_resetn = resetn;

//==========================================================================
// This state machine handles AXI4-Lite write requests
//==========================================================================
always @(posedge clk) begin

    // These strobe high for a single cycle at a time
    dac_write_stb      <= 0;
    liqi_clear_ovr_stb <= 0;

    // If we're in reset, initialize important registers
    if (resetn == 0) begin
        ashi_write_state    <= 0;

        q0_uw_host_addr     <= 64'h1_0000_0000;
        q0_uw_host_capacity <= 32'h0_8000_0000;
        q0_suspend          <= 1;

        q1_uw_host_addr     <= 64'h1_8000_0000;
        q1_uw_host_capacity <= 32'h0_8000_0000;
        q1_suspend          <= 1;

        userwave_errors     <= 0;
        ctl_command         <= 0;
        dac_mask            <= 0;
        enable_ncap         <= 0;

        liqi_max_samples    <= 8192;
        liqi_sample_period  <= 2;

        switch_mask         <= 0;
        manual_switches     <= 0;
    end

    // Otherwise, we're not in reset...
    else case (ashi_write_state) 
        
        // If an AXI write-request has occured...
        0:  if (ashi_write) begin
       
                // Assume for the moment that the result will be OKAY
                ashi_wresp <= OKAY;              

                // ashi_windex = index of register to be written
                case (ashi_windx)
                    REG_CTL_COMMAND:        ctl_command     <= ashi_wdata;
                    REG_DAC_CHANNEL:        dac_channel     <= ashi_wdata;
                    REG_DAC_MASK:           dac_mask        <= ashi_wdata;
                    REG_DAC_VALUE:          begin
                                                 dac_value_wr  <= ashi_wdata;
                                                 dac_write_stb <= 1;
                                                 dac_mask      <= dac_mask | (1 << dac_channel);
                                            end 
                   
                    REG_ENABLE_NCAP:        enable_ncap     <= ashi_wdata;
                    REG_ERRORS:             userwave_errors <= userwave_errors & ~ashi_wdata;

                    REG_Q0_SUSPEND:                         q0_suspend             <= ashi_wdata[0];
                    REG_Q0_UWC_PROVIDED_H:                  q0_uwc_provided_h      <= ashi_wdata;
                    REG_Q0_UWC_PROVIDED_L:                  q0_uwc_provided        <= {q0_uwc_provided_h, ashi_wdata};
                    REG_Q0_HOST_ADDR_H:     if (q0_suspend) q0_uw_host_addr[63:32] <= ashi_wdata;
                    REG_Q0_HOST_ADDR_L:     if (q0_suspend) q0_uw_host_addr[31:00] <= ashi_wdata;
                    REG_Q0_HOST_CAPACITY:   if (q0_suspend) q0_uw_host_capacity    <= ashi_wdata;

                    REG_Q1_SUSPEND:                         q1_suspend             <= ashi_wdata[0];
                    REG_Q1_UWC_PROVIDED_H:                  q1_uwc_provided_h      <= ashi_wdata;
                    REG_Q1_UWC_PROVIDED_L:                  q1_uwc_provided        <= {q1_uwc_provided_h, ashi_wdata};
                    REG_Q1_HOST_ADDR_H:     if (q1_suspend) q1_uw_host_addr[63:32] <= ashi_wdata;
                    REG_Q1_HOST_ADDR_L:     if (q1_suspend) q1_uw_host_addr[31:00] <= ashi_wdata;
                    REG_Q1_HOST_CAPACITY:   if (q1_suspend) q1_uw_host_capacity    <= ashi_wdata;

                    REG_LIQI_MAX_SAMPLES:   liqi_max_samples   <= ashi_wdata;
                    REG_LIQI_SAMPLE_PERIOD: liqi_sample_period <= ashi_wdata;
                    REG_LIQI_FIFO_OVR:      liqi_clear_ovr_stb <= ashi_wdata[0];

                    REG_SWITCH_MASK:        switch_mask        <= ashi_wdata;
                    REG_MANUAL_SWITCHES:    manual_switches    <= ashi_wdata;

                    // Writes to any other register are a decode-error
                    default: ashi_wresp <= DECERR;
                endcase
            end

        // Dummy state, doesn't do anything
        1: ashi_write_state <= 0;

    endcase

    // Record error strobes when they happen
    if (uw_underflow_stb) userwave_errors[ERR_UNDERFLOW] <= 1;
    if (uw_short_uwc_stb) userwave_errors[ERR_SHORT_UWC] <= 1;
    if (q0_alignment_stb) userwave_errors[ERR_Q0_ALIGN ] <= 1;
    if (q1_alignment_stb) userwave_errors[ERR_Q1_ALIGN ] <= 1;
    if (uw_md_stall_stb ) userwave_errors[ERR_MD_STALL ] <= 1;

    // We only record a PA_SYNC failure if pa_sync fails while
    // a userwave is running
    if (!pa_sync_alive & !uw_halted)
        userwave_errors[ERR_PA_SYNC  ] <= 1;

end
//==========================================================================

  

//==========================================================================
// World's simplest state machine for handling AXI4-Lite read requests
//==========================================================================
always @(posedge clk) begin

    // This strobes high for a single cycle at a time
    liqi_fifo_tready <= 0;

    // If we're in reset, initialize important registers
    if (resetn == 0) begin
        ashi_read_state <= 0;
    end

    // If we're not in reset, and a read-request has occured...        
    else if (ashi_read) begin
   
        // Assume for the moment that the result will be OKAY
        ashi_rresp <= OKAY;              
        
        // ashi_rindex = index of register to be read
        case (ashi_rindx)

            REG_PA_SYNC_ALIVE:      ashi_rdata <= pa_sync_alive;
            REG_CTL_COMMAND:        ashi_rdata <= ctl_command;
            REG_ERRORS:             ashi_rdata <= userwave_errors;
            REG_STATUS:             ashi_rdata <= {
                                                    q1_active,
                                                    q0_active,
                                                    q_select,
                                                    uw_halted
                                                  };
            
            REG_ENABLE_NCAP:        ashi_rdata <= enable_ncap;

            REG_DAC_CHANNEL:        ashi_rdata <= dac_channel;
            REG_DAC_VALUE:          ashi_rdata <= dac_value_rd;
            REG_DAC_MASK:           ashi_rdata <= dac_mask;

            REG_Q0_SUSPEND:         ashi_rdata <= q0_suspend;
            REG_Q0_HOST_ADDR_H:     ashi_rdata <= q0_uw_host_addr[63:32];
            REG_Q0_HOST_ADDR_L:     ashi_rdata <= q0_uw_host_addr[31:00];
            REG_Q0_HOST_CAPACITY:   ashi_rdata <= q0_uw_host_capacity;
            REG_Q0_UWC_PROVIDED_H:  ashi_rdata <= q0_uwc_provided[63:32];
            REG_Q0_UWC_PROVIDED_L:  ashi_rdata <= q0_uwc_provided[31:00];
            REG_Q0_UWC_HOST_FREE:   ashi_rdata <= q0_uwc_host_free;

            REG_Q1_SUSPEND:         ashi_rdata <= q1_suspend;
            REG_Q1_HOST_ADDR_H:     ashi_rdata <= q1_uw_host_addr[63:32];
            REG_Q1_HOST_ADDR_L:     ashi_rdata <= q1_uw_host_addr[31:00];
            REG_Q1_HOST_CAPACITY:   ashi_rdata <= q1_uw_host_capacity;
            REG_Q1_UWC_PROVIDED_H:  ashi_rdata <= q1_uwc_provided[63:32];
            REG_Q1_UWC_PROVIDED_L:  ashi_rdata <= q1_uwc_provided[31:00];
            REG_Q1_UWC_HOST_FREE:   ashi_rdata <= q1_uwc_host_free;

            REG_TIMESTAMP_H:        begin
                                        ashi_rdata     <= md_timestamp[63:32];
                                        md_timestamp_l <= md_timestamp[31:0];
                                    end
            REG_TIMESTAMP_L:        ashi_rdata <= md_timestamp_l;

            REG_LIQI_MAX_SAMPLES:   ashi_rdata <= liqi_max_samples;
            REG_LIQI_SAMPLE_PERIOD: ashi_rdata <= liqi_sample_period;
            REG_LIQI_ADC:           ashi_rdata <= liqi_adc;
            REG_LIQI_FIFO_COUNT:    ashi_rdata <= liqi_fifo_count;
            REG_LIQI_FIFO_OVR:      ashi_rdata <= liqi_fifo_ovr;

            REG_LIQI_FIFO:
                if (liqi_fifo_tvalid) begin
                    ashi_rdata       <= liqi_fifo_tdata;
                    liqi_fifo_tready <= 1;
                end else begin
                    ashi_rdata <= 16'hFFFF;
                end

            REG_SWITCH_MASK:        ashi_rdata <= switch_mask;
            REG_MANUAL_SWITCHES:    ashi_rdata <= manual_switches;

            // Reads of any other register are a decode-error
            default: ashi_rresp <= DECERR;

        endcase
    end
end
//==========================================================================



//==========================================================================
// This connects us to an AXI4-Lite slave core
//==========================================================================
axi4_lite_slave#(.AW(AW)) i_axi4lite_slave
(
    .clk            (clk),
    .resetn         (resetn),
    
    // AXI AW channel
    .AXI_AWADDR     (S_AXI_AWADDR),
    .AXI_AWPROT     (S_AXI_AWPROT),
    .AXI_AWVALID    (S_AXI_AWVALID),   
    .AXI_AWREADY    (S_AXI_AWREADY),
    
    // AXI W channel
    .AXI_WDATA      (S_AXI_WDATA),
    .AXI_WVALID     (S_AXI_WVALID),
    .AXI_WSTRB      (S_AXI_WSTRB),
    .AXI_WREADY     (S_AXI_WREADY),

    // AXI B channel
    .AXI_BRESP      (S_AXI_BRESP),
    .AXI_BVALID     (S_AXI_BVALID),
    .AXI_BREADY     (S_AXI_BREADY),

    // AXI AR channel
    .AXI_ARADDR     (S_AXI_ARADDR), 
    .AXI_ARPROT     (S_AXI_ARPROT),
    .AXI_ARVALID    (S_AXI_ARVALID),
    .AXI_ARREADY    (S_AXI_ARREADY),

    // AXI R channel
    .AXI_RDATA      (S_AXI_RDATA),
    .AXI_RVALID     (S_AXI_RVALID),
    .AXI_RRESP      (S_AXI_RRESP),
    .AXI_RREADY     (S_AXI_RREADY),

    // ASHI write-request registers
    .ASHI_WADDR     (ashi_waddr),
    .ASHI_WINDX     (ashi_windx),
    .ASHI_WDATA     (ashi_wdata),
    .ASHI_WRITE     (ashi_write),
    .ASHI_WRESP     (ashi_wresp),
    .ASHI_WIDLE     (ashi_widle),

    // ASHI read registers
    .ASHI_RADDR     (ashi_raddr),
    .ASHI_RINDX     (ashi_rindx),
    .ASHI_RDATA     (ashi_rdata),
    .ASHI_READ      (ashi_read ),
    .ASHI_RRESP     (ashi_rresp),
    .ASHI_RIDLE     (ashi_ridle)
);
//==========================================================================



endmodule
