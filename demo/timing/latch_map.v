// Map an active-high Yosys latch to the IHP CMOS5L standard-cell latch.
module \$_DLATCH_P_ (input E, input D, output Q);
    sg13cmos5l_dlhq_1 _TECHMAP_REPLACE_ (.GATE(E), .D(D), .Q(Q));
endmodule
