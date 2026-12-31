module main

import os
import calc

fn main() {
	if os.args.len < 2 {
		println('missing input')
		exit(42)
	}
	value := os.args[1].int()
	args := os.args[2..]
	mut delta := 1
	$if extra ? {
		delta += 4
	}
	$if double ? {
		delta *= 2
	}
	total := calc.adjust(value, delta)
	mut sum := 0
	for index in 0 .. 3 {
		sum += total + index
	}
	println(sum)
	println(args)
}
