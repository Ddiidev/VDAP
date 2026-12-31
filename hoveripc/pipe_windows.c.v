module hoveripc

import crypto.sha256
import time

fn C.GetFullPathNameW(path &u16, size u32, buffer &u16, file_part voidptr) u32
fn C.CreateNamedPipeW(name &u16, open_mode u32, pipe_mode u32, instances u32, out_buf u32, in_buf u32, timeout u32, security voidptr) voidptr
fn C.ConnectNamedPipe(handle voidptr, overlapped voidptr) i32
fn C.SetNamedPipeHandleState(handle voidptr, mode &u32, max_collection_count voidptr, collection_timeout voidptr) i32
fn C.PeekNamedPipe(handle voidptr, buffer voidptr, size i32, read voidptr, available voidptr, left voidptr) bool

const max_expression_bytes = 257
const pipe_buffer_size = 65536
const client_timeout = 250
const server_timeout = 1000
const invalid_handle = voidptr(-1)
const no_pointer = unsafe { nil }

fn endpoint(source string) !string {
	// Normalize the absolute path without following links.
	wide_source := source.to_wide()
	defer { unsafe { free(wide_source) } }
	required := C.GetFullPathNameW(wide_source, 0, no_pointer, no_pointer)
	if required == 0 {
		return error('cannot resolve source path `${source}`')
	}
	mut buffer := []u16{len: int(required)}
	size := C.GetFullPathNameW(wide_source, required, buffer.data, no_pointer)
	if size == 0 || size >= required {
		return error('cannot resolve source path `${source}`')
	}
	resolved := unsafe { string_from_wide2(buffer.data, int(size)) }
	key := sha256.hexhash(resolved.to_lower())
	return r'\\.\pipe\vdap-' + key
}

fn new_listener(name &u16, first bool) !voidptr {
	access := if first { u32(0x00080003) } else { u32(3) } // FILE_FLAG_FIRST_PIPE_INSTANCE | PIPE_ACCESS_DUPLEX
	handle := C.CreateNamedPipeW(name, access, 8, 255, pipe_buffer_size, pipe_buffer_size, 0,
		no_pointer) // PIPE_REJECT_REMOTE_CLIENTS, byte mode
	if handle == invalid_handle {
		return error('cannot create hover pipe (${C.GetLastError()})')
	}
	return handle
}

// listen creates the pipe immediately and dispatches requests on background threads.
pub fn listen(source string, lookup fn (string) string) ! {
	name := endpoint(source)!
	wide_name := name.to_wide()
	defer { unsafe { free(wide_name) } }
	listener := new_listener(wide_name, true)!
	spawn accept_requests(name, listener, lookup)
}

fn accept_requests(name string, first voidptr, lookup fn (string) string) {
	wide_name := name.to_wide()
	defer { unsafe { free(wide_name) } }
	mut listener := voidptr(first)
	for {
		connected := C.ConnectNamedPipe(listener, no_pointer) != 0 || C.GetLastError() == 535 // ERROR_PIPE_CONNECTED
		next := new_listener(wide_name, false) or {
			C.CloseHandle(listener)
			return
		}
		if connected {
			spawn answer_request(listener, lookup)
		} else {
			C.CloseHandle(listener)
		}
		listener = next
	}
}

fn answer_request(handle voidptr, lookup fn (string) string) {
	defer { C.CloseHandle(handle) }
	deadline := time.ticks() + server_timeout
	mut buffer := []u8{len: max_expression_bytes}
	for time.ticks() < deadline {
		available := pending_bytes(handle) or { return }
		if available > max_expression_bytes {
			return
		}
		if available > 0 {
			count := read_bytes(handle, mut buffer, available)
			if count > 0 {
				expression := buffer[..count].bytestr()
				if valid_expression(expression) {
					write_response(handle, lookup(expression))
				}
			}
			return
		}
		time.sleep(time.millisecond)
	}
}

