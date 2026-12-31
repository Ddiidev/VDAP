module vhover

import hoveripc
import json2
import os
import time
import wire

struct HoverReply {
	sequence int
	id       json2.Any
	request  string
	value    string
}

struct Bridge {
	vls &wire.Peer
mut:
	documents map[string]string
	pending   map[string]int
	sequence  int
}

fn status(event string) {
	root := os.dir(os.dir(os.executable()))
	path := os.join_path(root, '.build', 'hover-status.log')
	os.write_file(path, '${time.utc().format_rfc3339()} ${os.getpid()} ${event}\n') or {}
}

fn vls_path() string {
	exe := $if windows { 'vls.exe' } $else { 'vls' }
	installed := os.join_path(os.home_dir(), '.vls', 'src', 'bin', exe)
	if os.is_file(installed) {
		return installed
	}
	return exe
}

fn read_editor(messages chan string) {
	for {
		message := wire.input() or { break }
		messages <- message
	}
	messages <- ''
}

fn read_vls(vls &wire.Peer, messages chan string) {
	for {
		message := vls.read() or { break }
		messages <- message
	}
	messages <- ''
}

fn debug_hover(sequence int, id json2.Any, request string, file string, expression string, replies chan HoverReply) {
	mut value := ''
	rich := hoveripc.lookup(file, '@' + expression)
	if rich != '' {
		if result := json2.decode[map[string]json2.Any](rich) {
			if item := result['item'] {
				if item is map[string]json2.Any {
					value = hoveripc.render_tree(expression, item)
				}
			}
		}
	}
	if value == '' {
		value = hoveripc.lookup(file, expression)
	}
	replies <- HoverReply{sequence, id, request, value}
}

fn (mut bridge Bridge) handle_editor(raw string, replies chan HoverReply) bool {
	message := json2.decode[map[string]json2.Any](raw) or {
		bridge.vls.send(raw)
		return false
	}
	method := field(message, 'method').str()
	params := field(message, 'params').as_map()
	update_document(mut bridge.documents, method, params)
	match method {
		'exit', 'textDocument/didClose', 'textDocument/didChange', 'textDocument/hover' {
			bridge.sequence++
		}
		'$/cancelRequest' {
			if id := params['id'] {
				key := json2.encode(id)
				if key in bridge.pending {
					bridge.pending.delete(key)
					wire.output(json2.encode(CancelledResponse{ id: id }))
					return false
				}
			}
		}
		else {}
	}
	if method == 'textDocument/hover' {
		id := message['id'] or {
			bridge.vls.send(raw)
			return false
		}
		uri := field(field(params, 'textDocument').as_map(), 'uri').str()
		if text := bridge.documents[uri] {
			position := field(params, 'position').as_map()
			start := line_start(text, field(position, 'line').int())
			end := text.index_after('\n', start) or { text.len }
			line := text[start..end].trim_right('\r')
			expression := expression_at(line, byte_column(line, field(position, 'character').int()))
			if expression != '' {
				if file := file_path(uri) {
					bridge.pending[json2.encode(id)] = bridge.sequence
					spawn debug_hover(bridge.sequence, id, raw, file, expression, replies)
					return false
				}
			}
		}
		status('VLS hover')
	}
	bridge.vls.send(raw)
	return method == 'exit'
}

struct Contents {
	kind  string
	value string
}

struct HoverResult {
	contents Contents
}

struct HoverResponse {
	jsonrpc string = '2.0'
	id      json2.Any
	result  HoverResult
}

struct ResponseError {
	code    int    = -32800
	message string = 'Request cancelled'
}

struct CancelledResponse {
	jsonrpc string = '2.0'
	id      json2.Any
	error   ResponseError
}

fn (mut bridge Bridge) handle_hover(reply HoverReply) {
	key := json2.encode(reply.id)
	pending := bridge.pending[key] or { return }
	if pending != reply.sequence {
		return
	}
	bridge.pending.delete(key)
	if reply.sequence != bridge.sequence || reply.value == '' {
		status('VLS hover')
		bridge.vls.send(reply.request)
		return
	}
	status('debug hover')
	kind := if reply.value.starts_with('```v\n') { 'markdown' } else { 'plaintext' }
	wire.output(json2.encode(HoverResponse{
		id:     reply.id
		result: HoverResult{
			contents: Contents{kind, reply.value}
		}
	}))
}

fn forward_vls(raw string) {
	mut message := json2.decode[map[string]json2.Any](raw) or {
		wire.output(raw)
		return
	}
	if result := message['result'] {
		mut fields := result.as_map().clone()
		if raw_capabilities := fields['capabilities'] {
			mut capabilities := raw_capabilities.as_map().clone()
			capabilities['hoverProvider'] = json2.Any(true)
			fields['capabilities'] = json2.Any(capabilities)
			message['result'] = json2.Any(fields)
			status('initialized')
			wire.output(json2.encode(message))
			return
		}
	}
	wire.output(raw)
}

pub fn run() {
	status('starting')
	vls := wire.start(vls_path(), []string{}) or {
		status('VLS ${err.msg()}')
		eprintln(err)
		exit(1)
	}
	defer { vls.close() }
	mut bridge := Bridge{ vls: vls }
	from_editor := chan string{cap: 32}
	from_vls := chan string{cap: 32}
	replies := chan HoverReply{cap: 32}
	spawn read_editor(from_editor)
	spawn read_vls(vls, from_vls)
	for {
		select {
			raw := <-from_editor {
				if raw == '' { return }
				if bridge.handle_editor(raw, replies) {
					// VLS can exit while a child like `v fmt` still holds stdout open;
					// return once VLS itself exits (or after a short grace window) so defer closes the job.
					deadline := time.ticks() + 1000
					for time.ticks() < deadline && !vls.exited() {
						select {
							vls_raw := <-from_vls {
								if vls_raw == '' { return }
							}
							25 * time.millisecond {}
						}
					}
					return
				}
			}
			raw := <-from_vls {
				if raw == '' { return }
				forward_vls(raw)
			}
			reply := <-replies {
				bridge.handle_hover(reply)
			}
		}
	}
}
