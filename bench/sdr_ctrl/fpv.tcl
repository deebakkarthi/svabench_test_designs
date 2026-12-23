# fpv.tcl - Cadence Jasper FPV run for sdr_ctrl: reports Proven % and Covered %
#
# Run from this directory (sdr_ctrl.f uses paths relative to it):
#     jg -batch fpv.tcl                  (add "-proj <dir>" for parallel runs)
# Outputs, written to the current directory:
#     sdr_ctrl.fpv.tsv    one line per assertion
#     sdr_ctrl.fpv.rpt    Jasper report
#     stdout              FPV_* summary block (grep '^FPV_')
#
# Proven %  = assertions with status "proven" / all enabled assertions.
# Covered % = assertions whose precondition was reached (related_cover_status
#             "green") / all enabled assertions. This is not code coverage.
#
# Assumptions
#   Top         sdrc_top. It is the only module nothing else instantiates; it
#               instantiates wb2sdrc and sdrc_core. Parameters keep their
#               defaults (16-bit SDRAM data bus, SDR_DW=16).
#   File lists  sdr_ctrl.f as it is, then sdr_ctrl_sva.f if it exists. All RTL
#               files are used; sdrc_define.v is only `included (+incdir+./rtl).
#   Language    analyze -sv (the sources are plain Verilog). No extra defines.
#               sdrc_define.v selects TARGET_DESIGN = `FPGA, so REQ_BW = 6.
#   Clocks      wb_clk_i   Wishbone side, posedge (wb2sdrc.v:202, async_fifo)
#               sdram_clk  SDRAM controller, posedge
#               sdram_pad_clk (sdrc_top.v:207) is sdram_clk through a "#1.0"
#               wire. Formal ignores the delay, so it is the same clock and is
#               not declared.
#   CAUTION     Both clocks are declared as primary clocks with factor 1, so
#               Jasper ticks them together. The spec allows them to be
#               asynchronous: results hold for equal, aligned clocks only and
#               say nothing about other ratios or clock domain crossings. See
#               CLOCKS below to try other ratios.
#   Resets      wb_rst_i      active HIGH: "posedge wb_rst_i", "if(wb_rst_i)"
#                             (wb2sdrc.v:202-203); inverted to the active-low
#                             FIFO resets with "!wb_rst_i" (wb2sdrc.v:220).
#               sdram_resetn  active LOW: goes uninverted to sdrc_core.reset_n,
#                             used as a synchronous "if (~reset_n)"
#                             (e.g. sdrc_xfr_ctl.v:605), and to the FIFOs' async
#                             "negedge rd_reset_n" / "if (!rd_reset_n)"
#                             (async_fifo.v:169-170).
#               Both are asserted together during reset analysis and stay
#               deasserted during the proof.
#   No reset    These flops have no reset in the RTL and start at arbitrary
#               values: the FIFO memories and rd_data_q (async_fifo.v:132,197),
#               pad_sdr_din1/2 (sdrc_core.v:257,261), the request registers
#               r2b_*, lcl_*, curr_sdr_addr (sdrc_req_gen.v:240,318), bank_row
#               (sdrc_bank_fsm.v:222) and sdr_addr, sdr_ba, sdr_dout
#               (sdrc_xfr_ctl.v:573). That is why IRS018 reports only 506 of
#               1356 flops assigned.
#   Inputs      Unconstrained, including the static cfg_* inputs, the Wishbone
#               protocol and sdr_dq. No assumptions are added here.
#
# Why every clock is declared: each one drives flops. Jasper gives no error for
# an undeclared clock, it treats it as a free input: that domain then ticks at
# arbitrary times and its synchronous resets may not take effect. Clocks
# declared without a factor (default factor 1, phase 1) tick together, so the
# design is analyzed as if it had one clock.

# ---------------------------------------------------------------- settings ---
set DESIGN_NAME       sdr_ctrl
set TOP               sdrc_top
set DESIGN_FLIST      ${DESIGN_NAME}.f
set SVA_FLIST         ${DESIGN_NAME}_sva.f
# One entry per clock; each entry is the argument list of one "clock" command,
# so {wb_clk_i -factor 2} is also possible.
set CLOCKS            {{wb_clk_i} {sdram_clk}}
# Expressions for the ASSERTED state of each reset; {} means "reset -none".
set RESETS            {{wb_rst_i} {~sdram_resetn}}
# Hard wall clock cap for the whole prove, shared by all assertions and covers.
# Properties not solved (or not even tried) by then are left unsolved.
set PROVE_TIME_LIMIT 10m
# Time an engine spends on one property in the first scan. It grows 10x per scan
# (Jasper's default factor) until PROVE_TIME_LIMIT stops the run.
set PROP_TIME_LIMIT   1s
set EXPECTED_BBOX    {}  ;# modules that may lack source; any other one is an error
# 1: also create witness covers, which give assertions without a precondition
#    a reachability check too (more proof effort). A failing assertion whose
#    witness is unreachable then counts as "red", which lowers Covered %.
set WITNESS_COVERS    0
set TSV_FILE          [file join [pwd] ${DESIGN_NAME}.fpv.tsv]
set RPT_FILE          [file join [pwd] ${DESIGN_NAME}.fpv.rpt]

