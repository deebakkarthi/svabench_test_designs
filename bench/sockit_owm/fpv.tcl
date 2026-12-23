# Jasper FPV script for sockit_owm: reports "Proven %" and "Covered %".
#
# Run from the directory that holds this file (bench/sockit_owm); the paths in
# sockit_owm.f and sockit_owm_sva.f are relative to it:
#     jg -batch fpv.tcl [-proj <project dir>]
# Outputs: ./sockit_owm.fpv.tsv  one line per assertion
#          ./sockit_owm.fpv.rpt  Jasper's own report
#          stdout                summary, all script output matches ^FPV_
# Exit status: 0 = run completed (failing assertions included), 1 = FPV_ERROR.
#
# Proven %  = assertions with status "proven" / all assertions
# Covered % = assertions whose related (precondition) covers are all covered
#             (related_cover_status "green") / all assertions.
#             This is precondition reachability, not code coverage.
#
# Assumptions
#   Top       : sockit_owm, the only module in rtl/ (rtl/sockit_owm.v:50).
#   Parameters: defaults (BDW=32, OWN=1, OVD_E=1, CDR_E=1). Code for BDW=8 and
#               OWN>1 is not elaborated.
#   Clock     : clk, the only clock; every flop uses posedge clk.
#   Reset     : rst, asynchronous, ACTIVE HIGH: "always @ (posedge clk, posedge
#               rst) if (rst) ..." (e.g. rtl/sockit_owm.v:293-294), port used
#               directly without inversion. It is the only reset.
#   No reset  : owr_smp (rtl/sockit_owm.v:389) has no reset by design, so it
#               starts at an arbitrary value. Assertions that read it early
#               can fail for that reason.
#   owr_sel   : with OWN=1 it is only set by "initial owr_sel <= 'd0" (line
#               320). Jasper ignores initial blocks (VERI-1060, VDB-1002), so
#               the net would be undriven and take any value in any cycle, and
#               owr_e and owr_iln would be wrong. ENV_ASSUMES restores the
#               constant 0 that the RTL specifies. Remove it if OWN>1, where
#               owr_sel is a real register with a reset.
#   Language  : SystemVerilog (analyze -sv); the RTL uses casts like TDW'(...).
#   Files     : sockit_owm.f as is. sockit_owm_sva.f (assertions) is
#               analyzed after it if it exists; a missing file is not an error.
#   Excluded  : nothing. Defines: none (__ICARUS__ is left undefined, so
#               BAW=1; for BDW=32 both branches give 1).
#   Inputs    : unconstrained. The owr_sel constant is the only assumption.

