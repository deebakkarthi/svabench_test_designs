# fpv.tcl - Jasper FPV run for ethmac: reports Proven % and Covered %
#
# Run from the directory that holds this file (bench/ethmac); the paths in
# ethmac.f are relative to it:
#     jg -batch fpv.tcl [-proj <dir>]
#
# Outputs: ./ethmac.fpv.tsv   one line per assertion (primary result)
#          ./ethmac.fpv.rpt   Jasper's own report
#          FPV_* lines on stdout (grep '^FPV_')
# Exit status: 0 on success, 1 on a setup or prove failure (FPV_ERROR line).
#
# Covered % = assertions whose precondition was reached (related_cover_status
# green) / all assertions. It is not code coverage.
#
# Assumptions
#   Top      ethmac (rtl/ethmac.v): no other module instantiates it.
#   Files    ethmac.f, used as is. ethmac_defines.v and timescale.v are only
#            `included (+incdir+./rtl), so they are not in the list.
#            ethmac_sva.f is analyzed after it when the file exists.
#   Language SystemVerilog (analyze -sv); the RTL is Verilog-2001.
#   Defines  None added. ethmac_defines.v sets ETH_REGISTERED_OUTPUTS and leaves
#            BIST and all vendor RAM/FIFO macros off, so the generic behavioural
#            memories are used and no vendor primitive is needed.
#   Clocks   wb_clk_i (WISHBONE), mtx_clk_pad_i (MII Tx), mrx_clk_pad_i (MII Rx).
#            All flops use posedge. mdc_pad_o is a divided output that clocks
#            nothing in the design, so it is not declared.
#            All three are declared with the same period and phase (Jasper's
#            default), so they tick together. In hardware they are asynchronous:
#            clock-domain-crossing interleavings are NOT explored. Edit CLOCKS
#            to try other ratios.
#   Reset    wb_rst_i, active high, asynchronous. It goes uninverted from the
#            port to every submodule (.Reset, .TxReset, .RxReset), where flops
#            use "posedge Reset ... if (Reset)". It is the only reset input.
#            It is asserted during reset analysis and held low in the proof.
#            The register bit r_Rst (MODER) is not used as a reset.
#   No reset The BD RAM (wishbone.bd_ram.mem0..3) and the storage and data_out
#            of wishbone.tx_fifo/rx_fifo start at arbitrary values. Early-cycle
#            cexes that depend on them are reported, not masked by assumptions.
#   Inputs   Unconstrained: no WISHBONE or MII protocol assumptions are added.
#
# Why every clock is declared: each one drives flops. Jasper gives no error for
# an undeclared clock, it treats it as a free input: that domain then ticks at
# arbitrary times and its synchronous resets may not take effect. Clocks
# declared without a factor (default factor 1, phase 1) tick together, so the
# design is analyzed as if it had one clock.

# ---------------------------------------------------------------- settings
set DESIGN_NAME      ethmac
set TOP              ethmac
set DESIGN_F         ${DESIGN_NAME}.f
set SVA_F            ${DESIGN_NAME}_sva.f
# One entry per primary clock: the arguments of one "clock" command,
# e.g. {clk} or {clk -factor 3}.
set CLOCKS           {{wb_clk_i} {mtx_clk_pad_i} {mrx_clk_pad_i}}
# Asserted state of each reset; {} means "reset -none".
set RESET_EXPR       {wb_rst_i}
# Hard wall clock cap for the whole prove, shared by all assertions and covers.
# Properties not solved (or not even tried) by then are left unsolved.
set PROVE_TIME_LIMIT 10m
# Time an engine spends on one property in the first scan. It grows 10x per scan
# (Jasper's default factor) until PROVE_TIME_LIMIT stops the run.
set PROP_TIME_LIMIT  1s
set EXPECTED_BBOX    {}  ;# modules that may lack source; any other one is an error
# 1: also create :witness1 covers, so that assertions without a precondition
# get a reachability check too (extra proof cost).
set WITNESS_COVERS   0
set TSV_FILE         [file join [pwd] ${DESIGN_NAME}.fpv.tsv]
set RPT_FILE         [file join [pwd] ${DESIGN_NAME}.fpv.rpt]

# ---------------------------------------------------------------- helpers
proc fpv_fail {step msg} {
    puts "FPV_ERROR: $step: $msg"
    exit -force 1
}

proc fpv_pct {num den} {
    if {$den == 0} { return "N/A" }
    return [format %.2f [expr {100.0 * $num / $den}]]
}

# Remove old results so that a failed run cannot leave stale ones behind.
file delete -force $TSV_FILE $RPT_FILE

# ---------------------------------------------------------------- setup
clear -all

if {[catch {analyze -sv -f $DESIGN_F} msg]} { fpv_fail "analyze $DESIGN_F" $msg }

