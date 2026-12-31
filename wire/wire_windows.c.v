module wire

import os

#include <windows.h>

type Channel = voidptr

fn C.GetStdHandle(kind u32) voidptr
fn C.ReadFile(h voidptr, buf voidptr, size u32, n voidptr, overlapped voidptr) bool
fn C.WriteFile(h voidptr, buf voidptr, size u32, n voidptr, overlapped voidptr) bool
fn C.SetHandleInformation(h voidptr, mask u32, flags u32) bool

pub fn start(exe string, args []string) !&Peer {
	// Children launched via set_redirect_stdio get dedicated pipes and must not
	// inherit our own stdio handles (which would keep DAP/LSP stdout open if a grandchild survives).
	for id in [u32(-10), u32(-11), u32(-12)] {
		C.SetHandleInformation(C.GetStdHandle(id), 1, 0)
	}
	mut proc := os.new_process(exe)
	proc.set_args(args)
	proc.set_redirect_stdio()
	proc.create_no_window = true
	proc.use_pgroup = true
	proc.run()
	if proc.status != .running { return error('Cannot launch ' + exe + ': ' + proc.err) }
	handles := unsafe { &os.WProcess(proc.wdata) }
	spawn drain(handles.child_stderr_read)
	return &Peer{ process: proc, reader: handles.child_stdout_read, writer: handles.child_stdin_write }
}

fn read_some(h Channel, buf &u8, size int) int {
	mut n := u32(0)
	if !C.ReadFile(h, buf, u32(size), &n, unsafe { nil }) || n == 0 {
		return 0
	}
	return int(n)
}

fn write_bytes(h Channel, frame string) {
	mut pos := 0
	mut n := u32(0)
	for pos < frame.len {
		if !C.WriteFile(h, unsafe { frame.str + pos }, u32(frame.len - pos), &n, unsafe { nil }) || n == 0 {
			return
		}
		pos += int(n)
	}
}

pub fn input() !string { return read_frame(C.GetStdHandle(u32(-10))) }

pub fn output(data string) { write_frame(C.GetStdHandle(u32(-11)), data) }
