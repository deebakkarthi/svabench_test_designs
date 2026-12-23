# fpv.tcl - Jasper FPV run for xge_mac: reports "Proven %" and "Covered %".
#
# Run from the directory that holds this file (the paths in xge_mac.f are
# relative to it):
#     jg -batch fpv.tcl [-proj <private project dir>]
#
# Outputs (in that directory):
#     xge_mac.fpv.tsv   one line per assertion (primary result)
#     xge_mac.fpv.rpt   Jasper's own report
#     stdout            summary, every line starts with FPV_
#
# Covered % is assertion precondition reachability, not code coverage.
#
# Assumptions
#   Top       xge_mac (rtl/xge_mac.v). No other module instantiates it, and it
#             instantiates all the others.
#   Files     xge_mac.f is used unchanged. It sets +incdir+./rtl and lists all
#             modules. defines.v, utils.v, CRC32_D64.v, CRC32_D8.v and
#             timescale.v are not listed there: the first four are `include
#             files, timescale.v is not used by any file.
#             xge_mac_sva.f is analyzed after it if it exists (it did not when
#             this script was written).
#   Language  analyze -sv (the RTL is Verilog-2001 and parses in this mode).
#   Defines   none beyond rtl/defines.v.
#   Clocks    four primary clock inputs, all used on posedge only:
#             clk_156m25, clk_xgmii_rx, clk_xgmii_tx, wb_clk_i.
#             Each is declared with its own "clock" command. Jasper then gives
#             them the same frequency and phase: all four tick together. Bugs
#             that need unrelated clock rates or phases are not explored.
#   Resets    four asynchronous resets, one per clock domain. All of them go
#             from the port to the flops without inversion or parameters:
#               reset_156m25_n    active low   rx_dequeue.v:99, tx_enqueue.v:102
#               reset_xgmii_rx_n  active low   rx_enqueue.v:178, fault_sm.v:125
#               reset_xgmii_tx_n  active low   tx_dequeue.v:185
#               wb_rst_i          ACTIVE HIGH  wishbone_if.v:141; inverted once,
#                                 for the synchronizers, in sync_clk_wb.v
#             All are asserted together and stay deasserted during the proof.
#   Arrays    the TX and RX data FIFO memories are 128 x 72 = 9216 bits each.
#             By default Jasper black-boxes arrays of this size, and data read
#             from the FIFOs would then be arbitrary. -bbox_a keeps them.
#   No reset  the FIFO memories (generic_mem_small/medium.v:110, "mem") and
#             crc32_d64, crc32_d8 and crc32_tx in tx_dequeue.v have no reset
#             and start at arbitrary values. That is why reset analysis
#             (IRS018) assigns only 1611 of 22443 flops: 20736 memory bits and
#             96 CRC bits are left.
#   Inputs    unconstrained: this script adds no assumptions.
#
# Why every clock is declared: each one drives flops. Jasper gives no error for
# an undeclared clock, it treats it as a free input: that domain then ticks at
# arbitrary times and its synchronous resets may not take effect. Clocks
# declared without a factor (default factor 1, phase 1) tick together, so the
# design is analyzed as if it had one clock.

# ---------------------------------------------------------------- settings --
set DESIGN_NAME      xge_mac
set TOP              xge_mac
set DESIGN_FLIST     ${DESIGN_NAME}.f
set SVA_FLIST        ${DESIGN_NAME}_sva.f
# Primary clocks, one "clock" command each
set CLOCKS           {clk_156m25 clk_xgmii_rx clk_xgmii_tx wb_clk_i}
# Asserted state of every reset; empty means "reset -none"
set RESETS           {~reset_156m25_n ~reset_xgmii_rx_n ~reset_xgmii_tx_n wb_rst_i}
# Largest array, in bits, that is kept as real storage (elaborate -bbox_a)
set MAX_ARRAY_BITS   9216
# Hard wall clock cap for the whole prove, shared by all assertions and covers.
# Properties not solved (or not even tried) by then are left unsolved.
set PROVE_TIME_LIMIT 10m
# Time an engine spends on one property in the first scan. It grows 10x per scan
# (Jasper's default factor) until PROVE_TIME_LIMIT stops the run.
set PROP_TIME_LIMIT  1s
set EXPECTED_BBOX    {}  ;# modules that may lack source; any other one is an error
# 1: also create :witness1 covers, which give assertions without a triggering
# condition a reachability check, at extra proof cost
set WITNESS_COVERS   0