if {[file exists $SVA_F]} {
    puts "FPV_INFO: found $SVA_F"
    if {[catch {analyze -sv -f $SVA_F} msg]} { fpv_fail "analyze $SVA_F" $msg }
} else {
    puts "FPV_INFO: $SVA_F not found, no assertions analyzed from it"
}

set elab_args [list -top $TOP -bbox 1 -no_type_properties]
if {$WITNESS_COVERS} {
    lappend elab_args -create_related_covers {precondition witness}
}
if {[catch {elaborate {*}$elab_args} msg]} { fpv_fail "elaborate" $msg }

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

foreach c $CLOCKS {
    if {[catch {clock {*}$c} msg]} { fpv_fail "clock $c" $msg }
}
if {[llength $RESET_EXPR]} {
    if {[catch {reset -expression {*}$RESET_EXPR} msg]} { fpv_fail "reset" $msg }
} else {
    if {[catch {reset -none} msg]} { fpv_fail "reset -none" $msg }
}

# Run the reset analysis here, so that a setup problem shows up even when there
# is nothing to prove.
if {[catch {get_reset_info -x_value -silent} msg]} { fpv_fail "reset analysis" $msg }
puts "FPV_INFO: registers without a reset value: [llength $msg]"

# ---------------------------------------------------------------- prove
if {[catch {
    # No set_prove_per_property_max_time_limit: the per-property limit may grow,
    # the overall limit ends the run.
    set_prove_time_limit $PROVE_TIME_LIMIT
    set_prove_per_property_time_limit $PROP_TIME_LIMIT
} msg]} {
    fpv_fail "set prove time limits" $msg
}

# "prove -all" is skipped only when there is nothing to prove, so any error it
# raises is a real one.
if {[catch {get_property_list -include {type {assert cover} disabled 0}} provable]} {
    fpv_fail "get_property_list" $provable
}
if {[llength $provable]} {
    if {[catch {prove -all} msg]} { fpv_fail "prove" $msg }
} else {
    puts "FPV_INFO: no assertions or covers, prove skipped"
}

# ---------------------------------------------------------------- results
if {[catch {get_property_list -include {type assert disabled 0}} asserts]} {
    fpv_fail "get_property_list" $asserts
}

foreach k {proven marked_proven cex undetermined other} { set st($k) 0 }
foreach k {green ar_green yellow red white other}       { set rc($k) 0 }
set total   0
set vacuous {}

if {[catch {
    set fh [open $TSV_FILE w]
    puts $fh [join {name status related_cover_status bound engine time_s} \t]
    foreach a $asserts {
        set status [get_property_info $a -list status]
        set rcs    [get_property_info $a -list related_cover_status]
        set bound  [get_property_info $a -list min_length]
        set engine [get_property_info $a -list engine]
        set time_s [get_property_info $a -list time]
        if {[string is double -strict $time_s]} { set time_s [format %.3f $time_s] }
        puts $fh [join [list $a $status $rcs $bound $engine $time_s] \t]

        incr total
        switch -exact -- $status {
            proven        { incr st(proven) }
            marked_proven { incr st(marked_proven) }
            cex - ar_cex  { incr st(cex) }
            undetermined  { incr st(undetermined) }
            default       { incr st(other) }
        }
        if {$rcs in {green ar_green yellow red white}} {
            incr rc($rcs)
        } else {
            incr rc(other)
        }
        if {$status eq "proven" && $rcs eq "red"} { lappend vacuous $a }
    }
    close $fh
} msg]} { fpv_fail "write $TSV_FILE" $msg }

if {[catch {report -all -force -file $RPT_FILE} msg]} { fpv_fail "report" $msg }

# ---------------------------------------------------------------- summary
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
puts "FPV_RCS_GREEN: $rc(green)"
puts "FPV_RCS_AR_GREEN: $rc(ar_green)"
puts "FPV_RCS_YELLOW: $rc(yellow)"
puts "FPV_RCS_RED: $rc(red)"
puts "FPV_RCS_WHITE: $rc(white)"
puts "FPV_RCS_OTHER: $rc(other)"
puts "FPV_COVERED_PCT: [fpv_pct $rc(green) $total]"
puts "FPV_COVERED_PCT_EXCL_WHITE: [fpv_pct $rc(green) [expr {$total - $rc(white)}]]"
puts "FPV_VACUOUS_PROOFS: [llength $vacuous]"
foreach a $vacuous { puts "FPV_VACUOUS: $a" }
if {$total == 0} {
    if {[file exists $SVA_F]} {
        puts "FPV_NOTE: no assertions found, although $SVA_F was analyzed (check its contents and binds)"
    } else {
        puts "FPV_NOTE: no assertions found, $SVA_F is missing"
    }
}
if {$st(undetermined) > 0 || $rc(yellow) > 0} {
    puts "FPV_NOTE: prove time limit reached, results are partial"
}
puts "FPV_SUMMARY_END"

exit -force 0
