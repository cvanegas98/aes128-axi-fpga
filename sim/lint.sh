#!/usr/bin/env bash
# checks the rtl for common mistakes (widths that don't match, signals nobody
# uses, latches) with every verilator warning on. any warning is a fail, and
# CI runs this on every push. warnings that are fine are listed in sim/lint.vlt
# with the reason.
#
#   ./sim/lint.sh

cd "$(dirname "$0")/.."
verilator --lint-only -Wall --timing --top-module aes_uart_top \
    sim/lint.vlt rtl/*.sv rtl/axi/*.sv rtl/uart/*.sv && echo "lint clean"
