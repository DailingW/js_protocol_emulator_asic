# Independent chip and host SPI clocks. Keep SCLK's first-pass target at
# 50 MHz; adjust this period and the SPI IO budget for the actual host.
set core_period $::env(CLOCK_PERIOD)
set spi_period 20.0
create_clock -name clk -period $core_period [get_ports clk]
create_clock -name spi_clk -period $spi_period [get_ports {ui_in[1]}]

# The four async FIFOs use synchronized Gray pointers and stable data
# behind those pointers. Bound cross-clock data paths to one period of
# the faster clock. Ordinary cross-clock hold checks have no phase basis.
# Allow paths between the asynchronous groups so the max-delay constraints
# are still enforced (including pointer bus routing and FIFO data).
set core_clock [get_clocks clk]
set spi_clock [get_clocks spi_clk]
set_clock_groups -asynchronous -allow_paths -group $core_clock -group $spi_clock
set cdc_max_delay [expr {min($core_period, $spi_period)}]
set_max_delay -ignore_clock_latency -from $core_clock -to $spi_clock $cdc_max_delay
set_max_delay -ignore_clock_latency -from $spi_clock -to $core_clock $cdc_max_delay
set_false_path -hold -from $core_clock -to $spi_clock
set_false_path -hold -from $spi_clock -to $core_clock

# External protocol inputs go only to the two-stage input synchronizers.
# Hardware reset asserts asynchronously; the local reset synchronizers
# release it in their own domains. Keep their internal paths timed.
set_false_path -from [get_ports {uio_in[*] rst_n ena}]

# Mode 0: MOSI changes while SCLK is low and is sampled on rising edges.
# MISO changes on falling edges and is sampled on the next rising edge.
set spi_io_delay [expr {$spi_period * $::env(IO_DELAY_CONSTRAINT) / 100.0}]
set spi_mosi [get_ports {ui_in[0]}]
set spi_output [get_ports {uo_out[0]}]
set_input_delay -clock $spi_clock -clock_fall -max $spi_io_delay $spi_mosi
set_input_delay -clock $spi_clock -clock_fall -min 0.0 $spi_mosi
set_output_delay -clock $spi_clock -max $spi_io_delay $spi_output
set_output_delay -clock $spi_clock -min -1.0 $spi_output

# CS_N controls the frame reset and enables the first MISO bit. The host
# keeps SCLK low for one SCLK period after asserting CS_N and after the final
# falling edge before deasserting CS_N. Use a rising-edge reference with the
# regular IO delay to budget a full cycle for setup and check recovery/removal.
set spi_cs_n [get_ports {ui_in[2]}]
set_input_delay -clock $spi_clock $spi_io_delay $spi_cs_n

# Core-clock protocol outputs and dedicated RX/TX host event pins.
set core_io_delay [expr {$core_period * $::env(IO_DELAY_CONSTRAINT) / 100.0}]
set core_outputs [get_ports {uio_out[*] uio_oe[*] uo_out[1] uo_out[2] uo_out[3] uo_out[4] uo_out[5] uo_out[6] uo_out[7]}]
set_output_delay -clock $core_clock -max $core_io_delay $core_outputs
set_output_delay -clock $core_clock -min -1.0 $core_outputs

# Drive strength, output load, and electrical constraints match LibreLane's
# base SDC. The PDK's per-pin limits also apply to the SRAM interfaces.
set inputs [get_ports {ui_in[0] ui_in[2] ui_in[3] ui_in[4] ui_in[5] ui_in[6] ui_in[7] uio_in[*] rst_n ena}]
set clock_inputs [get_ports {clk ui_in[1]}]
if {![info exists ::env(SYNTH_CLK_DRIVING_CELL)]} {
    set ::env(SYNTH_CLK_DRIVING_CELL) $::env(SYNTH_DRIVING_CELL)
}
set_driving_cell -lib_cell [lindex [split $::env(SYNTH_DRIVING_CELL) "/"] 0] \
                 -pin [lindex [split $::env(SYNTH_DRIVING_CELL) "/"] 1] $inputs
set_driving_cell -lib_cell [lindex [split $::env(SYNTH_CLK_DRIVING_CELL) "/"] 0] \
                 -pin [lindex [split $::env(SYNTH_CLK_DRIVING_CELL) "/"] 1] $clock_inputs
set_load [expr {$::env(OUTPUT_CAP_LOAD) / 1000.0}] [all_outputs]
set_max_fanout $::env(MAX_FANOUT_CONSTRAINT) [current_design]
if {[info exists ::env(MAX_TRANSITION_CONSTRAINT)]} {
    set_max_transition $::env(MAX_TRANSITION_CONSTRAINT) [current_design]
}
if {[info exists ::env(MAX_CAPACITANCE_CONSTRAINT)]} {
    set_max_capacitance $::env(MAX_CAPACITANCE_CONSTRAINT) [current_design]
}

set_clock_uncertainty $::env(CLOCK_UNCERTAINTY_CONSTRAINT) [all_clocks]
set_clock_transition $::env(CLOCK_TRANSITION_CONSTRAINT) [all_clocks]
# Reserve additional half-cycle margin for duty-cycle distortion through the
# Tiny Tapeout mux, following Prism's timing assumptions.
set_clock_uncertainty 2.5 -rise_from $spi_clock -fall_to $spi_clock
set_clock_uncertainty 2.0 -fall_from $spi_clock -rise_to $spi_clock
set_timing_derate -early [expr {1 - $::env(TIME_DERATING_CONSTRAINT) / 100.0}]
set_timing_derate -late [expr {1 + $::env(TIME_DERATING_CONSTRAINT) / 100.0}]

if {[info exists ::env(OPENLANE_SDC_IDEAL_CLOCKS)] && $::env(OPENLANE_SDC_IDEAL_CLOCKS)} {
    unset_propagated_clock [all_clocks]
} else {
    set_propagated_clock [all_clocks]
}
