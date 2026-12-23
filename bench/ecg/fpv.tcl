# fpv.tcl - Jasper FPV run for `ecg`; reports Proven % and Covered %.
#
# Run from THIS directory (the .f file uses paths relative to it):
#     jg -batch fpv.tcl [-proj <dir>]
# Outputs: ./ecg.fpv.tsv, ./ecg.fpv.rpt, and FPV_* lines on stdout.
#
# "Covered" means the assertion's precondition is reachable (its
# <assert>:precondition1 cover, aggregated in related_cover_status).
# It is not code coverage.
#
# Assumptions
# - Top: point_scalar_mult (rtl/ecg.v:26), the scalar multiplier described in
#   doc/ecg.pdf. No module `ecg` exists. f3_add1, f3_sub1, f3m_mux6, f3m_add3,
#   f3m_add4, f3m_mult3 and f3m_nine are also never instantiated; they are
#   unused library cells, so -top must be given explicitly.
# - Clock: clk, the only clock; every flop uses posedge clk.
# - Reset: reset, synchronous, active HIGH. `if (reset)` is the reset branch
#   (e.g. rtl/ecg.v:61,65,69,73,77) and doc/ecg.pdf calls it "active high
#   synchronous reset". Port reaches the flops directly or as
#   rst = reset | p2 (rtl/ecg.v:52), never inverted.
# - reset is also the "load operands" strobe: k, x4, y4 and zero4 load from
#   the inputs c, x1, y1 and zero1 while it is high (rtl/ecg.v:61,73). These
#   flops therefore have no constant reset value and start the proof with
#   arbitrary values, not tied to the present value of the input ports.
#   The flops C, in f3m_mult and f3m_inv (rtl/f3m.v), have no reset at all.
#   f3m_mult is reset by internal pulses (rst2/rst3), not by the port, so its
#   x, z and done also start arbitrary. All this accounts for the 2871 of 7684
#   flops without a value in IRS018; it is not a sign of a missing reset.
# - Jasper holds reset inactive after the reset phase, so an assertion whose
#   precondition needs reset == 1 is reported as unreachable (red).
# - Language: Verilog-2001 sources, analyzed with -sv.
# - File lists: ecg.f as is (+incdir+./rtl). It also lists inc.v, a header with
#   only `define lines, which is harmless. ecg_sva.f is analyzed if it exists.
# - Excluded files: none. Extra defines: none. No assumptions are added.

# ---------------------------------------------------------------- settings
set DESIGN_NAME       ecg
set TOP               point_scalar_mult
set DESIGN_FILE_LISTS [list ${DESIGN_NAME}.f]
set SVA_FILE_LIST     ${DESIGN_NAME}_sva.f
set CLOCKS            {clk}
set RESET_EXPR        {reset}  ;# asserted state(s), one list item each; empty: reset -none
# Reset simulation stops when the state is stable; this is only its upper limit.
# Jasper's default (100) makes prove fail if an assertion looks further back,
# e.g. $past(x,200), which is plausible here: one point addition takes hundreds
# of cycles.
set RESET_MAX_ITER    5000
# Hard wall clock cap for the whole prove, shared by all assertions and covers.
# Properties not solved (or not even tried) by then are left unsolved.
set PROVE_TIME_LIMIT 10m
# Time an engine spends on one property in the first scan. It grows 10x per scan
# (Jasper's default factor) until PROVE_TIME_LIMIT stops the run.
set PROP_TIME_LIMIT   1s
set EXPECTED_BBOX    {}  ;# modules that may lack source; any other one is an error
set WITNESS_COVERS    0        ;# 1: also create :witness1 covers (extra proof cost)
# ------------------------------------------------------------ end settings

proc fpv_fail {step msg} {
    puts "FPV_ERROR: $step: $msg"
    exit -force 1
}

# One attribute of a property. Jasper raises an error for an attribute without
# a value; that is written as N/A.
proc fpv_attr {prop attr} {
    if {[catch {get_property_info $prop -list $attr} val]} { return "N/A" }
    return [string trim [join $val]]
}

proc fpv_pct {num den} {
    if {$den == 0} { return "N/A" }
    return [format %.2f [expr {100.0 * $num / $den}]]
}

# Remove old outputs, so a failed run can't leave stale results behind.
set tsv [file normalize ./${DESIGN_NAME}.fpv.tsv]
set rpt [file normalize ./${DESIGN_NAME}.fpv.rpt]
if {[catch {file delete $tsv $rpt} msg]} { fpv_fail "delete old outputs" $msg }