set TSV_FILE [file join [pwd] ${DESIGN_NAME}.fpv.tsv]
set RPT_FILE [file join [pwd] ${DESIGN_NAME}.fpv.rpt]

# ----------------------------------------------------------------- helpers --
proc fpv_fail {step msg} {
    puts "FPV_ERROR: $step: $msg"
    exit -force 1
}

proc fpv_pct {num den} {
    if {$den == 0} { return "N/A" }
    return [format "%.2f" [expr {100.0 * $num / $den}]]
}

# ------------------------------------------------------------------- setup --
# Remove old results so that a failed run cannot leave stale ones behind
file delete -force $TSV_FILE $RPT_FILE

clear -all

if {[catch {analyze -sv -f $DESIGN_FLIST} msg]} {
    fpv_fail "analyze $DESIGN_FLIST" $msg
}

if {[file exists $SVA_FLIST]} {
    puts "FPV_INFO: found $SVA_FLIST"
    if {[catch {analyze -sv -f $SVA_FLIST} msg]} {
        fpv_fail "analyze $SVA_FLIST" $msg
    }
} else {
    puts "FPV_INFO: $SVA_FLIST not found, no assertions analyzed from it"
}

set elab_args [list -top $TOP -bbox 1 -no_type_properties \
                   -bbox_a $MAX_ARRAY_BITS]
if {$WITNESS_COVERS} {
    lappend elab_args -create_related_covers {precondition witness}
}
if {[catch {elaborate {*}$elab_args} msg]} {
    fpv_fail "elaborate" $msg
}
# A bind whose target does not exist is skipped with only a warning (VERI-2094),
# and its assertions vanish. "set_message -error" has no effect on it in Jasper
# 2026.03, so look for the warning in this session's log.
if {[catch {
    set log_fh [open [file join [get_proj_dir] jg.log] r]
    set log_text [read $log_fh]
    close $log_fh
} msg]} {
    fpv_fail "read jg.log" $msg
}
set bad_binds [regexp -all -inline -line {^\[[A-Z]+ \(VERI-2094\)\].*$} $log_text]
if {[llength $bad_binds]} {
    fpv_fail "elaborate" "bind target not found: [join [lsort -unique $bad_binds] {; }]"
}

# A module without source is black-boxed (-bbox 1) and its assertions vanish
# without an error. Stop, unless the module is listed in EXPECTED_BBOX.
if {[catch {get_design_info -list bbox_mod -silent} bboxes]} {
    fpv_fail "get_design_info" $bboxes
}
set missing_mods {}
foreach m $bboxes {
    set expected 0
    foreach e $EXPECTED_BBOX {
        # Jasper may append a parameter suffix to the module name.
        if {[regexp "^${e}(\\W|_|\$)" $m]} { set expected 1 }
    }
    if {$expected} {
        puts "FPV_INFO: black box (expected): $m"
    } else {
        lappend missing_mods $m
    }
}
if {[llength $missing_mods]} {
    fpv_fail "elaborate" "modules without source (black-boxed): $missing_mods"
}

foreach clk $CLOCKS {
    if {[catch {clock $clk} msg]} { fpv_fail "clock $clk" $msg }
}

if {[llength $RESETS] == 0} {
    if {[catch {reset -none} msg]} { fpv_fail "reset -none" $msg }
} else {
    if {[catch {reset -expression $RESETS} msg]} { fpv_fail "reset" $msg }
}

# ------------------------------------------------------------------- prove --
if {[catch {
    # No set_prove_per_property_max_time_limit: the per-property limit may grow,
    # the overall limit ends the run.
    set_prove_time_limit $PROVE_TIME_LIMIT
    set_prove_per_property_time_limit $PROP_TIME_LIMIT
} msg]} {
    fpv_fail "set prove time limits" $msg
}

