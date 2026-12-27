# Standalone CSR/FSM test: make -C test -f csr_test.mk
TEST_DIR := $(abspath $(dir $(lastword $(MAKEFILE_LIST))))
SRC_DIR := $(TEST_DIR)/../src
BUILD_DIR := $(TEST_DIR)/sim_build/csr_test
VERILATOR ?= verilator

VERILOG_SOURCES := $(addprefix $(SRC_DIR)/,pkg/fsm_ctrl_pkg.sv pkg/fsm_misc_pkg.sv \
    csr_controller.sv sram/sram.sv sram/sram_banks.sv sram/sram_logic.sv \
    datapath/fsm.sv datapath/misc.sv datapath/rx_serializer.sv datapath/rx_pattern.sv \
    datapath/tx_parallelizer.sv datapath/tx_clk_gen.sv datapath/tx_gpio.sv fsm_main.sv)
include $(TEST_DIR)/sram_models.mk
VERILOG_SOURCES += $(TEST_DIR)/csr_test.sv

.DEFAULT_GOAL := csr_test
.PHONY: csr_test
csr_test: $(BUILD_DIR)/Vcsr_test
	$<

$(BUILD_DIR)/Vcsr_test: $(VERILOG_SOURCES) $(TEST_DIR)/csr_test.mk $(TEST_DIR)/sram_models.mk
	mkdir -p $(BUILD_DIR)
	$(VERILATOR) --binary --timing --top-module csr_test --Mdir $(BUILD_DIR) \
	    -Wno-TIMESCALEMOD $(COMPILE_ARGS) $(VERILOG_SOURCES)
