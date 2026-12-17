#!/usr/bin/env bash
# Script to copy over ./scripts/syntax_check.sh to all the designs
PROGNAME="${0##*/}"

errecho() {
	1>&2 echo $@
}


if [[ -f ./scripts/syntax_check.sh ]]; then
	readarray -t benchmarks < <(find ./bench -type f\
		-name '*.f'\
		-exec\
		bash -c 'cp ./scripts/syntax_check.sh $(dirname {})' \;)
else
	errecho "{PROGNAME}: ./scripts/syntax_check.sh doesn't exist"
	exit 1
fi

