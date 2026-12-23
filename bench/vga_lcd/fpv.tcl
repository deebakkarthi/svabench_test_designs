# fpv.tcl - Jasper FPV run for vga_lcd (OpenCores enhanced VGA/LCD controller)
#
# Reports Proven %  = proven assertions / all assertions
#         Covered % = assertions whose precondition was reached / all assertions
#
# Run from the directory that holds this script (the paths in the .f file are
# relative to it):
#     jg -batch fpv.tcl [-proj <private project dir>]
# Outputs: ./vga_lcd.fpv.tsv, ./vga_lcd.fpv.rpt and the FPV_ lines on stdout
# (grep '^FPV_'). Exit status: 0 = run completed (whatever the proof results),
# 1 = a step failed (see the FPV_ERROR line).
#
# Assumptions
#   Top       vga_enh_top: the only module that no other module instantiates.
#   Files     vga_lcd.f as is, then vga_lcd_sva.f if it exists. No testbench or
#             simulation model is listed.
#   Language  Verilog-2001 sources, analyzed with -sv.
#   Defines   None added. rtl/vga_defines.v and rtl/generic_*.v define
#             VENDOR_FPGA (inferred RAMs, no vendor primitives). VGA_12BIT_DVI,
#             VGA_HWC0 and VGA_HWC1 stay undefined, so there are no DVI outputs
#             and no hardware cursors.
#   Params    Defaults: ARST_LVL = 1'b0, LINE_FIFO_AWIDTH = 7.
#   Clocks    wb_clk_i (Wishbone domain) and clk_p_i (pixel domain); both are
#             used on posedge only. The RTL treats them as asynchronous. They
#             are declared here as two plain primary clocks, which Jasper runs
#             at the same rate with aligned edges. Results that depend on the
#             frequency ratio or phase between the domains (line FIFO, eol/eof
#             synchronizers) hold for that relation only. Edit CLOCKS to try
#             another one, e.g. {{wb_clk_i} {wb_clk_i clk_p_i 3 2}}.
#   Resets    rst_i: asynchronous, active LOW. vga_enh_top has
#             "arst = rst_i ^ ARST_LVL" with ARST_LVL = 0, so arst = rst_i; the
#             flops in vga_wb_slave and vga_wb_master use "negedge" of it and
#             reset on "if (!arst_i)" / "if (!nrst_i)".
#             wb_rst_i: synchronous, active HIGH, "else if (rst_i)" in the same
#             always blocks.
#             Both are asserted during reset analysis and held inactive during
#             the proof. Everything else is cleared indirectly: reset clears
#             ctrl, so ctrl_ven = 0, which is the synchronous clear of the other
#             blocks, including the pixel domain. Flops without any reset
#             (memories, data path, wbs_ack_o/rty_o/err_o, ...) start at
#             arbitrary values; assertions that read them can fail in the first
#             cycles. That is reported, not constrained away.
#             The manual (doc/vga_core.pdf, 2.5.1) forbids clk_p_i faster than
#             wb_clk_i; equal rates are allowed.
#   Memories  Jasper black-boxes arrays above a default size, which would turn
#             the read data of the line FIFO (generic_dpram, 3072 bits) and the
#             CLUT (generic_spram, 12288 bits) into free values and give false
#             failures. BBOX_ARRAY_BITS raises that limit so both are modeled.
#   Inputs    Unconstrained: no Wishbone protocol assumptions are added.
#
# Why every clock is declared: each one drives flops. Jasper gives no error for
# an undeclared clock, it treats it as a free input: that domain then ticks at
# arbitrary times and its synchronous resets may not take effect. Clocks
# declared without a factor (default factor 1, phase 1) tick together, so the
# design is analyzed as if it had one clock.

# ---------------------------------------------------------------- parameters
set DESIGN_NAME      vga_lcd
set TOP              vga_enh_top
set DESIGN_FLISTS    [list ${DESIGN_NAME}.f]
set SVA_FLIST        ${DESIGN_NAME}_sva.f  ;# optional, analyzed if it exists
set CLOCKS           {{wb_clk_i} {clk_p_i}} ;# one argument list per "clock" command
set RESET_EXPR       {{~rst_i} {wb_rst_i}} ;# ASSERTED state; empty = reset -none
# Hard wall clock cap for the whole prove, shared by all assertions and covers.
# Properties not solved (or not even tried) by then are left unsolved.
set PROVE_TIME_LIMIT 10m
# Time an engine spends on one property in the first scan. It grows 10x per scan
# (Jasper's default factor) until PROVE_TIME_LIMIT stops the run.
set PROP_TIME_LIMIT  1s
set EXPECTED_BBOX    {}  ;# modules that may lack source; any other one is an error
set BBOX_ARRAY_BITS  16384                 ;# larger arrays are black-boxed (elaborate -bbox_a)
set CREATE_WITNESS   0                     ;# 1 = also create :witness covers
# ---------------------------------------------------------------------------

