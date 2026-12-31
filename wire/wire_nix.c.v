module wire

import os

#include <unistd.h>

type Channel = int

fn C.read(fd i32, buf voidptr, count usize) isize
fn C.write(fd i32, buf voidptr, count usize) isize

pub fn start(exe string, args []string) !&Peer {
	mut proc := os.new_process(exe)
	proc.set_args(args)
	proc.set_redirect_stdio()
	proc.use_pgroup = true
	proc.run()
	if proc.status != .running { return error('Cannot launch ' + exe + ': ' + proc.err) }
	spawn drain(proc.stdio_fd[2])
	return &Peer{ process: proc, reader: proc.stdio_fd[1], writer: proc.stdio_fd[0] }
}

fn read_some(h Channel, buf &u8, size int) int {
	n := C.read(i32(h), buf, usize(size))
	if n <= 0 {
		return 0
	}
	return int(n)
}

fn write_bytes(h Channel, frame string) {
	mut pos := 0
	for pos < frame.len {
		n := C.write(i32(h), unsafe { frame.str + pos }, usize(frame.len - pos))
		if n <= 0 { return }
		pos += int(n)
	}
}

pub fn input() !string { return read_frame(0) }

pub fn output(data string) { write_frame(1, data) }
