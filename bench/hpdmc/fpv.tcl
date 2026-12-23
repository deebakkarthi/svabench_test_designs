# Jasper FPV script for hpdmc: reports "Proven %" and "Covered %".
#
# Run from the directory that holds this file (bench/hpdmc); the paths in
# hpdmc.f are relative to it:
#     jg -batch fpv.tcl [-proj <dir>]
#
# Outputs: ./hpdmc.fpv.tsv  one line per assertion (primary result)
#          stdout           summary, every line prefixed FPV_
#          ./hpdmc.fpv.rpt  Jasper's own report
#
# Assumptions
#   Top       hpdmc, the only module that no other module instantiates.
#             Parameters at their defaults (sdram_depth 26, columndepth 8).
#   Files     hpdmc.f used as is (it gives +incdir+./rtl, no defines). All of
#             rtl/ is listed, nothing is excluded. hpdmc_sva.f is analyzed
#             after it whenever that file exists.
#   Language  analyze -sv (the sources are Verilog-2001 with escaped \do).
#   Clocks    sys_clk clocks every flop (posedge only).
#             dqs_clk is deliberately not declared: it clocks no flop, it is
#             only driven out on sdram_dqs (hpdmc_ddrio.v:42). Jasper treats
#             it as a free input, so sdram_dqs is unconstrained while driven.
#   Resets    sys_rst, active high, synchronous (hpdmc_ctlif.v:64-65).
#             sdram_rst is not a port. It is a register that sys_rst sets to 1
#             (hpdmc_ctlif.v:69) and that resets the rest of the controller
#             one cycle later. Jasper iterates reset until the flops settle,
#             so this second stage is covered by the sys_rst expression.
#             After reset sdram_rst and bypass stay 1 until software clears
#             them with a WISHBONE write to address 0; no assumption forces
#             that write, the solver has to find it.
#   No reset  Flops without a reset start at arbitrary values, among them the
#             SDRAM command registers and idelay_* in ctlif, the
#             precharge/activate/autorefresh counters and openrows in mgmt.
#   Black     The Xilinx primitives IDDR, ODDR and IDELAY have no source here.
#   boxes     Their outputs are free, so fml_do, sdram_dqm and the data on
#             sdram_dq are unconstrained.
#   Inputs    No assumptions on the WISHBONE or FML inputs: any protocol
#             constraints must come with the assertions.

# ---------------------------------------------------------------- settings --
set DESIGN_NAME       hpdmc
set TOP               hpdmc
set DESIGN_FLISTS     [list ${DESIGN_NAME}.f]
set SVA_FLIST         ${DESIGN_NAME}_sva.f       ;# optional, used if present
set CLOCKS            {sys_clk}
set RESET_EXPR        {sys_rst}                  ;# asserted state; {} = reset -none
# Hard wall clock cap for the whole prove, shared by all assertions and covers.
# Properties not solved (or not even tried) by then are left unsolved.
set PROVE_TIME_LIMIT 10m
# Time an engine spends on one property in the first scan. It grows 10x per scan
# (Jasper's default factor) until PROVE_TIME_LIMIT stops the run.
set PROP_TIME_LIMIT   1s
set WITNESS_COVERS    0                          ;# 1 = also create :witness1 covers
set EXPECTED_BBOX     {IDDR ODDR IDELAY}         ;# vendor primitives without source

# ----------------------------------------------------------------- helpers --
proc fpv_fail {step msg} {
    puts "FPV_ERROR: $step: $msg"
    exit -force 1
}

proc fpv_pct {num den} {
    if {$den == 0} { return "N/A" }
    return [format %.2f [expr {100.0 * $num / $den}]]
}

# ------------------------------------------------------------------- setup --
set tsv_file [file join [pwd] ${DESIGN_NAME}.fpv.tsv]
set rpt_file [file join [pwd] ${DESIGN_NAME}.fpv.rpt]
# A failed run must not leave the results of an older one behind.
file delete -force $tsv_file $rpt_file

clear -all

