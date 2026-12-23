# Jasper FPV script for sha3 (Keccak-512): reports Proven % and Covered %.
#
# Run from the directory that holds this file (bench/sha3); the paths in the
# .f files are relative to it:
#     jg -batch fpv.tcl [-proj <dir>]
#
# Assumptions, all taken from the sources:
#   Top      keccak. No other module instantiates it; it instantiates padder
#            and f_permutation, which instantiate padder1, rconst and round.
#   Clock    clk, posedge. The only clock; every always block with state uses it.
#   Reset    reset, synchronous, active high. It goes from the port to the flops
#            unmodified and each one is written as "if (reset) <reg> <= 0".
#            All flops are reset. There is no other reset.
#   Files    sha3.f as is (all files in rtl/, +incdir+./rtl), then
#            sha3_sva.f if it exists. Nothing is excluded.
#   Language SystemVerilog (-sv); the RTL is plain Verilog-2001.
#   Defines  none on the command line. The RTL has no `ifdef.
#   Inputs   unconstrained. Comments in keccak.v describe rules for the user of
#            the core (is_last is 0 when in_ready is 0, hold "in" until it is
#            accepted). They are NOT assumed here; if an assertion depends on
#            them, the assumption belongs with the assertions.
#
# Outputs: ./<design>.fpv.tsv (one line per assertion), ./<design>.fpv.rpt
# (Jasper report) and the FPV_SUMMARY block on stdout (grep '^FPV_').
# Exit status: 0 when the run completed, whatever the proof results; 1 on error.

# ---------------------------------------------------------------- parameters
set DESIGN_NAME      sha3
set TOP              keccak
# Design file lists, analyzed in this order
set DESIGN_FILELISTS [list ${DESIGN_NAME}.f]
# Assertion file list, analyzed after the design if the file exists
set SVA_FILELIST     ${DESIGN_NAME}_sva.f
# Primary clock inputs
set CLOCKS           {clk}
# Expressions for the asserted state, one list element each; {} = reset -none
set RESETS           {reset}
# Hard wall clock cap for the whole prove, shared by all assertions and covers.
# Properties not solved (or not even tried) by then are left unsolved.
set PROVE_TIME_LIMIT 10m
# Time an engine spends on one property in the first scan. It grows 10x per scan
# (Jasper's default factor) until PROVE_TIME_LIMIT stops the run.
set PROP_TIME_LIMIT  1s
set EXPECTED_BBOX    {}  ;# modules that may lack source; any other one is an error
# 1 = also create :witness1 covers, which give assertions without a
# precondition a reachability check (extra proof time)
set WITNESS_COVERS   0

# -------------------------------------------------------------------- setup
proc fpv_fail {step msg} {
    puts "FPV_ERROR: $step: $msg"
    exit -force 1
}

set TSV [file normalize ./${DESIGN_NAME}.fpv.tsv]
set RPT [file normalize ./${DESIGN_NAME}.fpv.rpt]
# Do not leave old results behind if this run fails
if {[catch {file delete -force $TSV $RPT} msg]} { fpv_fail "delete old outputs" $msg }

clear -all

foreach f $DESIGN_FILELISTS {
    if {[catch {analyze -sv -f $f} msg]} { fpv_fail "analyze $f" $msg }
}

if {[file exists $SVA_FILELIST]} {
    puts "FPV_INFO: found $SVA_FILELIST"
    if {[catch {analyze -sv -f $SVA_FILELIST} msg]} { fpv_fail "analyze $SVA_FILELIST" $msg }
} else {
    puts "FPV_INFO: $SVA_FILELIST not found, no assertions analyzed from it"
}

# Precondition covers are on by default; they are what Covered % is based on
set elab_opts [list -top $TOP -bbox 1 -no_type_properties]
if {$WITNESS_COVERS} {
    lappend elab_opts -create_related_covers {precondition witness}
}
if {[catch {elaborate {*}$elab_opts} msg]} { fpv_fail elaborate $msg }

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
    if {[catch {reset -none} msg]} { fpv_fail reset $msg }
} else {
    if {[catch {reset -expression {*}$RESETS} msg]} { fpv_fail reset $msg }
}

# -------------------------------------------------------------------- prove
if {[catch {
    # No set_prove_per_property_max_time_limit: the per-property limit may grow,
    # the overall limit ends the run.
    set_prove_time_limit $PROVE_TIME_LIMIT
    set_prove_per_property_time_limit $PROP_TIME_LIMIT
} msg]} { fpv_fail "set prove time limits" $msg }

# With no properties this succeeds and does nothing (checked with Jasper
# 2026.03), so any error here is a real one.
if {[catch {prove -all} msg]} { fpv_fail prove $msg }

if {[catch {set asserts [get_property_list -include {type assert disabled 0}]} msg]} {
    fpv_fail get_property_list $msg
}

# ------------------------------------------------------- per-assertion table
foreach s {proven marked_proven cex undetermined other} { set n_st($s) 0 }
foreach r {green ar_green yellow red white other}       { set n_rcs($r) 0 }
set vacuous {}
set total 0

if {[catch {
    set fh [open $TSV w]
    puts $fh [join {name status related_cover_status bound engine time_s} "\t"]
    foreach a $asserts {
        set st  [get_property_info $a -list status]
        set rcs [get_property_info $a -list related_cover_status]
        set bnd [get_property_info $a -list min_length]
        set eng [get_property_info $a -list engine]
        set tim [get_property_info $a -list time]
        if {[string is double -strict $tim]} { set tim [format %.3f $tim] }
        puts $fh [join [list $a $st $rcs $bnd $eng $tim] "\t"]

        incr total
        switch -exact -- $st {
            proven        { incr n_st(proven) }
            marked_proven { incr n_st(marked_proven) }
            cex - ar_cex  { incr n_st(cex) }
            undetermined  { incr n_st(undetermined) }
            default       { incr n_st(other) }
        }
        if {$rcs ne "other" && [info exists n_rcs($rcs)]} {
            incr n_rcs($rcs)
        } else {
            incr n_rcs(other)
        }
        if {$st eq "proven" && $rcs eq "red"} { lappend vacuous $a }
    }
    close $fh
} msg]} { fpv_fail "write $TSV" $msg }

if {[catch {report -all -force -file ./${DESIGN_NAME}.fpv.rpt} msg]} { fpv_fail report $msg }

# ------------------------------------------------------------------ summary
proc fpv_pct {num den} {
    if {$den == 0} { return N/A }
    return [format %.2f [expr {100.0 * $num / $den}]]
}

puts "FPV_SUMMARY_BEGIN"
puts "FPV_TSV: $TSV"
puts "FPV_REPORT: $RPT"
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
    puts "FPV_NOTE: no assertions found (is $SVA_FILELIST missing, or are its checkers not bound?)"
}
if {$n_st(undetermined) > 0 || $n_rcs(yellow) > 0} {
    puts "FPV_NOTE: prove time limit reached, results are partial"
}
if {$n_st(other) > 0} {
    puts "FPV_NOTE: $n_st(other) assertion(s) with an unexpected status, see the TSV"
}
puts "FPV_SUMMARY_END"

exit -force 0
