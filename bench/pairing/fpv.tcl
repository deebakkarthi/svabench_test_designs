# fpv.tcl - Jasper FPV run for the Tate bilinear pairing core.
# Reports Proven % and Covered % (assertion precondition reachability,
# NOT code coverage).
#
# Run from:  the directory holding this file (bench/pairing); the paths in
#            pairing.f (./rtl/...) are relative to it.
#              jg -batch fpv.tcl [-proj <dir>]
# Outputs:   ./pairing.fpv.tsv, ./pairing.fpv.rpt, FPV_* lines on stdout.
#
# Assumptions
#   Top       tate_pairing (rtl/tate_pairing.v:110). No other module
#             instantiates it; every other module is instantiated somewhere
#             below it, and doc/ describes its ports.
#   Clock     clk, the only clock; every always block uses posedge clk.
#   Reset     reset, synchronous, ACTIVE HIGH. The port feeds `if (reset)` in
#             tate_pairing directly (lines 129, 139, 144) with no inversion or
#             parameter; doc/ also says "active high synchronous reset".
#             There is no other reset port. Internal resets (rst1, rst2, ...)
#             are derived from it and are not declared here.
#   Unreset   Datapath flops (C, out, x/y/z, ...) have no reset. In
#             second_part (ins2) the sub-blocks are reset by rst2, a pulse
#             that comes only when the first stage is done, so their control
#             flops also hold arbitrary values until then. Assertions on them
#             can fail in early cycles; this is not masked with assumptions.
#             Reset analysis (IRS018) therefore assigns only 4459 of 31422
#             flops; that is expected and no WRS031 is reported. With the
#             polarity inverted it is 4.
#   Inputs    Unconstrained. doc/ asks for x1,y1,x2,y2 to be held stable
#             around reset; that is not assumed here.
#   Language  analyze -sv for everything (the RTL is plain Verilog-2001).
#   Files     pairing.f, then pairing_sva.f when it exists. rtl/inc.v is a
#             header found through +incdir+, so it is not in the list.
#             No files are excluded; there are no testbenches in rtl/.
#   Defines   none on the command line; `M (=97) etc. come from rtl/inc.v.
#   Black box elaborate -bbox 1 tolerates missing modules; none is expected.
#   Depth     One pairing takes 75,839 cycles (doc/), so properties about
#             `done` or the result are far beyond bounded proof depth: expect
#             undetermined statuses or yellow preconditions for them.

# ---------------------------------------------------------------- settings
set DESIGN_NAME      pairing
set TOP              tate_pairing
# Analyzed in this order. A missing file here is an error.
set DESIGN_FLISTS    [list ${DESIGN_NAME}.f]
# Analyzed after the design, before elaborate. A missing file is not an error.
set SVA_FLISTS       [list ${DESIGN_NAME}_sva.f]
# One entry per primary clock input.
set CLOCKS           {clk}
# Pin constraints describing the ASSERTED state; empty means "reset -none".
set RESET_EXPR       {reset}
# Hard wall clock cap for the whole prove, shared by all assertions and covers.
# Properties not solved (or not even tried) by then are left unsolved.
set PROVE_TIME_LIMIT 10m
# Time an engine spends on one property in the first scan. It grows 10x per scan
# (Jasper's default factor) until PROVE_TIME_LIMIT stops the run.
set PROP_TIME_LIMIT  1s
set EXPECTED_BBOX    {}  ;# modules that may lack source; any other one is an error
# 1: also create :witness1 covers (reachability for non-implication
# assertions, at extra proof cost).
set WITNESS_COVERS   0
# -------------------------------------------------------------------------

set TSV_FILE ./${DESIGN_NAME}.fpv.tsv
set RPT_FILE ./${DESIGN_NAME}.fpv.rpt

proc fpv_fail {step msg} {
    puts "FPV_ERROR: $step: $msg"
    exit -force 1
}

proc fpv_pct {num den} {
    if {$den == 0} { return "N/A" }
    return [format %.2f [expr {100.0 * $num / $den}]]
}

# Don't leave results of an earlier run behind if this one fails.
if {[catch {file delete -force -- $TSV_FILE $RPT_FILE} msg]} {
    fpv_fail "delete old outputs" $msg
}

clear -all

# ---------------------------------------------------------------- analyze
foreach flist $DESIGN_FLISTS {
    if {[catch {analyze -sv -f $flist} msg]} {
        fpv_fail "analyze $flist" $msg
    }
}
foreach flist $SVA_FLISTS {
    if {[file exists $flist]} {
        puts "FPV_INFO: found $flist"
        if {[catch {analyze -sv -f $flist} msg]} {
            fpv_fail "analyze $flist" $msg
        }
    } else {
        puts "FPV_INFO: $flist not found, no assertions analyzed from it"
    }
}

# -------------------------------------------------------------- elaborate
set elab_cmd [list elaborate -top $TOP -bbox 1 -no_type_properties]
if {$WITNESS_COVERS} {
    lappend elab_cmd -create_related_covers {precondition witness}
}
if {[catch {eval $elab_cmd} msg]} {
    fpv_fail "elaborate" $msg
}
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

# --------------------------------------------------------- clocks, resets
foreach clk $CLOCKS {
    if {[catch {clock $clk} msg]} {
        fpv_fail "clock $clk" $msg
    }
}
if {[llength $RESET_EXPR] == 0} {
    set reset_cmd [list reset -none]
} else {
    set reset_cmd [list reset -expression $RESET_EXPR]
}
if {[catch {eval $reset_cmd} msg]} {
    fpv_fail "reset" $msg
}