# ----------------------------------------------------------------- helpers ---
proc fpv_fail {step msg} {
    puts "FPV_ERROR: $step: $msg"
    exit -force 1
}

proc fpv_pct {num den} {
    if {$den == 0} { return "N/A" }
    return [format "%.2f" [expr {100.0 * $num / $den}]]
}

# One attribute of a property, or "" if the property has no value for it.
proc fpv_attr {prop attr} {
    if {[catch {get_property_info $prop -list $attr} val]} { return "" }
    return [string trim [join $val " "]]
}

# ------------------------------------------------------------------- setup ---
clear -all
# Don't leave results of an earlier run behind if this one fails.
file delete -force $TSV_FILE $RPT_FILE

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

set elab_cmd [list elaborate -top $TOP -bbox 1 -no_type_properties]
if {$WITNESS_COVERS} {
    lappend elab_cmd -create_related_covers {precondition witness}
}
if {[catch {eval $elab_cmd} msg]} {
    fpv_fail "elaborate" $msg
}
puts "FPV_INFO: elaborated top: $msg"
if {$msg ne $TOP} { fpv_fail "elaborate" "top is '$msg', expected '$TOP'" }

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
    if {[catch {eval clock $c} msg]} { fpv_fail "clock $c" $msg }
}

if {[llength $RESETS] == 0} {
    set reset_cmd {reset -none}
} else {
    set reset_cmd [concat {reset -expression} $RESETS]
}
if {[catch {eval $reset_cmd} msg]} { fpv_fail "reset" $msg }

if {[catch {
    # No set_prove_per_property_max_time_limit: the per-property limit may grow,
    # the overall limit ends the run.
    set_prove_time_limit $PROVE_TIME_LIMIT
    set_prove_per_property_time_limit $PROP_TIME_LIMIT
} msg]} {
    fpv_fail "set prove time limits" $msg
}

# ------------------------------------------------------------------- prove ---
if {[catch {get_property_list -include {type assert disabled 0}} asserts]} {
    fpv_fail "get_property_list" $asserts
}
set total [llength $asserts]

# Without assertions there is nothing to prove, so prove is skipped instead of
# having to tell its "no properties" result from a real failure.
if {$total > 0} {
    if {[catch {prove -all} msg]} { fpv_fail "prove" $msg }
    puts "FPV_INFO: prove returned: $msg"
    if {$msg in {failed aborted error no_properties}} {
        fpv_fail "prove" "returned $msg"
    }
} else {
    puts "FPV_INFO: no assertions, prove skipped"
}

# --------------------------------------------------------- per-assertion TSV ---
foreach k {proven marked_proven cex undetermined other} { set st($k) 0 }
foreach k {green ar_green yellow red white other}       { set rcs($k) 0 }
set vacuous {}

if {[catch {open $TSV_FILE w} fh]} { fpv_fail "open $TSV_FILE" $fh }
puts $fh [join {name status related_cover_status bound engine time_s} "\t"]
foreach a $asserts {
    set status [fpv_attr $a status]
    set reach  [fpv_attr $a related_cover_status]
    set time   [fpv_attr $a time]
    if {[string is double -strict $time]} { set time [format "%.3f" $time] }
    puts $fh [join [list $a $status $reach [fpv_attr $a min_length] \
                         [fpv_attr $a engine] $time] "\t"]

    switch -exact -- $status {
        proven        { incr st(proven) }
        marked_proven { incr st(marked_proven) }
        cex           -
        ar_cex        { incr st(cex) }
        undetermined  { incr st(undetermined) }
        default       { incr st(other) }
    }
    if {$reach in {green ar_green yellow red white}} {
        incr rcs($reach)
    } else {
        incr rcs(other)
    }
    if {$status eq "proven" && $reach eq "red"} { lappend vacuous $a }
}
close $fh

if {[catch {report -all -force -file $RPT_FILE} msg]} { fpv_fail "report" $msg }

# ----------------------------------------------------------------- summary ---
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
        puts "FPV_NOTE: no assertions found, although $SVA_FLIST was analyzed"
    } else {
        puts "FPV_NOTE: no assertions found ($SVA_FLIST does not exist)"
    }
}
if {$st(undetermined) > 0 || $rcs(yellow) > 0} {
    puts "FPV_NOTE: prove time limit reached, results are partial"
}
if {$st(other) > 0} {
    puts "FPV_NOTE: $st(other) assertion(s) without a result (unprocessed, error, ...), see the status column of the TSV"
}
puts "FPV_SUMMARY_END"

exit -force 0