if {[catch {clear -all} msg]} { fpv_fail "clear" $msg }

# --- analyze
foreach f $DESIGN_FILE_LISTS {
    if {[catch {analyze -sv -f $f} msg]} { fpv_fail "analyze $f" $msg }
}
if {[file exists $SVA_FILE_LIST]} {
    puts "FPV_INFO: found $SVA_FILE_LIST"
    if {[catch {analyze -sv -f $SVA_FILE_LIST} msg]} {
        fpv_fail "analyze $SVA_FILE_LIST" $msg
    }
} else {
    puts "FPV_INFO: $SVA_FILE_LIST not found, no assertions analyzed from it"
}

# --- elaborate (default: creates the precondition covers)
set elab_cmd [list elaborate -top $TOP -bbox 1 -no_type_properties]
if {$WITNESS_COVERS} {
    lappend elab_cmd -create_related_covers {precondition witness}
}
if {[catch $elab_cmd msg]} { fpv_fail "elaborate" $msg }
puts "FPV_INFO: elaborated top: $msg"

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

# --- clocks and resets
foreach c $CLOCKS {
    if {[catch {clock $c} msg]} { fpv_fail "clock $c" $msg }
}
if {[llength $RESET_EXPR] == 0} {
    if {[catch {reset -none -max_iterations $RESET_MAX_ITER} msg]} { fpv_fail "reset -none" $msg }
} else {
    if {[catch {reset -expression $RESET_EXPR -max_iterations $RESET_MAX_ITER} msg]} { fpv_fail "reset" $msg }
}

# --- prove (assertions and related covers). With no properties at all this
# returns "no_properties"; any Tcl error is a genuine failure.
if {[catch {
    # No set_prove_per_property_max_time_limit: the per-property limit may grow,
    # the overall limit ends the run.
    set_prove_time_limit $PROVE_TIME_LIMIT
    set_prove_per_property_time_limit $PROP_TIME_LIMIT
} msg]} {
    fpv_fail "set prove time limits" $msg
}
if {[catch {prove -all} msg]} { fpv_fail "prove" $msg }
puts "FPV_INFO: prove returned: [lsort -unique $msg]"

# --- collect: write the TSV and count from the same records
foreach k {proven marked_proven cex undetermined other} { set n_st($k) 0 }
foreach k {green ar_green yellow red white other}       { set n_rcs($k) 0 }
set total 0
set vacuous {}

if {[catch {get_property_list -include {type assert disabled 0}} asserts]} {
    fpv_fail "get_property_list" $asserts
}
if {[catch {open $tsv w} fh]} { fpv_fail "open $tsv" $fh }
puts $fh [join {name status related_cover_status bound engine time_s} "\t"]
foreach a $asserts {
    set st   [fpv_attr $a status]
    set rcs  [fpv_attr $a related_cover_status]
    set time [fpv_attr $a time]
    if {[string is double -strict $time]} { set time [format %.3f $time] }
    puts $fh [join [list $a $st $rcs [fpv_attr $a min_length] \
        [fpv_attr $a engine] $time] "\t"]

    incr total
    switch -exact -- $st {
        proven - marked_proven - undetermined { incr n_st($st) }
        cex - ar_cex                          { incr n_st(cex) }
        default                               { incr n_st(other) }
    }
    if {$rcs ne "other" && [info exists n_rcs($rcs)]} {
        incr n_rcs($rcs)
    } else {
        incr n_rcs(other)
    }
    if {$st eq "proven" && $rcs eq "red"} { lappend vacuous $a }
}
if {[catch {close $fh} msg]} { fpv_fail "close $tsv" $msg }

if {[catch {report -all -force -file $rpt} msg]} {
    fpv_fail "report" $msg
}

# --- summary
puts "FPV_SUMMARY_BEGIN"
puts "FPV_TSV: $tsv"
puts "FPV_REPORT: $rpt"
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
    puts "FPV_NOTE: no assertions found (is $SVA_FILE_LIST missing, or its bind not applied?)"
}
if {$n_st(undetermined) > 0 || $n_rcs(yellow) > 0} {
    puts "FPV_NOTE: prove time limit reached, results are partial"
}
if {$n_st(other) > 0 || $n_rcs(other) > 0} {
    puts "FPV_NOTE: some assertions have an unexpected status, see the TSV"
}
puts "FPV_SUMMARY_END"

exit -force 0
