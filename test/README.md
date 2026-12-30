# Sample testbench for a Tiny Tapeout project

For standalone RX/TX datapath tests and their GTKWave commands, see
[datapath/README.md](datapath/README.md).

For the latch memory programming interface, run `make -f csr_test.mk` from
this directory (Verilator). This tests the six memory banks, commit strobes,
readback, reset, access protection, and static CSR behavior. The main cocotb
test also programs both engines through their actual SPI pins. The old SRAM
smoke test and models are retained for revision 1 history in the deprecated
SRAM directory and `test/ihp_sram`.

This is a sample testbench for a Tiny Tapeout project. It uses [cocotb](https://docs.cocotb.org/en/stable/) to drive the DUT and check the outputs.
See below to get started or for more information, check the [website](https://tinytapeout.com/hdl/testing/).

## Setting up

1. Edit [Makefile](Makefile) and modify `PROJECT_SOURCES` to point to your Verilog files.
2. Edit [tb.v](tb.v) and replace `tt_um_example` with your module name.

## How to run

To run the RTL simulation:

```sh
make -B
```

To run gatelevel simulation, first harden your project and copy `../runs/wokwi/results/final/verilog/gl/{your_module_name}.v` to `gate_level_netlist.v`.

Then run:

```sh
make -B GATES=yes
```

Set `PDK_ROOT` to the directory containing `ihp-sg13cmos5l` for local gate-level
simulation. The Makefile loads both the CMOS5L standard-cell models and their
UDP definitions, along with the I/O models. The GDS action copies the netlist
to `test/gate_level_netlist.v` and expects cocotb's `test/results.xml` after the
test completes. To test another netlist locally, set `GATE_NETLIST` to its path.

If you wish to save the waveform in VCD format instead of FST format, edit tb.v to use `$dumpfile("tb.vcd");` and then run:

```sh
make -B FST=
```

This will generate `tb.vcd` instead of `tb.fst`.

## How to view the waveform file

Using GTKWave

```sh
gtkwave tb.fst tb.gtkw
```

Using Surfer

```sh
surfer tb.fst
```
