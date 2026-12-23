# Task: Jasper FPV script reporting "Proven %" and "Covered %"

The current directory holds one hardware design. It contains `rtl/` (the
design sources) and may contain `doc/` (documentation) and one or more `.f`
file lists. The SystemVerilog assertions (SVA) can be inline in `rtl/`, or in
separate files, usually checker modules attached with `bind`, listed in their
own file list (for example `<design>_sva.f`).

Write `fpv.tcl`, a Cadence Jasper (JasperGold) script that runs formal
property verification (FPV) on the design and prints:

- **Proven %** = assertions with status `proven` / all assertions.
- **Covered %** = assertions that were *reached* / all assertions. An
  assertion is reached when its triggering condition (precondition) can
  actually occur. This is **not** code coverage: don't use the Coverage App
  (`check_cov`, `jg -cov`).

Nobody is available to answer questions. Work out everything from the
directory contents and the Jasper docs. Record every assumption you make (top
module, clocks, resets and their polarity, language mode, file lists, excluded
files, defines) in the script's header comment.

Do not edit anything in `rtl/`, the assertion files or the existing `.f`
files. If they cannot be used as they are, write your own file list next to
the script and say why.

## Jasper documentation

Look commands up in the docs instead of relying on memory: Jasper switches are
easy to misremember. The docs are HTML pages, one subdirectory per manual,
under `<jasper install>/doc/HTML/doc`. Find the install with
`dirname $(dirname $(which jg))`. The HTML is heavy, so strip tags before
reading, for example:

```bash
sed -e 's/<[^>]*>//g' FILE.html | grep -v '^\s*$' | less
```

The most useful pages:

- `jasper_command_reference/`: `analyze`, `elaborate`, `clock`, `reset`,
  `prove`, `get_property_list`, `get_property_info`, `set_prove_time_limit`,
  `set_prove_per_property_time_limit`, `set_prove_per_property_max_time_limit`,
  `exit`, `Command-Line_Options`,
  `Appendix_I__Vacuity_Checking_with_Automatically_Extracted_Covers` and its
  subpages (`Precondition_Reachability_Checking`,
  `Refining_Vacuity_Checking_with_Additional_Covers`,
  `Managing_Vacuity_Checking`)
- `jasper_apps_userguide/`: FPV setup pages (`Getting_Started_with_the_FPV_App`,
  `Specifying_the_Global_Reset`, `Declaring_Clocks`)

If the layout differs, search for these file names (`grep -rl`). Check the
version you have (`jg -version`); options and attributes change between
releases, and the docs installed with `jg` are the ones that apply.

## Figuring out the setup from the design

### Files and order

- Use the existing `.f` file lists if there are any. Read them: they may hold
  `+incdir+`, `+define+` and `-v`/`-y` entries, and paths that are relative to
  the directory the tool is run from. Run `jg` from the directory that makes
  those paths resolve, and say which one that is.
- Analyze the design file list first, then the assertion file list(s). Macros
  defined in an earlier `analyze` stay visible in later ones.
- The script must **always** check for `<design>_sva.f` and analyze it when it
  exists, right after the design file list and before `elaborate`. Do this
  even if the file isn't there now: it is usually added later, and the script
  must then pick it up without being edited. A missing file is not an error.
  This is the same check as in the design's `syntax_check.tcl`. Use this
  pattern, and print whether the file was found:

  ```tcl
  if {[file exists ${DESIGN_NAME}_sva.f]} {
      puts "FPV_INFO: found ${DESIGN_NAME}_sva.f"
      if {[catch {analyze -sv -f ${DESIGN_NAME}_sva.f} msg]} {
          puts "FPV_ERROR: analyze ${DESIGN_NAME}_sva.f: $msg"
          exit -force 1
      }
  } else {
      puts "FPV_INFO: ${DESIGN_NAME}_sva.f not found, no assertions analyzed from it"
  }
  ```
