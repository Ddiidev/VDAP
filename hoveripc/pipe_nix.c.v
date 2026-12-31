module hoveripc

import crypto.sha256
import net.unix
import os
import time

const max_expression_bytes = 257
const server_timeout = 1000 * time.millisecond
const client_timeout = 250 * time.millisecond

fn endpoint(source string) !string {
	resolved := os.real_path(source)
	key := sha256.hexhash(resolved)
	return os.join_path(os.temp_dir(), 'vdap-hover-${key[..24]}.sock')
}

// listen binds a Unix domain socket and dispatches requests on background threads.
pub fn listen(source string, lookup fn (string) string) ! {
	path := endpoint(source)!
	os.rm(path) or {}
	mut listener := unix.listen_stream(path)!
	spawn accept_requests(mut listener, lookup)
}

fn accept_requests(mut listener unix.StreamListener, lookup fn (string) string) {
	for {
		mut conn := listener.accept() or { return }
		spawn answer_request(mut conn, lookup)
	}
}

fn answer_request(mut conn unix.StreamConn, lookup fn (string) string) {
	defer { conn.close() or {} }
	conn.set_read_timeout(server_timeout)
	conn.set_write_timeout(server_timeout)
	mut buffer := []u8{len: max_expression_bytes + 1}
	mut total := 0
	for total < buffer.len {
		count := conn.read(mut buffer[total..]) or { return }
		if count <= 0 {
			break
		}
		total += count
		if `\n` in buffer[..total] {
			break
		}
	}
	if total == 0 || total > buffer.len {
		return
	}
	expression := buffer[..total].bytestr().trim_right('\r\n')
	if expression.len <= max_expression_bytes && valid_expression(expression) {
		response := lookup(expression)
		if response.len > 0 {
			conn.write_string(response) or {}
		}
	}
}

// lookup queries the debug adapter's current snapshot over the Unix socket.
pub fn lookup(source string, expression string) string {
	if expression.len > max_expression_bytes || !valid_expression(expression) {
		return ''
	}
	path := endpoint(source) or { return '' }
	mut conn := unix.connect_stream(path) or { return '' }
	defer { conn.close() or {} }
	conn.set_read_timeout(client_timeout)
	conn.set_write_timeout(client_timeout)
	conn.write_string(expression + '\n') or { return '' }
	mut buffer := []u8{len: 4096}
	mut response := []u8{}
	for {
		count := conn.read(mut buffer) or { break }
		if count <= 0 {
			break
		}
		response << buffer[..count]
	}
	return response.bytestr()
}
