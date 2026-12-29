DEMO_DIR := $(abspath $(dir $(lastword $(MAKEFILE_LIST))))
SRC_DIR := $(DEMO_DIR)/../src
TEST_DIR := $(DEMO_DIR)/../test
SIM ?= verilator
TOPLEVEL_LANG := verilog
TOPLEVEL := tt_um_protocolemu_dailingw
COCOTB_TEST_MODULES := test_protocols
SIM_BUILD := $(DEMO_DIR)/sim_build
PROJECT_SOURCES := tt_um_protocolemu_dailingw.sv pkg/fsm_ctrl_pkg.sv pkg/fsm_misc_pkg.sv \
    csr_controller.sv spi_peripheral.sv util/async_fifo.sv \
    sram/sram.sv sram/sram_banks.sv sram/sram_logic.sv \
    datapath/fsm.sv datapath/misc.sv datapath/rx_serializer.sv datapath/rx_pattern.sv \
    datapath/tx_parallelizer.sv datapath/tx_clk_gen.sv datapath/tx_gpio.sv fsm_main.sv
VERILOG_SOURCES := $(addprefix $(SRC_DIR)/,$(PROJECT_SOURCES))
include $(TEST_DIR)/sram_models.mk
COMPILE_ARGS += --timing -Wno-fatal
export PYTHONPATH := $(DEMO_DIR):$(TEST_DIR):$(PYTHONPATH)
include $(shell cocotb-config --makefiles)/Makefile.sim
