module wire

import os

#include <windows.h>

fn C.GetStdHandle(kind u32) voidptr
fn C.ReadFile(h voidptr, buf voidptr, size u32, n voidptr, overlapped voidptr) bool
fn C.WriteFile(h voidptr, buf voidptr, size u32, n voidptr, overlapped voidptr) bool
fn C.SetHandleInformation(h voidptr, mask u32, flags u32) bool

// Use binary I/O: CRT newline translation and decoding partial UTF-8
// sequences would invalidate DAP and LSP Content-Length fields.
pub struct Peer {
	process &os.Process
	reader  voidptr
	writer  voidptr
}

fn drain(h voidptr) {
	mut buf := []u8{len: 4096}
	mut n := u32(0)
	for C.ReadFile(h, buf.data, u32(buf.len), &n, unsafe { nil }) && n > 0 {
		eprint(buf[..int(n)].bytestr())
	}
}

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

pub fn (p &Peer) exited() bool {
	mut proc := p.process
	return !proc.is_alive()
}

pub fn (p &Peer) close() {
	mut proc := p.process
	// Always kill the process group/job unconditionally so orphaned grandchildren
	// cannot outlive a child that already exited before close() ran.
	proc.signal_pgkill()
	proc.wait()
	proc.close()
}

fn read_frame(h voidptr) !string {
	mut header := []u8{cap: 128}
	mut n := u32(0)
	mut b := u8(0)
	for {
		if !C.ReadFile(h, &b, 1, &n, unsafe { nil }) || n == 0 { return error('EOF') }
		header << b
		if header.len > 8192 { return error('Oversized header') }
		if b == 10 && header.len >= 4 && header[header.len - 4..].bytestr() == '\r\n\r\n' { break }
	}
	mut size := i64(-1)
	for field in header.bytestr().split('\r\n') {
		if field.all_before(':').to_lower() == 'content-length' {
			raw := field.all_after(':').trim_space()
			if raw.len == 0 || raw.len > 9 || !raw.bytes().all(it.is_digit()) || size != -1 {
				return error('Invalid Content-Length')
			}
			size = raw.i64()
		}
	}
	if size <= 0 || size > 33554432 { return error('Invalid frame length') }
	mut body := []u8{len: int(size)}
	mut pos := 0
	for pos < body.len {
		if !C.ReadFile(h, unsafe { &body[pos] }, u32(body.len - pos), &n, unsafe { nil }) || n == 0 {
			return error('Truncated frame')
		}
		pos += int(n)
	}
	return body.bytestr()
}

fn write_frame(h voidptr, data string) {
	frame := 'Content-Length: ' + data.len.str() + '\r\n\r\n' + data
	write_bytes(h, frame)
}

pub fn (p &Peer) write_line(data string) {
	write_bytes(p.writer, data + '\n')
}

pub fn (p &Peer) lines(output chan string) {
	mut buf := []u8{len: 16384}
	mut n := u32(0)
	mut tail := ''
	for C.ReadFile(p.reader, buf.data, u32(buf.len), &n, unsafe { nil }) && n > 0 {
		parts := (tail + buf[..int(n)].bytestr()).split('\n')
		for part in parts[..parts.len - 1] { output <- part.trim_right('\r') }
		tail = parts.last()
	}
	output <- '\x00'
}

fn write_bytes(h voidptr, frame string) {
	mut pos := 0
	mut n := u32(0)
	for pos < frame.len {
		if !C.WriteFile(h, unsafe { frame.str + pos }, u32(frame.len - pos), &n, unsafe { nil }) || n == 0 {
			return
		}
		pos += int(n)
	}
}

pub fn (p &Peer) read() !string { return read_frame(p.reader) }

pub fn (p &Peer) send(data string) { write_frame(p.writer, data) }

pub fn input() !string { return read_frame(C.GetStdHandle(u32(-10))) }

pub fn output(data string) { write_frame(C.GetStdHandle(u32(-11)), data) }
