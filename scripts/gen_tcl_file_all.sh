#!/usr/bin/env bash

PROGNAME="${0##*/}"

# Quiet versions
pushdq() {
	2>&1 1>/dev/null command pushd $@
}

popdq() {
	2>&1 1>/dev/null command popd $@
}

errecho() {
	1>&2 echo $@
}

readarray -t benchmarks < <(find ./bench -type f -name '*.f' -exec dirname {} \;)

# We need the normalized path to the tcl gen script because we're gonna cd
# into the bench dirs.
if [[ -f "./scripts/_gen_tcl_file.sh" ]]; then
	tcl_gen_script=$(realpath "./scripts/_gen_tcl_file.sh")
else
	errecho "$PROGNAME: ./scripts/_gen_tcl_file.sh doesn't exist"
	exit 1
fi

for bench in "${benchmarks[@]}"; do
	pushdq "$bench"
	eval "$tcl_gen_script -o syntax_check.tcl"
	popdq
done
