module vtrace

import os
import wire
import json2
import time

fn trace(data string) {
	msg := json2.parse(data) or { return }
	fields := msg.as_map()
	mut file := os.open_append(os.join_path(os.dir(os.executable()), 'requests.txt')) or { return }
	defer { file.close() }
	mut parts := [time.now().unix_milli().str()]
	for key in ['event', 'command', 'success'] {
		if item := fields[key] { parts << item.str() }
	}
	for key, sub in {
		'arguments': 'context'
		'body':      'supportsEvaluateForHovers'
	} {
		if obj := fields[key] {
			if item := obj.as_map()[sub] { parts << item.str() }
		}
	}
	file.writeln(parts.join(' ')) or {}
}

fn requests(peer &wire.Peer) {
	for {
		data := wire.input() or {
			peer.close()
			return
		}
		trace(data)
		peer.send(data)
	}
}

pub fn run() ! {
	peer := wire.start(os.find_abs_path_of_executable('lldb-dap')!, [])!
	spawn requests(peer)
	for {
		data := peer.read() or { break }
		trace(data)
		wire.output(data)
	}
}
