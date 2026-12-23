# fpv.tcl - Jasper FPV run for the i2c design: Proven % and Covered %
#
# Run from the directory that holds this file (the paths in i2c.f are
# relative to it):
#     jg -batch fpv.tcl [-proj <dir>]
#
# Outputs: ./i2c.fpv.tsv  one line per assertion (primary result)
#          ./i2c.fpv.rpt  Jasper's own report
#          stdout         summary lines, all starting with FPV_
# Exit status: 0 = the run completed (whatever the assertion results),
#              1 = a step failed (see the FPV_ERROR line).
#
# Assumptions
#   Top        i2c_master_top: the only module that no other module
#              instantiates. Parameters are left at their defaults.
#   Clock      wb_clk_i, posedge. It clocks every flop in the design.
#   Resets     Both are asserted during reset analysis and are held inactive
#              during the proof.
#              arst_i    asynchronous, active HIGH. i2c_master_top.v has
#                        "rst_i = arst_i ^ ARST_LVL" with ARST_LVL = 1'b1, and
#                        the flops reset on !rst_i, that is on arst_i = 1.
#                        doc/i2c_specs.pdf gives the ARST_LVL default as 1'b0
#                        (active low); the RTL differs, and the RTL is used.
#                        Revisit RESET_EXPR if ARST_LVL is ever overridden.
#              wb_rst_i  synchronous, active high ("else if (wb_rst_i)").
#   No reset   wb_ack_o, wb_dat_o (i2c_master_top.v), dscl_oen and dout
#              (i2c_master_bit_ctrl.v) have no reset branch.
#   Language   analyze -sv; the sources are plain Verilog-2001.
#   File lists i2c.f (existing, used as is), then i2c_sva.f if it exists.
#   Excluded   nothing. i2c_master_defines.v is `included through
#              +incdir+./rtl, so it is not a compilation unit of its own.
#   Defines    none.
#   Inputs     unconstrained: no Wishbone or I2C bus protocol is assumed.

# ---------------------------------------------------------------------------
# Settings
# ---------------------------------------------------------------------------
set DESIGN_NAME      i2c
set TOP              i2c_master_top
set DESIGN_F         ${DESIGN_NAME}.f
set SVA_F            ${DESIGN_NAME}_sva.f
set CLOCKS           {wb_clk_i}
# List of ASSERTED-state expressions; empty means "reset -none"
set RESET_EXPR       {{arst_i} {wb_rst_i}}
# Hard wall clock cap for the whole prove, shared by all assertions and covers.
# Properties not solved (or not even tried) by then are left unsolved.
set PROVE_TIME_LIMIT 10m
# Time an engine spends on one property in the first scan. It grows 10x per scan
# (Jasper's default factor) until PROVE_TIME_LIMIT stops the run.
set PROP_TIME_LIMIT  1s
set EXPECTED_BBOX    {}  ;# modules that may lack source; any other one is an error
# 1 = also create :witness1 covers (reachability for non-implications)
set WITNESS_COVERS   0

set TSV_FILE [file normalize ./${DESIGN_NAME}.fpv.tsv]
set RPT_FILE [file normalize ./${DESIGN_NAME}.fpv.rpt]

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
# Analyze and elaborate
# ---------------------------------------------------------------------------
clear -all

# Do not leave results of an earlier run behind if this one fails
file delete -force $TSV_FILE $RPT_FILE

if {[catch {analyze -sv -f $DESIGN_F} msg]} {
    fpv_fail "analyze $DESIGN_F" $msg
}

if {[file exists $SVA_F]} {
    puts "FPV_INFO: found $SVA_F"
    if {[catch {analyze -sv -f $SVA_F} msg]} {
        fpv_fail "analyze $SVA_F" $msg
    }
} else {
    puts "FPV_INFO: $SVA_F not found, no assertions analyzed from it"
}

