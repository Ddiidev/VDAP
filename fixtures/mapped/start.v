module main

import os

struct Settings {
	code int
}

fn prepare() ! {
	if os.args.len == 0 {
		return error('missing program name')
	}
}

fn main() {
	prepare()!
	if os.args.len < 2 {
		println('no input')
		return
	}
	value := os.args[1].int()
	config := Settings{
		...Settings{}
		code: value
	}
	items := [config]
	println(items.len)
}