- If there is no `.f`, build the list yourself: packages and files that
  define macros come before their users, and `` `include ``d headers are
  found through `+incdir+`. Don't list included headers as compilation units:
  that gives duplicate definitions.
- Leave out testbenches, simulation models and vendor primitive libraries.
- Use `analyze -sv` unless the sources need something else (VHDL, a specific
  SV standard). Plain Verilog-2001 parses fine in `-sv` mode.

### Top module

- The top is the module that no other module instantiates, excluding checker
  modules that are only attached with `bind`.
- If there are several candidates, decide from `doc/`, the file and directory
  names, and which candidate the assertions are bound to.
- Always pass `elaborate -top <top>`. `elaborate` prints the top name; check
  that it matches.
- Use `elaborate -bbox 1` so that missing vendor primitives don't stop
  elaboration. Then read the log for black-boxed modules: a *design* module
  that is black-boxed because its file is missing is a setup error, and
  assertions inside or about it become meaningless.
- Make the script enforce this. After `elaborate`, read
  `get_design_info -list bbox_mod -silent` and stop with `FPV_ERROR` and exit
  status 1 for any module that is not in an `EXPECTED_BBOX` list at the top of
  the script (vendor primitives only). Otherwise a checker module without
  source is dropped silently, its assertions are not counted, and the
  percentages still look valid.
- Do the same for a `bind` whose target doesn't exist. Jasper skips it with
  only the warning `VERI-2094`, and `set_message -error VERI-2094` has no
  effect (checked with 2026.03). After `elaborate`, search
  `[get_proj_dir]/jg.log` for lines starting with `[WARN (VERI-2094)]` and
  stop with `FPV_ERROR` and exit status 1 if there are any.

### Clocks

- Take the clocks from the top module's ports and from how they are used in
  `always` blocks (`posedge`/`negedge`).
- Declare as few clocks as possible, but declare every primary clock input
  that drives flops, each with its own `clock <clk>` command. Jasper gives no
  error for an undeclared clock: it treats it as a free input, so that domain
  ticks at arbitrary times and its synchronous resets may not take effect.
- Don't declare a clock input that drives no flop (for example one that is
  only forwarded to a pin), nor internally generated or gated clocks; Jasper
  derives those.
- Clocks declared without a factor (default factor 1, phase 1) tick together,
  so the design is analyzed as if it had one clock. Use that unless the design
  needs a specific ratio, and state it in the header: clock-crossing bugs that
  need other ratios or phases are not explored.

### Resets

This is the part most often gotten wrong, and the numbers rarely show it.

- The `reset` expression describes the **asserted** state: `~rst_n` for an
  active-low reset, `rst` for an active-high one.
- Determine the polarity from the logic, not from the name or the edge alone.
  The port is often transformed before it reaches the flops, for example
  `wire rst_i = arst_i ^ ARST_LVL;` with a parameter default that inverts it.
  `negedge rst_i` in an `always` block then says nothing about `arst_i`
  itself. Follow the signal from the port to the flops and resolve the
  parameter defaults.
- Designs often have several resets (an async one and a sync one, or one per
  clock domain). Assert all of them: `reset -expression {~rst_a_n} {rst_b}`.
- If the design has no reset at all, use `reset -none`. Without a `reset`
  command, `prove` fails with ERS033 and the script aborts.
- `reset -analyze` lists async reset pins it detects. Use it as a hint for
  the names only: it doesn't tell you the polarity, and it can miss sync
  resets.
- After the run, check the reset analysis lines in the log:
  - `IRS018 ... Assigned values for N of M design flops`: a much lower N than
    the RTL suggests means a reset is missing or has the wrong polarity.
  - `WRS031 ... flop(s) with asynchronous reset condition, but not reset`:
    an async reset is missing or has the wrong polarity.
- **Wrong reset polarity holds the design in reset for the whole proof.**
  Every assertion then comes out `proven` and nearly every precondition is
  unreachable: Proven % close to 100 with Covered % close to 0. Treat that
  pattern as a setup bug, not a result.
- Flops without a reset start at arbitrary values. Assertions that read them,
  or use `$past`, in the first cycles can then fail with a 1-cycle cex. Report
  those failures, but don't hide them with assumptions.

## How "reached" is measured: precondition covers

This is the core of the task. Check the details in Appendix I.

- By default, for every SVA/PSL assertion with a triggering condition
  (`s1 |-> P`, `s1 |=> P`, and also an immediate or concurrent assertion
  inside an `if`), `elaborate` creates a related cover named
  `<assert>:precondition1`, which checks whether `s1` can occur.
  `prove -all` proves these covers along with the assertions.
- So **don't** use `elaborate -no_preconditions`, and **don't** use
  `prove -asserts`. Either one leaves the covers unproven.
- Each assertion's `related_cover_status` attribute (documented under
  `get_property_info`) aggregates its related covers:
  - `green`: all covered (the assertion was reached)
  - `ar_green`: covered, but at least one only via assume-guarantee
    (`ar_covered`)
  - `yellow`: some are undetermined, unprocessed, processing or errored
  - `red`: at least one is unreachable (the assertion is vacuous)
  - `white`: no related covers, because the assertion has no
    triggering condition
- Covered % = `green` / all assertions. `ar_green` counts as not reached, but
  print it separately.
- Optional, off by default (put a switch at the top of the script):
  `elaborate -create_related_covers {precondition witness}` adds
  `:witness1` covers. These give non-implication (`white`) assertions a
  reachability check too, at extra proof cost. Pass this switch on the
  `elaborate` command itself; it isn't supported inside `-f` files.

## Counting assertions

- Denominator: `get_property_list -include {type assert disabled 0}`. Related
  covers are type `cover` and assumptions are type `assume`, so neither is
  counted.
- Property names look like `<embedded>::top.inst.label`, with generate-block
  indices in the path (`g[1].a_x`). Unlabeled assertions get generated names
  such as `_assert_5`. Use the full names as returned; don't parse or shorten
  them for counting.
- `elaborate` can auto-generate *type properties* (from VHDL types and
  enums). Use `elaborate -no_type_properties` so they aren't counted.
- Status values to break out: `proven`, `marked_proven` (report separately,
  don't count it as proven), `cex` and `ar_cex` (together), `undetermined`,
  and other (`unknown`, `error`, ...).
- `related_cover_status` works both as a `get_property_info` attribute and as
  a `get_property_list -include` filter. The simplest robust approach is to
  loop over the assertions once and read both attributes with
  `get_property_info $a -list status` and
  `get_property_info $a -list related_cover_status`. Check that the status
  counts and the `related_cover_status` counts each add up to the total.
- An empty `get_property_list` result prints the harmless warning WPM042.

## Script structure

- Parameters at the top: design name, top, file lists, clock list, reset
  expression (empty means `reset -none`), per-property time limit, the witness
  switch. A reader should be able to retarget the script by editing only
  this block.
- `jg -batch` **stops the script at the first Tcl error**, so a failure in
  `analyze`, `elaborate` or `prove` would end the run without a summary.
  Wrap each of those commands in `catch`. On failure, print
  `FPV_ERROR: <step>: <message>` and `exit -force 1`.
- Give each property 10 minutes, and set no overall limit on the proof:

  ```tcl
  set PROP_TIME_LIMIT 10m    ;# in the parameter block

  set_prove_time_limit 0s    ;# 0s = no overall limit (the default is 24h)
  set_prove_per_property_time_limit     $PROP_TIME_LIMIT
  set_prove_per_property_max_time_limit $PROP_TIME_LIMIT
  ```

  - `set_prove_time_limit` caps the whole `prove -all`, shared by all
    properties, so don't use it to limit a single hard property.
  - Both per-property commands are needed. With only the first, Jasper retries
    unsolved properties with a 10x longer limit each round
    (`set_prove_per_property_time_limit_factor`), and the run may not end.
  - Leave proof orchestration on (the default) and the factor unchanged:
    orchestration gives an error with a factor of 0 or 1.
  - Related covers are properties too and get the same limit. The worst-case
    run time is about 10 minutes times the number of hard properties.
  - Engines that work on all properties in parallel (such as `Ht`) aren't
    capped per property, so `time_s` can exceed 600.
  - To test the script quickly, lower `PROP_TIME_LIMIT` temporarily (for
    example `10s`) and restore it afterwards.
- Large designs can need several GB of memory.
- The script must end with `exit -force` (status 0 on success).
- Batch mode echoes every command it runs (`[<embedded>] % ...`), so give
  every line the script prints to stdout a unique prefix that can be grepped
  with `^FPV_`.

### Outputs

The script writes three outputs. The per-assertion table is the primary
result; the summary is derived from it, and the Jasper report is the
human-readable audit record.

#### 1. `./<design>.fpv.tsv`: one line per assertion

A tab-separated file, written by the script itself, with exactly this header
line and one row per counted assertion:

```
name	status	related_cover_status	bound	engine	time_s
```

| column | source (`get_property_info $a -list ...`) | values |
|---|---|---|
| `name` | the name from `get_property_list`, unchanged | `<embedded>::top.inst.label` |
| `status` | `status` | `proven`, `cex`, `undetermined`, ... as Jasper gives them |
| `related_cover_status` | `related_cover_status` | `green`, `ar_green`, `yellow`, `red`, `white` |
| `bound` | `min_length` | `infinite` for proven; the cex length for cex; the depth reached for undetermined |
| `engine` | `engine` | the engine that decided it, e.g. `PRE`, `Hp`, `N` |
| `time_s` | `time` | seconds, three decimals |

Rules, so that standard tools work on it:

- Exactly one header line, then one record per line, no blank lines, no
  comments, no padding. Tab-separated; split on tabs only (escaped
  SystemVerilog identifiers can contain spaces).
- Raw values as Jasper reports them, not translated or abbreviated. Every
  count and percentage in the summary must be reproducible from this file
  alone.
- Write it with Tcl file I/O (`open`/`puts $fh`/`close`), not by redirecting
  console output: the console is full of echoed commands and messages.
- Write it even when there are zero assertions (header only).

For example, these one-liners must give the same numbers as the summary:

```bash
cut -f2,3 <design>.fpv.tsv | sed 1d | sort | uniq -c                        # status x reachability
awk -F'\t' '$2=="proven" && $3=="red"{print $1}' <design>.fpv.tsv           # vacuous proofs
awk -F'\t' 'NR>1{t++; g+=($3=="green")} END{printf "%.2f\n",100*g/t}' <design>.fpv.tsv  # Covered %
```

#### 2. The summary block on stdout

Computed in the script from the same records it wrote to the TSV, and printed
at the end of the run, exactly with these keys (`KEY: value`, percentages
with two decimals, `N/A` when the denominator is 0):

```
FPV_SUMMARY_BEGIN
FPV_TSV: <absolute path of the .tsv>
FPV_REPORT: <absolute path of the .rpt>
FPV_TOTAL_ASSERTIONS: <n>
FPV_STATUS_PROVEN: <n>
FPV_STATUS_MARKED_PROVEN: <n>
FPV_STATUS_CEX: <n>                 # cex + ar_cex
FPV_STATUS_UNDETERMINED: <n>
FPV_STATUS_OTHER: <n>
FPV_PROVEN_PCT: <pct>               # proven / total
FPV_RCS_GREEN: <n>
FPV_RCS_AR_GREEN: <n>
FPV_RCS_YELLOW: <n>
FPV_RCS_RED: <n>
FPV_RCS_WHITE: <n>
FPV_RCS_OTHER: <n>
FPV_COVERED_PCT: <pct>              # green / total
FPV_COVERED_PCT_EXCL_WHITE: <pct>   # green / (total - white)
FPV_VACUOUS_PROOFS: <n>             # proven and red
FPV_VACUOUS: <name>                 # one line per vacuous proof
FPV_NOTE: <text>                    # zero or more, see below
FPV_SUMMARY_END
```

The comments above are documentation, not part of the output. Vacuous proofs
are listed by name because they are the one result that looks like success
but isn't; all other per-assertion detail lives in the TSV.

Add an `FPV_NOTE` line when there are undetermined assertions or `yellow`
reachability ("per-property time limit reached, results are partial"), and when no
assertions were found (for example, the assertion file list is missing).

#### 3. `./<design>.fpv.rpt`: Jasper's own report

```tcl
report -all -force -file ./<design>.fpv.rpt
```

`-all` contains the DESIGN INFO (the clocks and resets actually used), the
SUMMARY, the RESULTS table with one row per property (including the related
covers), and the ASSUMPTIONS. It is meant for people to read, not for tools
to parse. Don't add `report -csv`: it duplicates the TSV, minus the
reachability column.

Use the report to cross-check your numbers, not to replace them:

- Its `assertions` counts (proven, cex, ...) must match your `FPV_STATUS_*`
  counts.
- Its `covers` section is **not** Covered %. It counts every cover-type
  property together: the precondition and witness covers of assertions, the
  preconditions of assumptions, and the user's own `cover property`
  statements. It has no per-assertion aggregation (`related_cover_status`),
  so it can't tell `white` from `green`, and it doesn't list vacuous proofs.

## Running and iterating

- Run with `jg -batch fpv.tcl` from the chosen directory. With no app
  switch, Jasper starts the FPV app. Logs go to `./jgproject/`; use
  `-proj <dir>` to put them elsewhere, for example to run several designs
  in parallel.
- If `jg` is on PATH, **run the script and iterate** until it gets through
  analyze, elaborate and prove cleanly and the numbers are consistent. Read
  the console output and `jgproject/jg.log` for:
  - errors, unresolved or black-boxed design modules, missing includes
  - the reset analysis lines (`IRS018`, `WRS031`) described above
  - `WARN`s that point at the setup rather than the RTL style (RTL-style
    warnings such as `full_case` or truncation are not your concern)
- Before you trust the numbers, run these checks:
  - Status counts and `related_cover_status` counts each add up to the total.
  - The one-liners above, run on `<design>.fpv.tsv`, reproduce the summary.
  - The assertion counts in `<design>.fpv.rpt` match the `FPV_STATUS_*`
    lines, and its DESIGN INFO lists the clocks and resets you intended.
  - Proven % high but Covered % near 0, or most assertions `red`: suspect the
    reset (polarity, missing reset) or the clock, fix it and rerun.
  - All assertions `white`: the assertions have no triggering conditions, or
    preconditions were disabled.
- If `jg` isn't available, say so, and point out which parts are unverified.

## Deliverables

1. `fpv.tcl`: settings parameterized at the top, with a header comment
   listing your assumptions and the directory to run it from.
2. The outputs described above: `<design>.fpv.tsv`, the `FPV_` summary on
   stdout, and `<design>.fpv.rpt`.
3. A short final message to the user. Include:
   - the numbers, if you ran it
   - the assumptions you made (top, clocks, resets with polarity and how you
     determined it)
   - anything suspicious: vacuous proofs, many `white`, `yellow` or
     `undetermined` assertions, early-cycle cexes caused by flops without a
     reset, black-boxed design modules, reset analysis warnings