fn write_response(handle voidptr, response string) {
	mode := u32(1) // PIPE_NOWAIT
	if C.SetNamedPipeHandleState(handle, &mode, no_pointer, no_pointer) == 0 {
		return
	}
	mut offset := 0
	mut deadline := time.ticks() + server_timeout
	for offset < response.len && time.ticks() < deadline {
		mut wrote := u32(0)
		data := unsafe { response.str + offset }
		remaining := response.len - offset
		chunk := if remaining < 4096 { remaining } else { 4096 }
		if !C.WriteFile(handle, data, u32(chunk), voidptr(&wrote), no_pointer) {
			return
		}
		if wrote > 0 {
			offset += int(wrote)
			deadline = time.ticks() + server_timeout
		} else {
			time.sleep(time.millisecond)
		}
	}
}

// lookup queries the debug adapter's current snapshot over the same pipe as the LSP bridge.
pub fn lookup(source string, expression string) string {
	if expression.len > max_expression_bytes || !valid_expression(expression) {
		return ''
	}
	name := endpoint(source) or { return '' }
	wide_name := name.to_wide()
	defer { unsafe { free(wide_name) } }
	mut deadline := time.ticks() + client_timeout
	mut handle := invalid_handle
	for time.ticks() < deadline {
		handle = C.CreateFileW(wide_name, 0xc0000000, 0, no_pointer, 3, 0, no_pointer)
		if handle != invalid_handle {
			break
		}
		if C.GetLastError() != 231 { // ERROR_PIPE_BUSY
			return ''
		}
		time.sleep(time.millisecond)
	}
	if handle == invalid_handle {
		return ''
	}
	defer { C.CloseHandle(handle) }
	mut wrote := u32(0)
	if !C.WriteFile(handle, expression.str, u32(expression.len), voidptr(&wrote), no_pointer)
		|| int(wrote) != expression.len {
		return ''
	}
	mut buffer := []u8{len: 4096}
	mut response := []u8{}
	deadline = time.ticks() + client_timeout
	for time.ticks() < deadline {
		available := pending_bytes(handle) or { break }
		if available == 0 {
			time.sleep(time.millisecond)
			continue
		}
		count := read_bytes(handle, mut buffer, if available < buffer.len {
			available
		} else {
			buffer.len
		})
		if count == 0 {
			break
		}
		response << buffer[..count]
		deadline = time.ticks() + client_timeout
	}
	return response.bytestr()
}

fn pending_bytes(handle voidptr) !int {
	mut count := u32(0)
	if !C.PeekNamedPipe(handle, no_pointer, 0, no_pointer, voidptr(&count), no_pointer) {
		return error('hover pipe disconnected')
	}
	return int(count)
}

fn read_bytes(handle voidptr, mut buffer []u8, size int) int {
	mut count := u32(0)
	if !C.ReadFile(handle, buffer.data, u32(size), voidptr(&count), no_pointer) {
		return 0
	}
	return int(count)
}

fn valid_expression(expression string) bool {
	if expression == '@' {
		return true
	}
	mut at := if expression.starts_with('@') { 1 } else { 0 }
	if at >= expression.len || !identifier_start(expression[at]) {
		return false
	}
	at++
	for at < expression.len && word(expression[at]) {
		at++
	}
	for at < expression.len {
		marker := expression[at]
		if marker != `.` && marker != `[` {
			return false
		}
		at++
		start := at
		for at < expression.len && if marker == `.` {
			word(expression[at])
		} else {
			expression[at].is_digit()
		} {
			at++
		}
		if start == at {
			return false
		}
		if marker == `[` {
			if at >= expression.len || expression[at] != `]` {
				return false
			}
			at++
		}
	}
	return true
}

fn identifier_start(byte u8) bool {
	return byte.is_letter() || byte == `_`
}

fn word(byte u8) bool {
	return identifier_start(byte) || byte.is_digit()
}
