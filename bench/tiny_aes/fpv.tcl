# fpv.tcl - Jasper FPV run reporting "Proven %" and "Covered %" for tiny_aes
#
# Run from the directory that holds this script (the paths in tiny_aes.f are
# relative to it):
#     jg -batch fpv.tcl [-proj <dir>]
#
# Outputs: ./tiny_aes.fpv.tsv (one row per assertion), ./tiny_aes.fpv.rpt
# (Jasper report) and the FPV_ lines on stdout. Exit status: 0 = the run
# completed (whatever the proof results), 1 = a step failed (FPV_ERROR line).
#
# Assumptions
#   Top module : aes_128 (rtl/aes_128.v:17), the only module that no other
#                module instantiates.
#   Clocks     : clk, posedge. It is the only clock; every always block in
#                rtl/ is "always @ (posedge clk)".
#   Resets     : none. The design has no reset port, no reset logic and no
#                initial blocks, so "reset -none" is used. All flops are pure
#                pipeline stages and start at ARBITRARY values. Outputs are
#                meaningful only once the pipeline has been filled from the
#                inputs; assertions that read flops or use $past in the first
#                cycles can fail with short cexes. These are reported, not
#                hidden by assumptions.
#   Language   : Verilog-2001 sources, analyzed with -sv.
#   File lists : tiny_aes.f (design, used unchanged), then tiny_aes_sva.f if
#                it exists. The latter is optional.
#   Excluded   : nothing; rtl/ has no testbench or vendor files.
#   Defines    : none.
#
# Covered % is precondition reachability, not code coverage: the share of
# assertions whose related_cover_status is "green".
# Tested with Jasper 2026.03. Jasper replaces Tcl's "clock" command.

# ---------------------------------------------------------------------------
# Settings
# ---------------------------------------------------------------------------
set DESIGN_NAME      tiny_aes
set TOP              aes_128
set DESIGN_F         ${DESIGN_NAME}.f
set SVA_F            ${DESIGN_NAME}_sva.f
set CLOCKS           {clk}
# List of expressions, each describing the ASSERTED state; empty = reset -none
set RESETS           {}
# Hard wall clock cap for the whole prove, shared by all assertions and covers.
# Properties not solved (or not even tried) by then are left unsolved.
set PROVE_TIME_LIMIT 10m
# Time an engine spends on one property in the first scan. It grows 10x per scan
# (Jasper's default factor) until PROVE_TIME_LIMIT stops the run.
set PROP_TIME_LIMIT  1s
set EXPECTED_BBOX    {}  ;# modules that may lack source; any other one is an error
# 1 = also create :witness1 covers, which give assertions without a
# precondition a reachability check (extra proof cost)
set WITNESS_COVERS   0

set TSV_FILE [file join [pwd] ${DESIGN_NAME}.fpv.tsv]
set RPT_FILE [file join [pwd] ${DESIGN_NAME}.fpv.rpt]

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
proc fpv_fail {step msg} {
    puts "FPV_ERROR: $step: $msg"
    exit -force 1
}

# One attribute of a property. Jasper raises an error if the property has no
# value for the attribute; return $default then.
proc fpv_attr {prop attr default} {
    if {[catch {get_property_info $prop -list $attr} val]} { return $default }
    return [string trim $val]
}

proc fpv_pct {num den} {
    if {$den == 0} { return "N/A" }
    return [format %.2f [expr {100.0 * $num / $den}]]
}

# ---------------------------------------------------------------------------
# Setup
# ---------------------------------------------------------------------------
clear -all

# Don't leave results of an earlier run behind if this one fails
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
# Proof
# ---------------------------------------------------------------------------
# No set_prove_per_property_max_time_limit: the per-property limit may grow,
# the overall limit ends the run.
set_prove_time_limit $PROVE_TIME_LIMIT
set_prove_per_property_time_limit $PROP_TIME_LIMIT

# Nothing to prove is not an error, so prove is skipped only when the design
# has no properties of any kind. Otherwise every prove error is fatal.
set prove_result "no_properties"
if {[llength [get_property_list]] > 0} {
    if {[catch {prove -all} prove_result]} { fpv_fail "prove" $prove_result }
    puts "FPV_INFO: prove returned $prove_result"
} else {
    puts "FPV_INFO: no properties in the design, prove skipped"
}

# ---------------------------------------------------------------------------
# Per-assertion table, and the counts taken from the same records
# ---------------------------------------------------------------------------
set asserts [get_property_list -include {type assert disabled 0}]
set total   [llength $asserts]

foreach k {proven marked_proven cex undetermined other} { set st($k) 0 }
foreach k {green ar_green yellow red white other}       { set rc($k) 0 }
set vacuous {}

if {[catch {open $TSV_FILE w} fh]} { fpv_fail "open $TSV_FILE" $fh }
puts $fh [join {name status related_cover_status bound engine time_s} "\t"]
foreach a $asserts {
    set status [fpv_attr $a status unknown]
    set rcs    [fpv_attr $a related_cover_status unknown]
    set bound  [fpv_attr $a min_length ""]
    set engine [fpv_attr $a engine ""]
    set time_s [fpv_attr $a time ""]
    if {[string is double -strict $time_s]} { set time_s [format %.3f $time_s] }
    puts $fh [join [list $a $status $rcs $bound $engine $time_s] "\t"]

    switch -exact -- $status {
        proven        { incr st(proven) }
        marked_proven { incr st(marked_proven) }
        cex           -
        ar_cex        { incr st(cex) }
        undetermined  { incr st(undetermined) }
        default       { incr st(other) }
    }
    if {$rcs ne "other" && [info exists rc($rcs)]} {
        incr rc($rcs)
    } else {
        incr rc(other)
    }
    if {$status eq "proven" && $rcs eq "red"} { lappend vacuous $a }
}
close $fh

if {[catch {report -all -force -file $RPT_FILE} msg]} { fpv_fail "report" $msg }

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------
set notes {}
if {$total == 0} {
    lappend notes "no assertions found (is $SVA_F missing or empty?)"
}
if {$st(undetermined) > 0 || $rc(yellow) > 0} {
    lappend notes "prove time limit reached, results are partial (limit $PROVE_TIME_LIMIT, prove returned $prove_result)"
}
if {$st(other) > 0 || $rc(other) > 0} {
    lappend notes "some assertions have an unexpected status or related_cover_status, see the TSV"
}
if {$prove_result in {overconstrained out_of_memory internal_limit stopped_by_user unprocessed}} {
    lappend notes "prove returned $prove_result"
}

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
foreach n $notes   { puts "FPV_NOTE: $n" }
puts "FPV_SUMMARY_END"

exit -force 0
