#!/usr/bin/env bash
# runs every testbench in tb/ under verilator, from the repo root so the
# vectors/ paths resolve. this is what CI runs. xsim in vivado is still the
# main simulator, this is the free second opinion that runs on every push.
#
# needs verilator 5.054 or newer. older ones (ubuntu's 5.020) schedule the
# tb threads differently and the axi BFM hangs, see the readme.
#
#   ./sim/run_tbs.sh                 every tb
#   ./sim/run_tbs.sh tb_aes_core     just one

set -u
cd "$(dirname "$0")/.."

RTL="rtl/sbox.sv rtl/subbytes.sv rtl/shiftrows.sv rtl/mixcolumns.sv
     rtl/key_expand.sv rtl/aes_core.sv rtl/axi/aes_axi_lite.sv
     rtl/uart/uart_rx.sv rtl/uart/uart_tx.sv rtl/uart/uart_axi_bridge.sv
     rtl/aes_uart_top.sv"

if [ $# -gt 0 ]; then
    TBS="$*"
else
    TBS=$(ls tb/*.sv | xargs -n1 basename | sed 's/\.sv$//')
fi

mkdir -p sim/build
fails=0
for tb in $TBS; do
    log=sim/build/$tb.log
    if ! verilator --binary --timing --assert -Wno-fatal -Wno-lint -Wno-style \
            --top-module "$tb" -Mdir "sim/build/$tb" -j 0 \
            $RTL "tb/$tb.sv" > "sim/build/$tb.build.log" 2>&1; then
        echo "BUILD FAIL  $tb   (sim/build/$tb.build.log)"
        fails=$((fails + 1))
        continue
    fi
    timeout 600 "sim/build/$tb/V$tb" > "$log" 2>&1
    # every tb prints FAIL on any mismatch and a PASS summary at the end, so a
    # run only counts if it has a PASS and no FAIL anywhere (a hang hits the
    # tb watchdog, which prints FAIL too)
    if grep -q "FAIL" "$log" || ! grep -q "PASS" "$log"; then
        echo "FAIL        $tb"
        grep "FAIL" "$log" | head -5 | sed 's/^/            /'
        fails=$((fails + 1))
    else
        echo "pass        $tb   ($(grep -c PASS "$log") checks)"
    fi
done

echo "$fails failing"
[ "$fails" -eq 0 ]
