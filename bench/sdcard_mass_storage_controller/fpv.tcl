# Jasper FPV script: reports Proven % and Covered % (precondition
# reachability, not code coverage) for sdcard_mass_storage_controller.
#
# Run from the directory that holds this file, because the paths in the .f
# file list are relative to it:
#     jg -batch fpv.tcl [-proj <dir>]
#
# Outputs: ./<design>.fpv.tsv  one line per assertion
#          ./<design>.fpv.rpt  Jasper's own report
#          FPV_* lines on stdout; exit status 0 on success, 1 on a failed step
#
# Assumptions:
# - Top module: sdc_controller (rtl/sdc_controller.v). It instantiates every
#   other design module and nothing instantiates it.
# - File lists: <design>.f as it is, then <design>_sva.f if it exists. All of
#   rtl/ is in the list except sd_defines.v and timescale.v, which are
#   `included through +incdir+./rtl. There is no testbench in rtl/.
# - Language: analyze -sv (the sources are plain Verilog-2001).
# - Defines: none added. rtl/sd_defines.v selects SIM (the SD clock is a plain
#   assign, no Actel CLKINT cell), SDC_CLK_BUS_CLK and SDC_CLK_DYNAMIC.
# - Clock: wb_clk_i, the only clock input with these defines (sd_clk_i_pad
#   exists only with SDC_CLK_SEP). The SD clock sd_clk_o is generated from it
#   by sd_clock_divider, so it is not declared. It runs at wb_clk_i/2 or
#   slower, so SD-side behaviour needs deep traces.
# - Reset: wb_rst_i, asynchronous, active high. sd_controller_wb.v uses
#   "posedge wb_rst_i" with "if (wb_rst_i)"; the other blocks get
#   "wb_rst_i | software_reset_reg[0]" (sdc_controller.v), not inverted, and
#   test it with "if (rst)".
#   software_reset_reg[0], go_idle and reset_tx_fifo are internal resets that
#   the design drives itself. They are left free to act during the proof.
# - Flops without any reset start at arbitrary values, unless the reset phase
#   settles them: the FIFO and BD memories, dat_out_s in both sd_bd, wb_dat_o,
#   and sd_data_out in sd_data_serial_host (1632 of 2823 flops). The status
#   registers in sdc_controller.v have no reset either, but they settle during
#   the reset phase because they sample logic that is in reset.
# - No environment assumptions are added: Wishbone and SD inputs are free.
#
# Caution for whoever writes the assertions: sdc_controller.v uses many nets
# without declaring them (new_cmd, we_ack, tx_e, start_tx_fifo, go_idle, ...;
# the analyze log lists them as VERI-2561). With Jasper 2026.03, a bind port
# connected to such a net by its plain name (tested with new_cmd) was left
# undriven, so the assertion saw a free value and failed for no reason.
# Connect to the driver instead, e.g. sd_controller_wb0.new_cmd.

# ---------------------------------------------------------------------------
# Settings
# ---------------------------------------------------------------------------
set DESIGN_NAME       sdcard_mass_storage_controller
set TOP               sdc_controller
set DESIGN_FLIST      ${DESIGN_NAME}.f
set SVA_FLIST         ${DESIGN_NAME}_sva.f
# Primary clock inputs; use ~clk for a negedge clock
set CLOCKS            {wb_clk_i}
# Expressions for the ASSERTED state of each reset; empty means reset -none
set RESETS            {wb_rst_i}
# Hard wall clock cap for the whole prove, shared by all assertions and covers.
# Properties not solved (or not even tried) by then are left unsolved.
set PROVE_TIME_LIMIT 10m
# Time an engine spends on one property in the first scan. It grows 10x per scan
# (Jasper's default factor) until PROVE_TIME_LIMIT stops the run.
set PROP_TIME_LIMIT   1s
set EXPECTED_BBOX    {}  ;# modules that may lack source; any other one is an error
# 1: also create :witness1 covers, which give assertions without a triggering
# condition a reachability check (extra proof cost)
set WITNESS_COVERS    0

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
proc fpv_fail {step msg} {
    puts "FPV_ERROR: $step: $msg"
    exit -force 1
}

