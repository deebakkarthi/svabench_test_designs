#!/usr/bin/env bash

readarray -t benchmarks < <(find ./bench -type f\
       	                                 -name '*.f'\
					 -exec dirname {} \;)

total=${#benchmarks[@]}
declare -i passed
ret=0

for bench in ${benchmarks[@]}; do
	pushd "$bench" > /dev/null
	if ./syntax_check.sh > /dev/null 2>&1 ; then
		passed+=1
	else
		echo "$bench failed" 
		ret=1
	fi
	popd > /dev/null
done
echo "[$passed/$total] PASSED"
exit "$ret"