set asserts [get_property_list -include {type assert disabled 0}]
set prove_result ""
if {[catch {prove -all} prove_result]} {
    fpv_fail "prove" $prove_result
}
puts "FPV_INFO: prove returned: $prove_result"

# ----------------------------------------------------------------- results --
foreach k {proven marked_proven cex undetermined other} { set st($k) 0 }
foreach k {green ar_green yellow red white other}       { set rcs($k) 0 }
set total 0
set vacuous {}

if {[catch {
    set fh [open $TSV_FILE w]
    puts $fh [join {name status related_cover_status bound engine time_s} "\t"]
    foreach a $asserts {
        set status [get_property_info $a -list status]
        set reach  [get_property_info $a -list related_cover_status]
        set bound  [get_property_info $a -list min_length]
        set engine [get_property_info $a -list engine]
        set time_s [get_property_info $a -list time]
        if {[string is double -strict $time_s]} {
            set time_s [format "%.3f" $time_s]
        }
        puts $fh [join [list $a $status $reach $bound $engine $time_s] "\t"]

        incr total
        switch -exact -- $status {
            proven        { incr st(proven) }
            marked_proven { incr st(marked_proven) }
            cex           -
            ar_cex        { incr st(cex) }
            undetermined  { incr st(undetermined) }
            default       { incr st(other) }
        }
        if {$reach ne "other" && [info exists rcs($reach)]} {
            incr rcs($reach)
        } else {
            incr rcs(other)
        }
        if {$status eq "proven" && $reach eq "red"} { lappend vacuous $a }
    }
    close $fh
} msg]} {
    fpv_fail "write $TSV_FILE" $msg
}

if {[catch {report -all -force -file $RPT_FILE} msg]} {
    fpv_fail "report" $msg
}

# ----------------------------------------------------------------- summary --
puts "FPV_SUMMARY_BEGIN"
puts "FPV_TSV: $TSV_FILE"
puts "FPV_REPORT: $RPT_FILE"
puts "FPV_TOTAL_ASSERTIONS: $total"
puts "FPV_STATUS_PROVEN: $st(proven)"
puts "FPV_STATUS_MARKED_PROVEN: $st(marked_proven)"
puts "FPV_STATUS_CEX: $st(cex)"
puts "FPV_STATUS_UNDETERMINED: $st(undetermined)"
puts "FPV_STATUS_OTHER: $st(other)"
puts "FPV_PROVEN_PCT: [fpv_pct $st(proven) $total]"
puts "FPV_RCS_GREEN: $rcs(green)"
puts "FPV_RCS_AR_GREEN: $rcs(ar_green)"
puts "FPV_RCS_YELLOW: $rcs(yellow)"
puts "FPV_RCS_RED: $rcs(red)"
puts "FPV_RCS_WHITE: $rcs(white)"
puts "FPV_RCS_OTHER: $rcs(other)"
puts "FPV_COVERED_PCT: [fpv_pct $rcs(green) $total]"
puts "FPV_COVERED_PCT_EXCL_WHITE: [fpv_pct $rcs(green) [expr {$total - $rcs(white)}]]"
puts "FPV_VACUOUS_PROOFS: [llength $vacuous]"
foreach a $vacuous { puts "FPV_VACUOUS: $a" }
if {$total == 0} {
    if {[file exists $SVA_FLIST]} {
        puts "FPV_NOTE: no assertions found although $SVA_FLIST was analyzed (check its binds)"
    } else {
        puts "FPV_NOTE: no assertions found, $SVA_FLIST does not exist"
    }
}
if {$st(undetermined) > 0 || $rcs(yellow) > 0} {
    puts "FPV_NOTE: prove time limit reached, results are partial"
}
if {$st(other) > 0 || $rcs(other) > 0} {
    puts "FPV_NOTE: some assertions have an unexpected status, see the TSV"
}
if {$prove_result eq "overconstrained"} {
    puts "FPV_NOTE: prove reports conflicting assumptions, clocks or resets (overconstrained), results are not meaningful"
}
puts "FPV_SUMMARY_END"

exit -force 0