proc fpv_pct {num den} {
    if {$den == 0} { return "N/A" }
    return [format %.2f [expr {100.0 * $num / $den}]]
}

# ---------------------------------------------------------------------------
# Setup
# ---------------------------------------------------------------------------
set TSV_FILE [file join [pwd] ${DESIGN_NAME}.fpv.tsv]
set RPT_FILE [file join [pwd] ${DESIGN_NAME}.fpv.rpt]
# A failed run must not leave the results of an earlier one behind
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

set elab_cmd [list elaborate -top $TOP -bbox 1 -no_type_properties]
if {$WITNESS_COVERS} {
    lappend elab_cmd -create_related_covers {precondition witness}
}
if {[catch $elab_cmd msg]} { fpv_fail "elaborate" $msg }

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
    if {[catch {clock $c} msg]} { fpv_fail "clock $c" $msg }
}

if {[llength $RESETS] == 0} {
    set reset_cmd [list reset -none]
} else {
    set reset_cmd [concat [list reset -expression] $RESETS]
}
if {[catch $reset_cmd msg]} { fpv_fail "reset" $msg }

# ---------------------------------------------------------------------------
# Prove assertions and their related covers
# ---------------------------------------------------------------------------
if {[catch {
    # No set_prove_per_property_max_time_limit: the per-property limit may grow,
    # the overall limit ends the run.
    set_prove_time_limit $PROVE_TIME_LIMIT
    set_prove_per_property_time_limit $PROP_TIME_LIMIT
} msg]} {
    fpv_fail "set prove time limits" $msg
}
# With no properties at all, prove -all is not an error: it returns no_properties
if {[catch {prove -all} msg]} { fpv_fail "prove" $msg }
set prove_result $msg
puts "FPV_INFO: prove -all returned: $prove_result"

# ---------------------------------------------------------------------------
# Collect results and write the per-assertion table
# ---------------------------------------------------------------------------
foreach k {proven marked_proven cex undetermined other} { set st($k) 0 }
foreach k {green ar_green yellow red white other}       { set rcs($k) 0 }
set total 0
set vacuous {}

if {[catch {
    set asserts [get_property_list -include {type assert disabled 0}]
    set fh [open $TSV_FILE w]
    puts $fh [join {name status related_cover_status bound engine time_s} "\t"]
    foreach a $asserts {
        set s [get_property_info $a -list status]
        set r [get_property_info $a -list related_cover_status]
        set b [get_property_info $a -list min_length]
        set e [get_property_info $a -list engine]
        set t [get_property_info $a -list time]
        if {[string is double -strict $t]} { set t [format %.3f $t] }
        puts $fh [join [list $a $s $r $b $e $t] "\t"]

        incr total
        switch -exact -- $s {
            proven        { incr st(proven) }
            marked_proven { incr st(marked_proven) }
            cex           -
            ar_cex        { incr st(cex) }
            undetermined  { incr st(undetermined) }
            default       { incr st(other) }
        }
        if {$r ne "other" && [info exists rcs($r)]} {
            incr rcs($r)
        } else {
            incr rcs(other)
        }
        if {$s eq "proven" && $r eq "red"} { lappend vacuous $a }
    }
    close $fh
} msg]} { fpv_fail "collect results" $msg }

if {[catch {report -all -force -file $RPT_FILE} msg]} {
    fpv_fail "report" $msg
}

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------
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
if {$st(undetermined) > 0 || $rcs(yellow) > 0} {
    puts "FPV_NOTE: prove time limit reached, results are partial"
}
if {$prove_result in {overconstrained out_of_memory internal_limit}} {
    puts "FPV_NOTE: prove -all returned $prove_result, do not trust the results before checking the log"
}
if {$total == 0} {
    puts "FPV_NOTE: no assertions found (is $SVA_FLIST missing or empty?)"
}
puts "FPV_SUMMARY_END"

exit -force 0