set elab_cmd [list elaborate -top $TOP -bbox 1 -no_type_properties]
if {$WITNESS_COVERS} {
    lappend elab_cmd -create_related_covers {precondition witness}
}
if {[catch {eval $elab_cmd} msg]} {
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

# ---------------------------------------------------------------------------
# Clocks and resets
# ---------------------------------------------------------------------------
foreach c $CLOCKS {
    if {[catch {clock $c} msg]} { fpv_fail "clock $c" $msg }
}
if {[llength $RESET_EXPR] == 0} {
    set reset_cmd [list reset -none]
} else {
    set reset_cmd [concat [list reset -expression] $RESET_EXPR]
}
if {[catch {eval $reset_cmd} msg]} { fpv_fail "reset" $msg }

# ---------------------------------------------------------------------------
# Prove (assertions and their related covers)
# ---------------------------------------------------------------------------
if {[catch {
    # No set_prove_per_property_max_time_limit: the per-property limit may grow,
    # the overall limit ends the run.
    set_prove_time_limit $PROVE_TIME_LIMIT
    set_prove_per_property_time_limit $PROP_TIME_LIMIT
    set asserts   [get_property_list -include {type assert disabled 0}]
    set all_props [get_property_list -include {type {assert cover} disabled 0}]
} msg]} { fpv_fail "prove setup" $msg }

if {[catch {prove -all} msg]} { fpv_fail "prove" $msg }
set prove_result $msg
puts "FPV_INFO: prove returned: $prove_result"
if {$prove_result eq "no_properties" && [llength $all_props] > 0} {
    fpv_fail "prove" "no_properties returned, but [llength $all_props] exist"
}

# ---------------------------------------------------------------------------
# Collect one record per assertion, write the TSV
# ---------------------------------------------------------------------------
foreach k {proven marked_proven cex undetermined other} { set n_st($k) 0 }
foreach k {green ar_green yellow red white other}       { set n_rcs($k) 0 }
set total   0
set vacuous {}

if {[catch {
    set fh [open $TSV_FILE w]
    puts $fh [join {name status related_cover_status bound engine time_s} "\t"]
    foreach a $asserts {
        set st    [get_property_info $a -list status]
        set rcs   [get_property_info $a -list related_cover_status]
        set bound [get_property_info $a -list min_length]
        set eng   [get_property_info $a -list engine]
        set t     [get_property_info $a -list time]
        if {[string is double -strict $t]} { set t [format %.3f $t] }
        puts $fh [join [list $a $st $rcs $bound $eng $t] "\t"]

        incr total
        switch -exact -- $st {
            proven        { incr n_st(proven) }
            marked_proven { incr n_st(marked_proven) }
            cex           -
            ar_cex        { incr n_st(cex) }
            undetermined  { incr n_st(undetermined) }
            default       { incr n_st(other) }
        }
        if {$rcs in {green ar_green yellow red white}} {
            incr n_rcs($rcs)
        } else {
            incr n_rcs(other)
        }
        if {$st eq "proven" && $rcs eq "red"} { lappend vacuous $a }
    }
    close $fh
} msg]} { fpv_fail "write $TSV_FILE" $msg }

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
puts "FPV_STATUS_PROVEN: $n_st(proven)"
puts "FPV_STATUS_MARKED_PROVEN: $n_st(marked_proven)"
puts "FPV_STATUS_CEX: $n_st(cex)"
puts "FPV_STATUS_UNDETERMINED: $n_st(undetermined)"
puts "FPV_STATUS_OTHER: $n_st(other)"
puts "FPV_PROVEN_PCT: [fpv_pct $n_st(proven) $total]"
puts "FPV_RCS_GREEN: $n_rcs(green)"
puts "FPV_RCS_AR_GREEN: $n_rcs(ar_green)"
puts "FPV_RCS_YELLOW: $n_rcs(yellow)"
puts "FPV_RCS_RED: $n_rcs(red)"
puts "FPV_RCS_WHITE: $n_rcs(white)"
puts "FPV_RCS_OTHER: $n_rcs(other)"
puts "FPV_COVERED_PCT: [fpv_pct $n_rcs(green) $total]"
puts "FPV_COVERED_PCT_EXCL_WHITE: [fpv_pct $n_rcs(green) [expr {$total - $n_rcs(white)}]]"
puts "FPV_VACUOUS_PROOFS: [llength $vacuous]"
foreach a $vacuous { puts "FPV_VACUOUS: $a" }
if {$total == 0} {
    puts "FPV_NOTE: no assertions found (is $SVA_F missing, or are its checkers not bound?)"
}
if {$n_st(undetermined) > 0 || $n_rcs(yellow) > 0} {
    puts "FPV_NOTE: prove time limit reached, results are partial"
}
if {$prove_result eq "overconstrained"} {
    puts "FPV_NOTE: prove returned overconstrained, check assumptions, clock and reset"
}
puts "FPV_SUMMARY_END"

exit -force 0
