#!/usr/bin/env bash
# Generic syntax checking script that can be placed in an benchmark dir
# Finds the .tcl file in that dir and runs it.

PROGNAME="${0##*/}"

errecho() {
	1>&2 echo $@
}

tmpdir=$(mktemp -d)

ret=0
if [[ -f './syntax_check.tcl' ]]; then
	if jg -no_gui -tcl 'syntax_check.tcl' -proj $tmpdir ;then
		echo "SYNTAX OK"
	else
		echo "SYNTAX FAIL"
		ret=1
	fi
else
	errecho "$PROGNAME: syntax_check.tcl file doesn't exist"
	ret=1
fi

rm -rf "$tmpdir"
exit $ret
