module main

import os

fn main() {
	$if debug_fixture ? {
		if os.args.len != 2 { return }
		port := os.args[1].int()
		println(port)
	} $else {
		panic('missing build define')
	}
}
