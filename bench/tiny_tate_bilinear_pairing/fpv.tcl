# =============================================================================
# fpv.tcl - Jasper FPV run for tiny_tate_bilinear_pairing
#
# Reports "Proven %"  = proven assertions / all assertions
#         "Covered %" = assertions whose precondition is reachable
#                       (related_cover_status green) / all assertions.
#                       This is not code coverage.
#
# Run from the design directory (the one holding this script, rtl/ and the .f
# files; the paths in the .f are relative to it):
#     jg -batch fpv.tcl [-proj <dir>]
#
# Outputs: ./<design>.fpv.tsv  one row per assertion (primary result)
#          stdout              FPV_SUMMARY_BEGIN ... FPV_SUMMARY_END
#          ./<design>.fpv.rpt  Jasper's own report
# Exit status: 0 = run completed, 1 = setup or prove error (see FPV_ERROR).
#
# Assumptions
#   Top       pairing (rtl/pairing.v). It is the only module that no other
#             module instantiates; it wraps "tiny", the computing core.
#   Files     tiny_tate_bilinear_pairing.f is used unchanged: all of rtl/,
#             +incdir+./rtl, no +define+, nothing excluded.
#             tiny_tate_bilinear_pairing_sva.f is optional and is analyzed
#             after it when it exists.
#   Language  analyze -sv. The RTL is Verilog-2001 and parses in that mode.
#   Clock     clk, the only clock; every always block uses posedge clk.
#   Reset     reset, the only reset; synchronous and active high. It goes from
#             the port to the flops without inversion: pairing.v "tiny0 (clk,
#             reset, ...)", tiny.v fsm0/pe0, then "if (reset) state<=START"
#             in fsm.v and "if (reset) R1 <= 0" in pe.v.
#             Jasper holds reset inactive during the proof.
#   No reset  These flops have no reset by design: reg_in and reg_out
#             (pairing.v), pe (fsm.v), a_dout and b_dout (ram.v) and the
#             output registers of rom and const. The ones that do not settle
#             while reset is held start at arbitrary values, so assertions
#             that read them can fail in the first cycles.
#   RAM       ram.v "mem" (64 x 198 = 12672 bits, written from two always
#             blocks) needs "elaborate -abstract_ram", which models it with
#             Jasper's multiport RAM proof accelerator. The alternatives give
#             false counterexamples on a plain write-then-read-back check:
#             by default Jasper black-boxes arrays above 2048 bits, and with a
#             larger -bbox_a the two writers become conflicting drivers
#             (VDB-1000). The log still prints "automatically BLACK-BOXED"
#             (VERI-9033) for mem before the replacement.
#             The RAM starts with arbitrary contents. Jasper ignores the
#             initial block that clears it, and the documentation loads the
#             operands while reset is asserted, so any contents are legal when
#             reset is released.
# =============================================================================

# ----------------------------------------------------------------- settings ---
set DESIGN_NAME      tiny_tate_bilinear_pairing
set TOP              pairing
set DESIGN_F         ${DESIGN_NAME}.f
set SVA_F            ${DESIGN_NAME}_sva.f
set CLOCKS           {clk}
# Expressions for the asserted state, one list element each; {} = reset -none
set RESET_EXPRS      {reset}
# Hard wall clock cap for the whole prove, shared by all assertions and covers.
# Properties not solved (or not even tried) by then are left unsolved.
set PROVE_TIME_LIMIT 10m
# Time an engine spends on one property in the first scan. It grows 10x per scan
# (Jasper's default factor) until PROVE_TIME_LIMIT stops the run.
set PROP_TIME_LIMIT  1s
set EXPECTED_BBOX    {}  ;# modules that may lack source; any other one is an error
# 1 = elaborate -abstract_ram; needed to model ram.v correctly, see header
set ABSTRACT_RAM     1
# 1 = also create :witness1 covers, which give assertions without a
# precondition a reachability check (costs extra proof time)
set WITNESS_COVERS   0
# ------------------------------------------------------------------------------

set TSV_FILE [file join [pwd] ${DESIGN_NAME}.fpv.tsv]
set RPT_FILE [file join [pwd] ${DESIGN_NAME}.fpv.rpt]

proc fpv_fail {step msg} {
    puts "FPV_ERROR: $step: $msg"
    exit -force 1
}

proc fpv_pct {num den} {
    if {$den == 0} { return "N/A" }
    return [format %.2f [expr {100.0 * $num / $den}]]
}

clear -all

