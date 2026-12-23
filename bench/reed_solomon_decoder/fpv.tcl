# fpv.tcl - Cadence Jasper FPV script for reed_solomon_decoder
#
# Reports Proven % (proven / all assertions) and Covered % (assertions whose
# precondition is reachable / all assertions; this is not code coverage).
#
# Run from the directory that holds this file (the paths in the .f are
# relative to it):
#     jg -batch fpv.tcl [-proj <project dir>]
# Outputs: ./<design>.fpv.tsv, ./<design>.fpv.rpt, FPV_* lines on stdout.
# Exit status: 0 = the run completed (whatever the proof results), 1 = failure.
#
# Assumptions, and where they come from:
#   Top       RS_dec: the only module that no other module instantiates.
#   Files     reed_solomon_decoder.f, used as is; it lists all of rtl/ and no
#             testbench. No files excluded, no defines.
#             reed_solomon_decoder_sva.f is analyzed after it if it exists.
#   Language  Verilog-2001 sources, analyzed with -sv.
#   Clock     clk (RS_dec.v:24), the only clock; every flop uses posedge clk.
#   Reset     reset (RS_dec.v:25), asynchronous, active HIGH: it goes
#             unmodified to every submodule, and the flops use
#             "posedge clk or posedge reset" with "if (reset)", for example
#             RS_dec.v:564-566. There is no other reset.
#   ROMs      Jasper ignores "initial" blocks (warning VERI-1060), and that is
#             where GF_matrix_ascending_binary and GF_matrix_dec get their
#             contents. Left alone, each ROM word is an undriven net: a free
#             input that can change every cycle, so all Galois field results
#             are meaningless. With MODEL_ROMS 1 the script reads the constants
#             from the RTL files and fixes the words with one "assume -env" per
#             ROM instance (9 in total, named rom_contents_<n>). They only
#             restore what the RTL says and restrict no other signal.
#   RAMs      The 4 DP_RAMs have no reset, and Jasper also ignores the
#             "initial" block that zeroes them: they start with arbitrary
#             contents. The data_out registers of RAMs and ROMs have no reset
#             either. Nothing is assumed about them, so assertions that read
#             them before the first write or read can fail.
#   Arrays    The GF_matrix_* ROMs are 256x8 = 2048 bits, which is Jasper's
#             default limit for black-boxing arrays. ARRAY_LIMIT raises it, so
#             that the ROM contents are always modelled.
#   Inputs    Unconstrained. The RTL (RS_dec.v:26) and doc/ require at least
#             8 clocks between CE pulses. This script does not assume that;
#             it belongs in the assertion files (assume property). Without it
#             a cex can come from illegal CE spacing.

# ---------------------------------------------------------------- settings
set DESIGN_NAME      reed_solomon_decoder
set TOP              RS_dec
set DESIGN_FLISTS    [list ${DESIGN_NAME}.f]
# Clock signals, one "clock" command each
set CLOCKS           {clk}
# Asserted state of every reset, e.g. {rst ~rst_n}; empty means "reset -none"
set RESETS           {reset}
# Hard wall clock cap for the whole prove, shared by all assertions and covers.
# Properties not solved (or not even tried) by then are left unsolved.
set PROVE_TIME_LIMIT 10m
# Time an engine spends on one property in the first scan. It grows 10x per scan
# (Jasper's default factor) until PROVE_TIME_LIMIT stops the run.
set PROP_TIME_LIMIT  1s
set EXPECTED_BBOX    {}  ;# modules that may lack source; any other one is an error
# 1 adds :witness1 covers, a reachability check for assertions without
# a precondition too
set WITNESS_COVERS   0
# Black box arrays only above this many bits
set ARRAY_LIMIT      4096
# 1 fixes the ROM words to the constants in the RTL "initial" blocks.
# ROMS: file with the "mem[i]<= 'b...;" lines, number of words, instances
set MODEL_ROMS       1
set ROMS {
    {rtl/GF_matrix_ascending_binary.v 256 {
        input_syndromes_unit.rom_instant
        power_rom_instant1 power_rom_instant2
        power_rom_instant3 power_rom_instant4}}
    {rtl/GF_matrix_dec.v 256 {
        rom_instant_1 rom_instant_2 rom_instant_3 rom_instant_4}}
}
# -------------------------------------------------------- end of settings

proc fpv_fail {step msg} {
    puts "FPV_ERROR: $step: $msg"
    exit -force 1
}

proc fpv_pct {num den} {
    if {$den == 0} { return "N/A" }
    return [format %.2f [expr {100.0 * $num / $den}]]
}

clear -all

# ---- analyze
foreach flist $DESIGN_FLISTS {
    if {[catch {analyze -sv -f $flist} msg]} {
        fpv_fail "analyze $flist" $msg
    }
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

# ---- elaborate
set elab_cmd [list elaborate -top $TOP -bbox 1 -bbox_a $ARRAY_LIMIT -no_type_properties]
if {$WITNESS_COVERS} {
    lappend elab_cmd -create_related_covers {precondition witness}
}
if {[catch $elab_cmd elab_top]} {
    fpv_fail elaborate $elab_top
}
if {$elab_top ne $TOP} {
    fpv_fail elaborate "elaborated top is '$elab_top', expected '$TOP'"
}
puts "FPV_INFO: elaborated top: $elab_top"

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
    if {[catch {clock $c} msg]} { fpv_fail "clock $c" $msg }
}
if {[llength $RESETS] == 0} {
    set reset_cmd [list reset -none]
} else {
    set reset_cmd [concat [list reset -expression] $RESETS]
}
if {[catch $reset_cmd msg]} { fpv_fail $reset_cmd $msg }