# ---------------------------------------------------------------- settings ---
set DESIGN_NAME      sockit_owm
set TOP              sockit_owm
# Design file lists, in analysis order. ${DESIGN_NAME}_sva.f is always checked
# for separately and must not be listed here.
set DESIGN_FLISTS    [list ${DESIGN_NAME}.f]
# Primary clock inputs, one "clock" command each
set CLOCKS           {clk}
# List of expressions that describe the ASSERTED resets; empty = reset -none
set RESET_EXPRS      {{rst}}
# Environment assumptions, pairs of {name expression}; see owr_sel above
set ENV_ASSUMES      {env_owr_sel_init {owr_sel == 1'b0}}
# Hard wall clock cap for the whole prove, shared by all assertions and covers.
# Properties not solved (or not even tried) by then are left unsolved.
set PROVE_TIME_LIMIT 10m
# Time an engine spends on one property in the first scan. It grows 10x per scan
# (Jasper's default factor) until PROVE_TIME_LIMIT stops the run.
set PROP_TIME_LIMIT  1s
set EXPECTED_BBOX    {}  ;# modules that may lack source; any other one is an error
# 1 = also create :witness covers, so that assertions without a precondition
# get a reachability check too (extra proof cost)
set WITNESS_COVERS   0
# ----------------------------------------------------------------------------

set TSV_FILE [file join [pwd] ${DESIGN_NAME}.fpv.tsv]
set RPT_FILE [file join [pwd] ${DESIGN_NAME}.fpv.rpt]

proc fpv_fail {step msg} {
    puts "FPV_ERROR: $step: $msg"
    exit -force 1
}

# Property attribute, or an empty string if the property has no such value
proc fpv_attr {prop attr} {
    if {[catch {get_property_info $prop -list $attr} val]} { return "" }
    return [string trim [join $val " "]]
}

proc fpv_pct {num den} {
    if {$den == 0} { return "N/A" }
    return [format %.2f [expr {100.0 * $num / $den}]]
}

# Don't leave results of an earlier run behind if this one fails
file delete -force $TSV_FILE $RPT_FILE

clear -all

# ----------------------------------------------------------------- analyze ---
foreach flist $DESIGN_FLISTS {
    if {[catch {analyze -sv -f $flist} msg]} { fpv_fail "analyze $flist" $msg }
}

if {[file exists ${DESIGN_NAME}_sva.f]} {
    puts "FPV_INFO: found ${DESIGN_NAME}_sva.f"
    if {[catch {analyze -sv -f ${DESIGN_NAME}_sva.f} msg]} {
        puts "FPV_ERROR: analyze ${DESIGN_NAME}_sva.f: $msg"
        exit -force 1
    }
} else {
    puts "FPV_INFO: ${DESIGN_NAME}_sva.f not found, no assertions analyzed from it"
}

# --------------------------------------------------------------- elaborate ---
set elab_cmd [list elaborate -top $TOP -bbox 1 -no_type_properties]
if {$WITNESS_COVERS} {
    lappend elab_cmd -create_related_covers {precondition witness}
}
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

# -------------------------------------------------------- clocks and resets ---
foreach clk_name $CLOCKS {
    if {[catch {clock $clk_name} msg]} { fpv_fail "clock $clk_name" $msg }
}
if {[llength $RESET_EXPRS] == 0} {
    set reset_cmd [list reset -none]
} else {
    set reset_cmd [concat [list reset -expression] $RESET_EXPRS]
}
if {[catch $reset_cmd msg]} { fpv_fail reset $msg }

foreach {env_name env_expr} $ENV_ASSUMES {
    if {[catch {assume -env -name $env_name $env_expr} msg]} {
        fpv_fail "assume $env_name" $msg
    }
    puts "FPV_INFO: environment assumption $env_name: $env_expr"
}

# ------------------------------------------------------------------- prove ---
if {[catch {
    # No set_prove_per_property_max_time_limit: the per-property limit may grow,
    # the overall limit ends the run.
    set_prove_time_limit $PROVE_TIME_LIMIT
    set_prove_per_property_time_limit $PROP_TIME_LIMIT
} msg]} {
    fpv_fail "set prove time limits" $msg
}
if {[catch {prove -all} msg]} { fpv_fail prove $msg }

# ----------------------------------------------------------------- collect ---
if {[catch {get_property_list -include {type assert disabled 0}} asserts]} {
    fpv_fail get_property_list $asserts
}

foreach k {proven marked_proven cex undetermined other} { set st($k) 0 }
foreach k {green ar_green yellow red white other}       { set rcs($k) 0 }
set total 0
set vacuous {}

if {[catch {open $TSV_FILE w} fh]} { fpv_fail "open $TSV_FILE" $fh }
puts $fh [join {name status related_cover_status bound engine time_s} "\t"]
foreach a $asserts {
    set status [fpv_attr $a status]
    set reach  [fpv_attr $a related_cover_status]
    set bound  [fpv_attr $a min_length]
    set engine [fpv_attr $a engine]
    set time_s [fpv_attr $a time]
    if {[string is double -strict $time_s]} { set time_s [format %.3f $time_s] }
    puts $fh [join [list $a $status $reach $bound $engine $time_s] "\t"]

    incr total
    switch -exact -- $status {
        proven        { incr st(proven) }
        marked_proven { incr st(marked_proven) }
        cex - ar_cex  { incr st(cex) }
        undetermined  { incr st(undetermined) }
        default       { incr st(other) }
    }
    switch -exact -- $reach {
        green - ar_green - yellow - red - white { incr rcs($reach) }
        default { incr rcs(other) }
    }
    if {$status eq "proven" && $reach eq "red"} { lappend vacuous $a }
}
close $fh

if {[catch {report -all -force -file $RPT_FILE} msg]} { fpv_fail report $msg }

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
foreach v $vacuous { puts "FPV_VACUOUS: $v" }
if {$st(undetermined) > 0 || $rcs(yellow) > 0} {
    puts "FPV_NOTE: prove time limit reached, results are partial ($st(undetermined) undetermined, $rcs(yellow) yellow, limit $PROVE_TIME_LIMIT)"
}
if {$total == 0} {
    if {[file exists ${DESIGN_NAME}_sva.f]} {
        puts "FPV_NOTE: no assertions found, although ${DESIGN_NAME}_sva.f was analyzed (check its contents and bind targets)"
    } else {
        puts "FPV_NOTE: no assertions found (${DESIGN_NAME}_sva.f is missing and rtl/ has no inline assertions)"
    }
}
puts "FPV_SUMMARY_END"

exit -force 0