# Remove old results, so that a failed run cannot leave stale ones behind
if {[catch {file delete -force $TSV_FILE $RPT_FILE} msg]} {
    fpv_fail "delete old outputs" $msg
}

# ------------------------------------------------------- analyze, elaborate ---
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
if {$ABSTRACT_RAM} {
    lappend elab_cmd -abstract_ram
}
if {$WITNESS_COVERS} {
    lappend elab_cmd -create_related_covers {precondition witness}
}
if {[catch $elab_cmd msg]} {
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

# ------------------------------------------------------------ clock, reset ---
foreach c $CLOCKS {
    if {[catch {clock $c} msg]} { fpv_fail "clock $c" $msg }
}
if {[llength $RESET_EXPRS]} {
    set reset_cmd [concat [list reset -expression] $RESET_EXPRS]
} else {
    set reset_cmd [list reset -none]
}
if {[catch $reset_cmd msg]} { fpv_fail "reset" $msg }

# ------------------------------------------------------------------- prove ---
# Do not use "prove -asserts": it would leave the precondition covers unproven.
if {[catch {
    # No set_prove_per_property_max_time_limit: the per-property limit may grow,
    # the overall limit ends the run.
    set_prove_time_limit $PROVE_TIME_LIMIT
    set_prove_per_property_time_limit $PROP_TIME_LIMIT
} msg]} {
    fpv_fail "set prove time limits" $msg
}
if {[catch {
    set asserts   [get_property_list -include {type assert disabled 0}]
    set provables [concat $asserts [get_property_list -include {type cover disabled 0}]]
} msg]} {
    fpv_fail "get_property_list" $msg
}
if {[catch {prove -all} msg]} {
    # With nothing to prove an error is harmless; otherwise it is a real one
    if {[llength $provables] > 0} { fpv_fail "prove" $msg }
    puts "FPV_INFO: no properties to prove: $msg"
} else {
    puts "FPV_INFO: prove returned: $msg"
}

# ----------------------------------------------------- per-assertion table ---
foreach k {proven marked_proven cex undetermined other} { set n_status($k) 0 }
foreach k {green ar_green yellow red white other}       { set n_rcs($k) 0 }
set total   [llength $asserts]
set vacuous {}

if {[catch {
    set fh [open $TSV_FILE w]
    puts $fh [join {name status related_cover_status bound engine time_s} "\t"]
    foreach a $asserts {
        set st     [get_property_info $a -list status]
        set rcs    [get_property_info $a -list related_cover_status]
        set bound  [get_property_info $a -list min_length]
        set engine [get_property_info $a -list engine]
        set time_s [get_property_info $a -list time]
        if {[string is double -strict $time_s]} {
            set time_s [format %.3f $time_s]
        }
        puts $fh [join [list $a $st $rcs $bound $engine $time_s] "\t"]

        switch -exact -- $st {
            proven - marked_proven - undetermined { incr n_status($st) }
            cex - ar_cex { incr n_status(cex) }
            default      { incr n_status(other) }
        }
        switch -exact -- $rcs {
            green - ar_green - yellow - red - white { incr n_rcs($rcs) }
            default { incr n_rcs(other) }
        }
        if {$st eq "proven" && $rcs eq "red"} { lappend vacuous $a }
    }
    close $fh
} msg]} {
    fpv_fail "write $TSV_FILE" $msg
}

if {[catch {report -all -force -file $RPT_FILE} msg]} {
    fpv_fail "report" $msg
}

# ----------------------------------------------------------------- summary ---
puts "FPV_SUMMARY_BEGIN"
puts "FPV_TSV: $TSV_FILE"
puts "FPV_REPORT: $RPT_FILE"
puts "FPV_TOTAL_ASSERTIONS: $total"
puts "FPV_STATUS_PROVEN: $n_status(proven)"
puts "FPV_STATUS_MARKED_PROVEN: $n_status(marked_proven)"
puts "FPV_STATUS_CEX: $n_status(cex)"
puts "FPV_STATUS_UNDETERMINED: $n_status(undetermined)"
puts "FPV_STATUS_OTHER: $n_status(other)"
puts "FPV_PROVEN_PCT: [fpv_pct $n_status(proven) $total]"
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
    puts "FPV_NOTE: no assertions found (is $SVA_F missing?)"
}
if {$n_status(undetermined) > 0 || $n_rcs(yellow) > 0} {
    puts "FPV_NOTE: prove time limit reached, results are partial"
}
puts "FPV_SUMMARY_END"

exit -force 0
