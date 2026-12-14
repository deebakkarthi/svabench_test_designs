#!/usr/bin/env bash

PROGNAME="${0##*/}"

errecho() {
	1>&2 echo "$@"
}

usage() {
	echo "usage: $PROGNAME [-h] COMMAND_FILE"
}

if [[ $# -eq 0 ]]; then
	errecho "$PROGNAME: No input files"
	exit 1
fi

if [[ ! -f "$1" ]]; then
	errecho "$PROGNAME: $1 doesn't exist"
	exit 1
fi