# ------------------------------------------------------------------ prove
if {[catch {
    # No set_prove_per_property_max_time_limit: the per-property limit may grow,
    # the overall limit ends the run.
    set_prove_time_limit $PROVE_TIME_LIMIT
    set_prove_per_property_time_limit $PROP_TIME_LIMIT
} msg]} {
    fpv_fail "set prove time limits" $msg
}
# With no properties at all, prove returns "no_properties" without a Tcl
# error (checked with Jasper 2026.03), so any Tcl error here is genuine.
# "failed" and "aborted" are documented return values for a prove that
# stopped because of an error; they are failures too.
if {[catch {prove -all} prove_result]} {
    fpv_fail "prove" $prove_result
}
puts "FPV_INFO: prove returned: $prove_result"
if {$prove_result in {failed aborted}} {
    fpv_fail "prove" "prove -all returned '$prove_result'"
}

# ---------------------------------------------- per-assertion table (TSV)
if {[catch {
    set asserts [get_property_list -include {type assert disabled 0}]
    set records {}
    foreach a $asserts {
        set rec [list $a]
        foreach attr {status related_cover_status min_length engine time} {
            set v [get_property_info $a -list $attr]
            if {$attr eq "time" && [string is double -strict $v]} {
                set v [format %.3f $v]
            }
            lappend rec $v
        }
        lappend records $rec
    }
    set fh [open $TSV_FILE w]
    puts $fh [join {name status related_cover_status bound engine time_s} "\t"]
    foreach rec $records {
        puts $fh [join $rec "\t"]
    }
    close $fh
} msg]} {
    fpv_fail "write $TSV_FILE" $msg
}

# ---------------------------------------------------------- Jasper report
if {[catch {report -all -force -file $RPT_FILE} msg]} {
    fpv_fail "report" $msg
}

# ---------------------------------------------------------------- summary
# In a proc and printed with one puts: batch mode echoes top-level commands
# and prints the results of top-level lappend calls, which would otherwise put
# extra FPV_ lines on stdout.
proc fpv_summary {records prove_result tsv_file rpt_file} {
    set total [llength $records]
    foreach k {proven marked_proven cex undetermined other} { set st($k) 0 }
    foreach k {green ar_green yellow red white other}       { set rcs($k) 0 }
    set vacuous {}
    foreach rec $records {
        lassign $rec name status rc
        switch -exact -- $status {
            proven - marked_proven - undetermined { incr st($status) }
            cex - ar_cex                          { incr st(cex) }
            default                               { incr st(other) }
        }
        if {$rc in {green ar_green yellow red white}} {
            incr rcs($rc)
        } else {
            incr rcs(other)
        }
        if {$status eq "proven" && $rc eq "red"} { lappend vacuous $name }
    }

    set notes {}
    if {$total == 0} {
        lappend notes "no assertions were found (no assertion file list, or it contains no assertions)"
    }
    if {$st(undetermined) > 0 || $rcs(yellow) > 0} {
        lappend notes "prove time limit reached, results are partial"
    }
    if {$st(other) > 0 || $rcs(other) > 0} {
        lappend notes "some assertions have an unexpected status, see the TSV"
    }
    if {$prove_result in {overconstrained out_of_memory internal_limit}} {
        lappend notes "prove returned '$prove_result', results are not reliable"
    }

    set out {}
    lappend out "FPV_SUMMARY_BEGIN"
    lappend out "FPV_TSV: [file normalize $tsv_file]"
    lappend out "FPV_REPORT: [file normalize $rpt_file]"
    lappend out "FPV_TOTAL_ASSERTIONS: $total"
    lappend out "FPV_STATUS_PROVEN: $st(proven)"
    lappend out "FPV_STATUS_MARKED_PROVEN: $st(marked_proven)"
    lappend out "FPV_STATUS_CEX: $st(cex)"
    lappend out "FPV_STATUS_UNDETERMINED: $st(undetermined)"
    lappend out "FPV_STATUS_OTHER: $st(other)"
    lappend out "FPV_PROVEN_PCT: [fpv_pct $st(proven) $total]"
    lappend out "FPV_RCS_GREEN: $rcs(green)"
    lappend out "FPV_RCS_AR_GREEN: $rcs(ar_green)"
    lappend out "FPV_RCS_YELLOW: $rcs(yellow)"
    lappend out "FPV_RCS_RED: $rcs(red)"
    lappend out "FPV_RCS_WHITE: $rcs(white)"
    lappend out "FPV_RCS_OTHER: $rcs(other)"
    lappend out "FPV_COVERED_PCT: [fpv_pct $rcs(green) $total]"
    lappend out "FPV_COVERED_PCT_EXCL_WHITE: [fpv_pct $rcs(green) [expr {$total - $rcs(white)}]]"
    lappend out "FPV_VACUOUS_PROOFS: [llength $vacuous]"
    foreach name $vacuous { lappend out "FPV_VACUOUS: $name" }
    foreach note $notes   { lappend out "FPV_NOTE: $note" }
    lappend out "FPV_SUMMARY_END"
    puts [join $out "\n"]
}
fpv_summary $records $prove_result $TSV_FILE $RPT_FILE

exit -force 0
