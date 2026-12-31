module vcheck

import json2
import os
import time
import wire

struct Packet {
	data    Object
	failure string
}

struct EventQueue {
mut:
	items []Packet
}

struct Session {
	peer    &wire.Peer
	inbox   chan Packet
	timeout time.Duration
	clock   time.StopWatch
mut:
	seq       int
	responses map[int]Object
	events    map[string]EventQueue
	stdout    string
}

fn open_session(_ string, timeout time.Duration) !Session {
	mode := os.getenv_opt('VDAP_TEST_MODE') or { 'debug' }
	if mode !in ['debug', 'dap', '-i=dap'] { return error('Invalid adapter test mode') }
	peer := wire.start(os.executable(), [mode])!
	inbox := chan Packet{cap: 16}
	spawn receive_packets(peer, inbox)
	return Session{ peer: peer, inbox: inbox, timeout: timeout, clock: time.new_stopwatch() }
}

fn receive_packets(peer &wire.Peer, inbox chan Packet) {
	for {
		raw := peer.read() or {
			inbox <- Packet{ failure: err.msg() }
			return
		}
		msg := json2.decode[Object](raw) or {
			inbox <- Packet{ failure: err.msg() }
			return
		}
		inbox <- Packet{ data: msg }
	}
}

fn (s &Session) close() {
	s.peer.close()
}

fn (mut s Session) send(command string, args Object) int {
	s.seq++
	s.peer.send(json2.encode({
		'seq':       json2.Any(s.seq)
		'type':      json2.Any('request')
		'command':   json2.Any(command)
		'arguments': json2.Any(args)
	}))
	return s.seq
}

fn (mut s Session) poll(waiting_for string) ! {
	delay := s.timeout - s.clock.elapsed()
	if delay <= 0 {
		return error('DAP timeout waiting for ${waiting_for}')
	}
	mut packet := Packet{}
	select {
		packet = <-s.inbox {
		}
		delay {
			return error('DAP timeout waiting for ${waiting_for}')
		}
	}
	if packet.failure != '' {
		return error('DAP ended waiting for ${waiting_for}: ${packet.failure}')
	}
	msg := packet.data
	match msg.text('type') {
		'response' { s.responses[msg.number('request_seq')] = msg }
		'event' {
			name := msg.text('event')
			if name == 'output' && s.stdout.len < 4096 {
				body := msg.object('body')
				if body.text('category') == 'stdout' { s.stdout += body.text('output') }
			}
			if name in ['initialized', 'stopped', 'exited', 'terminated'] {
				s.events[name].items << Packet{ data: msg.object('body') }
			}
		}
		else {}
	}
}

fn (mut s Session) response(seq int, command string) !Object {
	for seq !in s.responses {
		s.poll(command)!
	}
	msg := s.responses[seq]
	s.responses.delete(seq)
	expect(msg.flag('success'), '${command}: ${json2.encode(msg)}')!
	return msg.object('body')
}

fn (mut s Session) event(name string) !Object {
	for s.events[name].items.len == 0 {
		if name in ['terminated', 'exited'] && s.events['stopped'].items.len > 0 {
			paused := s.events['stopped'].items[0].data
			frame := item(s.stack(paused.number('threadId'))!, 0)!
			return error('Unexpected stop waiting for ' + name + ': ' + json2.encode(frame))
		}
		if name == 'stopped' && s.events['exited'].items.len > 0 {
			return error('Expected a stop, got exit ' + s.events['exited'].items[0].data.text('exitCode'))
		}
		s.poll(name)!
	}
	mut events := s.events[name].items.clone()
	body := events[0].data
	events.delete(0)
	s.events[name].items = events
	return body
}

fn (mut s Session) call(command string, args Object) !Object {
	seq := s.send(command, args)
	return s.response(seq, command)
}

fn (mut s Session) initialize() !Object {
	return s.call('initialize', {
		'adapterID':       json2.Any('gdb')
		'linesStartAt1':   json2.Any(true)
		'columnsStartAt1': json2.Any(true)
		'pathFormat':      json2.Any('path')
	})
}

fn (mut s Session) breakpoints(source string, lines []int) ! {
	mut points := []json2.Any{}
	for line in lines {
		points << json2.Any({
			'line': json2.Any(line)
		})
	}
	response := s.call('setBreakpoints', {
		'source':      json2.Any({
			'path': json2.Any(source)
		})
		'breakpoints': json2.Any(points)
	})!
	actual := response.list('breakpoints')
	equal(actual.len, lines.len, 'breakpoint count')!
	for point in actual {
		expect(Object(point.as_map()).flag('verified'), 'Unverified breakpoint in ${source}: ${point}')!
	}
}

fn (mut s Session) stack(thread_id int) ![]json2.Any {
	return s.call('stackTrace', {
		'threadId': json2.Any(thread_id)
	})!.list('stackFrames')
}

fn (mut s Session) variables(parent Object) ![]json2.Any {
	return s.call('variables', {
		'variablesReference': parent.get('variablesReference')
	})!.list('variables')
}

fn (mut s Session) locals(frame Object) ![]json2.Any {
	scopes := s.call('scopes', {
		'frameId': frame.get('id')
	})!.list('scopes')
	scope := item(scopes, 0)!
	equal(scope.text('name'), 'V', 'first scope (${frame.text('name')} @ ${frame.object('source').text('path')}:${frame.number('line')})')!
	return s.variables(scope)
}

fn (mut s Session) move(command string, thread_id int) ! {
	s.call(command, {
		'threadId': json2.Any(thread_id)
	})!
}

fn (mut s Session) evaluate(context string, expression string, frame_id int) !Object {
	mut args := {
		'context':    json2.Any(context)
		'expression': json2.Any(expression)
	}
	if frame_id >= 0 {
		args['frameId'] = json2.Any(frame_id)
	}
	return s.call('evaluate', args)
}

fn (mut s Session) repl(expression string) !string {
	return s.evaluate('repl', expression, -1)!.text('result')
}

fn (mut s Session) disconnect_debuggee() ! {
	s.call('disconnect', {
		'terminateDebuggee': json2.Any(true)
	})!
}
