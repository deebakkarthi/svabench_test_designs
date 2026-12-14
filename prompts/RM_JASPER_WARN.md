Task: Take each design under `bench` and fix as many `[WARN]`-s produced by `jg`
as possible.

Each design will have a `<design>_compile.tcl` file. When you run this, it
may produce a bunch of `WARN`-s. Try to fix all of them without altering
the source code too much. 

An example of this is automatic truncation warning when `<size>b<value>` has
`<size>b` missing. `jg` assumes `1` to be 32-bit by default and warns us.
If the value had been `1'b1`, this warning won't be produced.

Spawn an agent for each dir and proceed.
