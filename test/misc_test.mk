# Standalone misc simulation: make -C test -f misc_test.mk
TEST_DIR := $(abspath $(dir $(lastword $(MAKEFILE_LIST))))
SRC_DIR := $(TEST_DIR)/../src
BUILD_DIR := $(TEST_DIR)/sim_build/misc_test
VERILATOR ?= verilator
SOURCES := $(SRC_DIR)/pkg/fsm_ctrl_pkg.sv $(SRC_DIR)/pkg/fsm_misc_pkg.sv \
           $(SRC_DIR)/datapath/misc.sv $(TEST_DIR)/misc_test.sv
.DEFAULT_GOAL := misc_test

.PHONY: misc_test lint
misc_test: $(BUILD_DIR)/Vmisc_test
	$<

$(BUILD_DIR)/Vmisc_test: $(SOURCES) $(TEST_DIR)/misc_test.mk
	mkdir -p $(BUILD_DIR)
	$(VERILATOR) --binary --timing --top-module misc_test --Mdir $(BUILD_DIR) \
    -Wall -Wno-EOFNEWLINE -Wno-UNUSEDPARAM $(SOURCES)

# Package parameters for the configuration memories are unused by standalone misc.
lint:
	$(VERILATOR) --lint-only --top-module misc -Wall -Wno-EOFNEWLINE -Wno-UNUSEDPARAM $(filter-out $(TEST_DIR)/misc_test.sv,$(SOURCES))
	$(VERILATOR) --lint-only --top-module misc -GCYCLE_CNT_W=24 -Wall -Wno-EOFNEWLINE -Wno-UNUSEDPARAM $(filter-out $(TEST_DIR)/misc_test.sv,$(SOURCES))