# ---- ROM contents, see "ROMs" in the header
if {$MODEL_ROMS} {
    set rom_n 0
    foreach rom $ROMS {
        lassign $rom rom_file rom_words rom_insts
        if {[catch {
            set fh [open $rom_file r]
            set rom_text [read $fh]
            close $fh
        } msg]} { fpv_fail "read $rom_file" $msg }
        set rom_init [regexp -all -inline {mem\[(\d+)\]\s*<=\s*'b([01]{8})\s*;} $rom_text]
        if {[llength $rom_init] != 3 * $rom_words} {
            fpv_fail "read $rom_file" "found [expr {[llength $rom_init] / 3}] ROM words, expected $rom_words"
        }
        foreach inst $rom_insts {
            set terms {}
            foreach {line idx val} $rom_init {
                lappend terms "${inst}.mem\[$idx\] == 8'b$val"
            }
            incr rom_n
            if {[catch {assume -env -name rom_contents_$rom_n [join $terms " && "]} msg]} {
                fpv_fail "assume contents of $inst" $msg
            }
        }
    }
    puts "FPV_INFO: fixed the contents of $rom_n ROM instances"
}

# ---- prove: assertions and their precondition covers
set fpv_notes {}
if {[catch {
    # No set_prove_per_property_max_time_limit: the per-property limit may grow,
    # the overall limit ends the run.
    set_prove_time_limit $PROVE_TIME_LIMIT
    set_prove_per_property_time_limit $PROP_TIME_LIMIT
} msg]} {
    fpv_fail "set prove time limits" $msg
}
set num_props [llength [get_property_list -include {type {assert cover}}]]
if {[catch {prove -all} prove_result]} {
    # Only having no assertions and no covers excuses an error here
    if {$num_props > 0} { fpv_fail prove $prove_result }
    puts "FPV_INFO: prove had no properties to run: $prove_result"
} else {
    puts "FPV_INFO: prove returned: $prove_result"
    # prove reports some failures as a return value, not as a Tcl error
    if {$prove_result in {failed aborted}} {
        fpv_fail prove "returned '$prove_result'"
    }
    if {$prove_result in {overconstrained out_of_memory internal_limit unprocessed}} {
        lappend fpv_notes "prove returned '$prove_result', check the log"
    }
}

# ---- one record per assertion, written to the TSV and counted
set tsv_file [file normalize ./${DESIGN_NAME}.fpv.tsv]
set rpt_file [file normalize ./${DESIGN_NAME}.fpv.rpt]

foreach k {proven marked_proven cex undetermined other} { set n_status($k) 0 }
foreach k {green ar_green yellow red white other}       { set n_rcs($k) 0 }
set total 0
set vacuous {}

if {[catch {
    set asserts [get_property_list -include {type assert disabled 0}]
    set fh [open $tsv_file w]
    puts $fh [join {name status related_cover_status bound engine time_s} "\t"]
    foreach a $asserts {
        set status [lindex [get_property_info $a -list status] 0]
        set rcs    [lindex [get_property_info $a -list related_cover_status] 0]
        set bound  [lindex [get_property_info $a -list min_length] 0]
        set engine [lindex [get_property_info $a -list engine] 0]
        set time_s [lindex [get_property_info $a -list time] 0]
        if {[string is double -strict $time_s]} { set time_s [format %.3f $time_s] }
        puts $fh [join [list $a $status $rcs $bound $engine $time_s] "\t"]

        incr total
        switch -exact -- $status {
            proven - marked_proven - undetermined { incr n_status($status) }
            cex - ar_cex { incr n_status(cex) }
            default      { incr n_status(other) }
        }
        if {$rcs ne "other" && [info exists n_rcs($rcs)]} {
            incr n_rcs($rcs)
        } else {
            incr n_rcs(other)
        }
        if {$status eq "proven" && $rcs eq "red"} { lappend vacuous $a }
    }
    close $fh
} msg]} {
    fpv_fail "write $tsv_file" $msg
}

if {[catch {report -all -force -file $rpt_file} msg]} {
    fpv_fail report $msg
}

if {$total == 0} {
    lappend fpv_notes "no assertions found (is ${DESIGN_NAME}_sva.f missing?)"
}
if {$n_status(undetermined) > 0 || $n_rcs(yellow) > 0} {
    lappend fpv_notes "prove time limit reached, results are partial"
}

# ---- summary
puts "FPV_SUMMARY_BEGIN"
puts "FPV_TSV: $tsv_file"
puts "FPV_REPORT: $rpt_file"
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
foreach a $vacuous   { puts "FPV_VACUOUS: $a" }
foreach n $fpv_notes { puts "FPV_NOTE: $n" }
puts "FPV_SUMMARY_END"

exit -force 0
