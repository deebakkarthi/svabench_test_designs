# Jasper FPV script for openMSP430: reports Proven % and Covered %
# (precondition reachability per assertion, not code coverage).
#
# Run from the directory that holds this file (the paths in openmsp430.f are
# relative to it):
#     jg -batch fpv.tcl [-proj <dir>]
# Written for Jasper 2026.03.
#
# Outputs: ./openmsp430.fpv.tsv   one line per assertion (primary result)
#          stdout, ^FPV_          summary derived from the same records
#          ./openmsp430.fpv.rpt   Jasper's own report
#
# Assumptions
# - Top: openMSP430 (rtl/openMSP430.v). Nothing instantiates it.
# - Files: openmsp430.f, used as is. It has every module in rtl/;
#   openMSP430_defines.v and openMSP430_undefines.v are `included through
#   +incdir+./rtl. No files are excluded. openmsp430_sva.f is analyzed after
#   it when it exists. No defines are added.
# - Language: -sv (the sources are Verilog-2001).
# - Configuration: openMSP430_defines.v as shipped. ASIC is commented out
#   (line 307), so this is the FPGA configuration: no clock gating, clock
#   muxes, dividers or scan muxes. MULTIPLIER, WATCHDOG, NMI, IRQ_64 and
#   DBG_EN with DBG_UART are on; DBG_I2C and the hardware breakpoints are off.
# - Clock: dco_clk only. mclk, smclk, aclk and dbg_clk are all plain copies of
#   it (rtl/omsp_clock_module.v:560, 618, 710, 858, 927).
#   lfxt_clk is deliberately NOT declared as a clock. In this configuration it
#   clocks no flop: it is data, sampled by an mclk synchronizer and edge
#   detected (omsp_clock_module.v:465-478). Left free, it can toggle at any
#   rate. Declared as a clock it would be tied to dco_clk's phase.
#   With ASIC defined it is a real clock: add it to CLOCKS then.
# - Reset: reset_n, asynchronous, active low, so asserted is ~reset_n.
#   por_a = !reset_n (omsp_clock_module.v:952) goes to omsp_sync_reset, whose
#   flops are set by "posedge rst_a" (omsp_sync_reset.v). That gives por, and
#   por gives dbg_rst and puc_rst, all active high. These are internal and
#   are not declared.
#   por, dbg_rst and puc_rst are released a few cycles AFTER reset_n, so the
#   first cycles of every trace still have the internal resets asserted.
#   puc_rst can also be asserted again later (watchdog, debug interface).
# - Multiplier: by default Jasper black-boxes every multiply operator
#   (WNL018), which leaves the hardware multiplier's product
#   (rtl/omsp_multiplier.v:395, 17x9 = 26 input bits) free and would give
#   false counterexamples. BBOX_MUL (elaborate -bbox_mul) keeps it as logic.
#   It is set to 64 rather than 26 because the switch also applies to "*" in
#   assertion files, where 32x32-bit reference products are likely. If WNL018
#   still shows up in the log, raise it.
# - Inputs are unconstrained: pmem_dout, dmem_dout, per_dout, irq, cpu_en,
#   dbg_en and so on are free in every cycle.

# ---------------------------------------------------------------------------
# Settings
# ---------------------------------------------------------------------------
set DESIGN_NAME       openmsp430
set TOP               openMSP430
set DESIGN_FLIST      ${DESIGN_NAME}.f
set SVA_FLIST         ${DESIGN_NAME}_sva.f     ;# optional, may not exist
set CLOCKS            {dco_clk}
set RESET_EXPR        {~reset_n}               ;# asserted state; {} = reset -none
# Hard wall clock cap for the whole prove, shared by all assertions and covers.
# Properties not solved (or not even tried) by then are left unsolved.
set PROVE_TIME_LIMIT 10m
# Time an engine spends on one property in the first scan. It grows 10x per scan
# (Jasper's default factor) until PROVE_TIME_LIMIT stops the run.
set PROP_TIME_LIMIT   1s
set EXPECTED_BBOX    {}  ;# modules that may lack source; any other one is an error
set BBOX_MUL          64                       ;# keep multipliers up to this many input bits
set WITNESS_COVERS    0                        ;# 1 = also create :witness covers

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
proc fpv_fail {step msg} {
    puts "FPV_ERROR: $step: $msg"
    exit -force 1
}
proc fpv_pct {num den} {
    if {$den == 0} { return "N/A" }
    return [format "%.2f" [expr {100.0 * $num / $den}]]
}

set TSV_FILE [file join [pwd] ${DESIGN_NAME}.fpv.tsv]
set RPT_FILE [file join [pwd] ${DESIGN_NAME}.fpv.rpt]

