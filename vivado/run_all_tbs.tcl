# runs every testbench in xsim and prints one PASS/FAIL line for each.
# no project needed, it all lands in vivado/sim.
#   vivado -mode batch -source vivado/run_all_tbs.tcl

set repo [file normalize [file join [file dirname [info script]] ..]]
set dir  [file join $repo vivado sim]
file mkdir $dir
cd $dir
foreach f [glob [file join $repo vectors *.txt]] { file copy -force $f $dir }

set rtl [glob [file join $repo rtl *.sv] \
              [file join $repo rtl axi *.sv] \
              [file join $repo rtl uart *.sv]]
set results {}
foreach f [lsort [glob [file join $repo tb *.sv]]] {
    set tb [file rootname [file tail $f]]
    exec xvlog -sv {*}$rtl $f >@ stdout
    exec xelab $tb -s ${tb}_sim -timescale 1ns/1ps >@ stdout
    set log [exec xsim ${tb}_sim -R]
    puts $log
    # same rule as sim/run_tbs.sh, a PASS and no FAIL anywhere
    if {[regexp {PASS} $log] && ![regexp {FAIL} $log]} {
        lappend results "PASS $tb"
    } else {
        lappend results "FAIL $tb"
    }
}
puts "----"
foreach r $results { puts $r }
puts "----"
