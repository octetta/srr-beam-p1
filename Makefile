CC        ?= cc
CFLAGS    ?= -std=c99 -O2 -Wall -Wextra -Wpedantic
DEPFLAGS   = -MMD -MP
BUILD      = build

SRR_DIR   ?= ../srr
LUX_DIR   ?= ../lux

WEB_PORT  ?= 4001
SID_PORT  ?= 8888
SID_CLOCK ?= --ntsc
PORT      ?= /dev/ttyUSB0
BAUD      ?= 115200

EMU_INC    = -Iemu -Iemu/vendor/srr/include -Iemu/vendor/srr/include/srr -Iemu/vendor/miniaudio
EMU_OBJS   = $(BUILD)/sid_dsp.o $(BUILD)/sid_audio.o $(BUILD)/miniaudio.o
SRR_SRCS   = emu/vendor/srr/src/srr_wire.c emu/vendor/srr/src/srr_udp.c emu/vendor/srr/src/srr_serial.c

.DEFAULT_GOAL := help

.PHONY: help all emu sid-emu sid-emu-pal sid-emu-p1 test web web-emu web-serial sync-deps clean

help: ## Show all Makefile targets
	@echo "srr-beam-p1 — Parallax Propeller P1 (SIDcog) & miniaudio SID + Elixir/BEAM"
	@echo ""
	@echo "Defaults chosen to run alongside srr-beam-avr (:4000, /dev/ttyACM0):"
	@echo "  WEB_PORT=$(WEB_PORT)  SID_PORT=$(SID_PORT)  PORT=$(PORT)  BAUD=$(BAUD)"
	@echo ""
	@grep -E '^[a-zA-Z0-9_-]+:.*?## ' $(MAKEFILE_LIST) | \
		awk 'BEGIN {FS = ":.*?## "}; {printf "  \033[36m%-16s\033[0m %s\n", $$1, $$2}'

all: emu ## Build local miniaudio SID emulator (build/sid_emu)

$(BUILD):
	mkdir -p $(BUILD)

$(BUILD)/sid_dsp.o: emu/sid_dsp.c | $(BUILD)
	$(CC) $(CFLAGS) $(DEPFLAGS) -Iemu -c $< -o $@

$(BUILD)/sid_audio.o: emu/sid_audio.c | $(BUILD)
	$(CC) $(CFLAGS) $(DEPFLAGS) -Iemu -Iemu/vendor/miniaudio -c $< -o $@

$(BUILD)/miniaudio.o: emu/miniaudio_impl.c | $(BUILD)
	$(CC) -std=c99 -O2 $(DEPFLAGS) -Iemu/vendor/miniaudio -c $< -o $@

$(BUILD)/sid_emu: emu/sid_emu.c $(EMU_OBJS) $(SRR_SRCS) | $(BUILD)
	$(CC) $(CFLAGS) $(DEPFLAGS) $(EMU_INC) $< $(EMU_OBJS) $(SRR_SRCS) -lpthread -lm -ldl -o $@

emu: $(BUILD)/sid_emu ## Build local miniaudio SID emulator (build/sid_emu)

sid-emu: $(BUILD)/sid_emu ## Run local miniaudio SID emulator (NTSC, UDP :$(SID_PORT))
	./$(BUILD)/sid_emu -p $(SID_PORT) $(SID_CLOCK)

sid-emu-pal: $(BUILD)/sid_emu ## Run local miniaudio SID emulator (PAL, UDP :$(SID_PORT))
	./$(BUILD)/sid_emu -p $(SID_PORT)

sid-emu-p1: $(BUILD)/sid_emu ## Run sid_emu bridging UDP :$(SID_PORT) -> P1 UART $(PORT)
	./$(BUILD)/sid_emu -p $(SID_PORT) $(SID_CLOCK) --uart $(PORT) --baud $(BAUD)

test: $(BUILD)/sid_emu ## Run sid_emu --check and Elixir ExUnit + E2E tests
	./$(BUILD)/sid_emu --check
	cd elixir/srr_p1 && mix test

web: ## Start Elixir Web UI on http://localhost:$(WEB_PORT) (expects sid_emu on :$(SID_PORT))
	cd elixir/srr_p1 && P1_WEB_PORT=$(WEB_PORT) SID_PORT=$(SID_PORT) mix run --no-halt -e "SrrP1.run_web(port: $(WEB_PORT))"

web-emu: $(BUILD)/sid_emu ## Launch sid_emu + Elixir Web UI together on http://localhost:$(WEB_PORT)
	@./$(BUILD)/sid_emu -p $(SID_PORT) $(SID_CLOCK) & \
	EMU_PID=$$!; \
	trap 'kill $$EMU_PID 2>/dev/null || true; wait $$EMU_PID 2>/dev/null || true' EXIT; \
	sleep 0.3; \
	cd elixir/srr_p1 && P1_WEB_PORT=$(WEB_PORT) SID_PORT=$(SID_PORT) mix run --no-halt -e "SrrP1.run_web(port: $(WEB_PORT))"

web-serial: ## Start Elixir Web UI talking directly to Parallax P1 UART at $(PORT)
	cd elixir/srr_p1 && P1_SERIAL=$(PORT) P1_BAUD=$(BAUD) P1_WEB_PORT=$(WEB_PORT) mix run --no-halt -e "SrrP1.run_web(port: $(WEB_PORT))"

sync-deps: ## Sync p1_spin + srr from ../srr and sid-emu from ../lux
	./scripts/sync_deps.sh $(SRR_DIR) $(LUX_DIR)

clean: ## Remove build artifacts
	rm -rf $(BUILD) elixir/srr_p1/_build

-include $(wildcard $(BUILD)/*.d)