# Don't let results of an earlier run survive a failing one.
if {[catch {file delete -force $TSV_FILE $RPT_FILE} msg]} { fpv_fail "delete old outputs" $msg }

# ---------------------------------------------------------------------------
# Analyze and elaborate
# ---------------------------------------------------------------------------
clear -all

if {[catch {analyze -sv -f $DESIGN_FLIST} msg]} { fpv_fail "analyze $DESIGN_FLIST" $msg }

if {[file exists $SVA_FLIST]} {
    puts "FPV_INFO: found $SVA_FLIST"
    if {[catch {analyze -sv -f $SVA_FLIST} msg]} { fpv_fail "analyze $SVA_FLIST" $msg }
} else {
    puts "FPV_INFO: $SVA_FLIST not found, no assertions analyzed from it"
}

# Precondition covers are on by default; -no_type_properties keeps
# tool-generated properties out of the assertion count.
set elab_args [list -top $TOP -bbox 1 -bbox_mul $BBOX_MUL -no_type_properties]
if {$WITNESS_COVERS} { lappend elab_args -create_related_covers {precondition witness} }
if {[catch {elaborate {*}$elab_args} msg]} { fpv_fail "elaborate" $msg }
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

# ---------------------------------------------------------------------------
# Clocks and reset
# ---------------------------------------------------------------------------
foreach c $CLOCKS {
    if {[catch {clock $c} msg]} { fpv_fail "clock $c" $msg }
}
if {$RESET_EXPR eq ""} {
    if {[catch {reset -none} msg]} { fpv_fail "reset -none" $msg }
} else {
    if {[catch {reset -expression $RESET_EXPR} msg]} { fpv_fail "reset $RESET_EXPR" $msg }
}

# ---------------------------------------------------------------------------
# Prove (assertions and their related covers)
# ---------------------------------------------------------------------------
if {[catch {
    # No set_prove_per_property_max_time_limit: the per-property limit may grow,
    # the overall limit ends the run.
    set_prove_time_limit $PROVE_TIME_LIMIT
    set_prove_per_property_time_limit $PROP_TIME_LIMIT
} msg]} { fpv_fail "set prove time limits" $msg }

# With no properties at all, "prove -all" returns "no_properties" and is not a
# Tcl error, so any error caught here is a real one. In that case it also skips
# the reset analysis (no IRS018 line in the log).
if {[catch {prove -all} msg]} { fpv_fail "prove" $msg }
puts "FPV_INFO: prove returned: $msg"

# ---------------------------------------------------------------------------
# Collect one record per assertion, write the TSV
# ---------------------------------------------------------------------------
set records {}
if {[catch {
    foreach a [get_property_list -include {type assert disabled 0}] {
        set rec [list $a]
        foreach attr {status related_cover_status min_length engine time} {
            lappend rec [get_property_info $a -list $attr]
        }
        # time_s: three decimals
        set t [lindex $rec 5]
        if {[string is double -strict $t]} { lset rec 5 [format "%.3f" $t] }
        lappend records $rec
    }
} msg]} { fpv_fail "collect results" $msg }

if {[catch {
    set fh [open $TSV_FILE w]
    puts $fh [join {name status related_cover_status bound engine time_s} "\t"]
    foreach rec $records { puts $fh [join $rec "\t"] }
    close $fh
} msg]} { fpv_fail "write $TSV_FILE" $msg }

if {[catch {report -all -force -file $RPT_FILE} msg]} { fpv_fail "report" $msg }

# ---------------------------------------------------------------------------
# Summary, computed from the same records
# ---------------------------------------------------------------------------
array set st  {proven 0 marked_proven 0 cex 0 undetermined 0 other 0}
array set rcs {green 0 ar_green 0 yellow 0 red 0 white 0 other 0}
set total   [llength $records]
set vacuous {}
foreach rec $records {
    lassign $rec name status cover
    switch -exact -- $status {
        proven - marked_proven - undetermined { incr st($status) }
        cex - ar_cex                          { incr st(cex) }
        default                               { incr st(other) }
    }
    if {$cover ne "other" && [info exists rcs($cover)]} { incr rcs($cover) } else { incr rcs(other) }
    if {$status eq "proven" && $cover eq "red"} { lappend vacuous $name }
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
if {$total == 0} {
    puts "FPV_NOTE: no assertions found (is $SVA_FLIST missing or empty?)"
}
if {$st(undetermined) > 0 || $rcs(yellow) > 0} {
    puts "FPV_NOTE: prove time limit reached, results are partial"
}
if {$st(other) > 0} {
    puts "FPV_NOTE: $st(other) assertion(s) with an unexpected status, see the TSV"
}
puts "FPV_SUMMARY_END"

exit -force 0