foreach f $DESIGN_FLISTS {
    if {[catch {analyze -sv -f $f} msg]} { fpv_fail "analyze $f" $msg }
}

if {[file exists $SVA_FLIST]} {
    puts "FPV_INFO: found $SVA_FLIST"
    if {[catch {analyze -sv -f $SVA_FLIST} msg]} { fpv_fail "analyze $SVA_FLIST" $msg }
} else {
    puts "FPV_INFO: $SVA_FLIST not found, no assertions analyzed from it"
}

# Precondition covers are created by default; they are what Covered % needs.
set elab_args [list -top $TOP -bbox 1 -no_type_properties]
if {$WITNESS_COVERS} {
    lappend elab_args -create_related_covers {precondition witness}
}
if {[catch {elaborate {*}$elab_args} msg]} { fpv_fail "elaborate" $msg }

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
if {[llength $RESET_EXPR] == 0} {
    if {[catch {reset -none} msg]} { fpv_fail "reset -none" $msg }
} else {
    if {[catch {reset -expression $RESET_EXPR} msg]} { fpv_fail "reset" $msg }
}

# ------------------------------------------------------------------- prove --
if {[catch {
    # No set_prove_per_property_max_time_limit: the per-property limit may grow,
    # the overall limit ends the run.
    set_prove_time_limit $PROVE_TIME_LIMIT
    set_prove_per_property_time_limit $PROP_TIME_LIMIT
} msg]} {
    fpv_fail "set prove time limits" $msg
}

# Everything prove -all would work on: assertions, their related covers and
# user covers.
set num_props [llength [get_property_list -include {type {assert cover} disabled 0}]]
set prove_failed [catch {prove -all} prove_result]
puts "FPV_INFO: prove -all returned: $prove_result"
if {$prove_failed || $prove_result in {failed aborted}} {
    if {$num_props > 0} { fpv_fail "prove" $prove_result }
    puts "FPV_INFO: there are no properties to prove, prove result ignored"
}

# ----------------------------------------------------------------- results --
if {[catch {
    set asserts [get_property_list -include {type assert disabled 0}]
    set records {}
    foreach a $asserts {
        set rec [list $a]
        foreach attr {status related_cover_status min_length engine time} {
            lappend rec [get_property_info $a -list $attr]
        }
        lappend records $rec
    }
} msg]} { fpv_fail "collect results" $msg }

foreach k {proven marked_proven cex undetermined other} { set st($k) 0 }
foreach k {green ar_green yellow red white other}       { set rc($k) 0 }
set total 0
set vacuous {}

if {[catch {
    set fh [open $tsv_file w]
    puts $fh [join {name status related_cover_status bound engine time_s} \t]
    foreach rec $records {
        lassign $rec name status rcs bound engine time
        if {[string is double -strict $time]} { set time [format %.3f $time] }
        puts $fh [join [list $name $status $rcs $bound $engine $time] \t]

        incr total
        switch -exact -- $status {
            proven - marked_proven - undetermined { incr st($status) }
            cex - ar_cex                          { incr st(cex) }
            default                               { incr st(other) }
        }
        if {$rcs in {green ar_green yellow red white}} {
            incr rc($rcs)
        } else {
            incr rc(other)
        }
        if {$status eq "proven" && $rcs eq "red"} { lappend vacuous $name }
    }
    close $fh
} msg]} { fpv_fail "write $tsv_file" $msg }

if {[catch {report -all -force -file $rpt_file} msg]} { fpv_fail "report" $msg }

# ----------------------------------------------------------------- summary --
puts "FPV_SUMMARY_BEGIN"
puts "FPV_TSV: $tsv_file"
puts "FPV_REPORT: $rpt_file"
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
foreach v $vacuous { puts "FPV_VACUOUS: $v" }
if {$total == 0} {
    puts "FPV_NOTE: no assertions found (is $SVA_FLIST missing?)"
}
if {$st(undetermined) > 0 || $rc(yellow) > 0} {
    puts "FPV_NOTE: prove time limit reached, results are partial"
}
puts "FPV_SUMMARY_END"

exit -force 0