set TSV_FILE [file normalize ./${DESIGN_NAME}.fpv.tsv]
set RPT_FILE [file normalize ./${DESIGN_NAME}.fpv.rpt]

proc fpv_fail {step msg} {
    puts "FPV_ERROR: $step: $msg"
    exit -force 1
}

proc fpv_pct {num den} {
    if {$den == 0} { return "N/A" }
    return [format %.2f [expr {100.0 * $num / $den}]]
}

clear -all

# A failed run must not leave the results of an earlier one behind.
if {[catch {file delete -force $TSV_FILE $RPT_FILE} msg]} { fpv_fail "delete old outputs" $msg }

# ---- analyze
foreach flist $DESIGN_FLISTS {
    if {[catch {analyze -sv -f $flist} msg]} { fpv_fail "analyze $flist" $msg }
}
if {[file exists $SVA_FLIST]} {
    puts "FPV_INFO: found $SVA_FLIST"
    if {[catch {analyze -sv -f $SVA_FLIST} msg]} { fpv_fail "analyze $SVA_FLIST" $msg }
} else {
    puts "FPV_INFO: $SVA_FLIST not found, no assertions analyzed from it"
}

# ---- elaborate (precondition covers are created by default)
set elab_cmd [list elaborate -top $TOP -bbox 1 -bbox_a $BBOX_ARRAY_BITS -no_type_properties]
if {$CREATE_WITNESS} { lappend elab_cmd -create_related_covers {precondition witness} }
if {[catch $elab_cmd msg]} { fpv_fail elaborate $msg }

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

# ---- clocks and resets
foreach c $CLOCKS {
    if {[catch {clock {*}$c} msg]} { fpv_fail "clock $c" $msg }
}
if {[llength $RESET_EXPR] == 0} {
    if {[catch {reset -none} msg]} { fpv_fail "reset -none" $msg }
} else {
    if {[catch {reset -expression {*}$RESET_EXPR} msg]} { fpv_fail "reset $RESET_EXPR" $msg }
}

# ---- prove (assertions and their precondition covers)
if {[catch {
    # No set_prove_per_property_max_time_limit: the per-property limit may grow,
    # the overall limit ends the run.
    set_prove_time_limit $PROVE_TIME_LIMIT
    set_prove_per_property_time_limit $PROP_TIME_LIMIT
} msg]} { fpv_fail "set prove time limits" $msg }
if {[catch {prove -all} msg]} { fpv_fail prove $msg }

# ---- collect
if {[catch {get_property_list -include {type assert disabled 0}} asserts]} {
    fpv_fail get_property_list $asserts
}

array set st  {proven 0 marked_proven 0 cex 0 undetermined 0 other 0}
array set rcs {green 0 ar_green 0 yellow 0 red 0 white 0 other 0}
set total 0
set vacuous {}

if {[catch {
    set fh [open $TSV_FILE w]
    puts $fh [join {name status related_cover_status bound engine time_s} "\t"]
    foreach a $asserts {
        set status [get_property_info $a -list status]
        set r      [get_property_info $a -list related_cover_status]
        set bound  [get_property_info $a -list min_length]
        set engine [get_property_info $a -list engine]
        set t      [get_property_info $a -list time]
        if {[string is double -strict $t]} { set t [format %.3f $t] }
        puts $fh [join [list $a $status $r $bound $engine $t] "\t"]

        incr total
        switch -exact -- $status {
            proven        { incr st(proven) }
            marked_proven { incr st(marked_proven) }
            cex - ar_cex  { incr st(cex) }
            undetermined  { incr st(undetermined) }
            default       { incr st(other) }
        }
        if {$r ne "other" && [info exists rcs($r)]} { incr rcs($r) } else { incr rcs(other) }
        if {$status eq "proven" && $r eq "red"} { lappend vacuous $a }
    }
    close $fh
} msg]} { fpv_fail "write $TSV_FILE" $msg }

if {[catch {report -all -force -file $RPT_FILE} msg]} { fpv_fail report $msg }

# ---- summary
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
        puts "FPV_NOTE: no assertions found although $SVA_FLIST was analyzed (check its bind statements)"
    } else {
        puts "FPV_NOTE: no assertions found, $SVA_FLIST does not exist"
    }
}
if {$st(undetermined) > 0 || $rcs(yellow) > 0} {
    puts "FPV_NOTE: prove time limit reached, results are partial"
}
puts "FPV_SUMMARY_END"

exit -force 0
