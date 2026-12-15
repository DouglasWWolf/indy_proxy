//
//
// In an implementation-only constraints file, you should have a constraint like:
//
//-------------------------------------------------------------------------------------------------------------------------
// set_property CLOCK_DELAY_GROUP chipif_clk_grp [get_nets -of_objects [get_pins -hier -filter {NAME =~ *clock_splitter/*u_bufgce_div*/O}]]
//-------------------------------------------------------------------------------------------------------------------------
//
// This will force Vivado to ensure that the two clocks that are emitted from this
// module have the same CLOCK_ROOT so that they stay in sync

module clock_splitter
(
    input clk_in,
    output clk_out_div1,
    output clk_out_div2
    
);

// Full-rate clock 
BUFGCE_DIV # (.BUFGCE_DIVIDE(1)) u_bufgce_div1 
(
    .I   (clk_in),
    .CE  (1'b1),
    .CLR (1'b0),
    .O   (clk_out_div1)
);

// Half-rate clock 
BUFGCE_DIV # (.BUFGCE_DIVIDE(2)) u_bufgce_div2
(
    .I   (clk_in),
    .CE  (1'b1),
    .CLR (1'b0),
    .O   (clk_out_div2)
);


endmodule
