#!/usr/bin/env bash
# Generic syntax checking script that can be placed in an benchmark dir
# Finds the .tcl file in that dir and runs it.

PROGNAME="${0##*/}"

errecho() {
    1>&2 echo $@
}

# The syntax checker file is <basename>_compile.tcl
syntax_checker="${PWD##*/}_compile.tcl"


tmpdir=$(mktemp -d)

if [[ -f "$syntax_checker" ]]; then
    if jg -no_gui -tcl "$syntax_checker" -proj $tmpdir ;then
        echo "SYNTAX OK"
        exit 0
    else
        echo "SYNTAX FAIL"
        exit 1
    fi
else
    errecho "$PROGNAME: Syntax checking .tcl file doesn't exist"
    exit 1
fi

rm -rf "$tmpdir"
