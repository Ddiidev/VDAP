module wire

import os

// Use binary I/O: CRT newline translation and decoding partial UTF-8
// sequences would invalidate DAP and LSP Content-Length fields.
pub struct Peer {
	process &os.Process
	reader  Channel
	writer  Channel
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

fn drain(h Channel) {
	mut buf := []u8{len: 4096}
	for {
		n := read_some(h, buf.data, buf.len)
		if n <= 0 { break }
		eprint(buf[..n].bytestr())
	}
}

fn read_exact(h Channel, buf &u8, size int) bool {
	mut pos := 0
	for pos < size {
		n := read_some(h, unsafe { buf + pos }, size - pos)
		if n <= 0 { return false }
		pos += n
	}
	return true
}

fn read_frame(h Channel) !string {
	mut header := []u8{cap: 128}
	mut b := u8(0)
	for {
		if !read_exact(h, &b, 1) { return error('EOF') }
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
	if !read_exact(h, body.data, body.len) {
		return error('Truncated frame')
	}
	return body.bytestr()
}

fn write_frame(h Channel, data string) {
	frame := 'Content-Length: ' + data.len.str() + '\r\n\r\n' + data
	write_bytes(h, frame)
}

pub fn (p &Peer) write_line(data string) {
	write_bytes(p.writer, data + '\n')
}

pub fn (p &Peer) lines(output chan string) {
	mut buf := []u8{len: 16384}
	mut tail := ''
	for {
		n := read_some(p.reader, buf.data, buf.len)
		if n <= 0 { break }
		parts := (tail + buf[..n].bytestr()).split('\n')
		for part in parts[..parts.len - 1] { output <- part.trim_right('\r') }
		tail = parts.last()
	}
	output <- '\x00'
}

pub fn (p &Peer) read() !string { return read_frame(p.reader) }

pub fn (p &Peer) send(data string) { write_frame(p.writer, data) }
