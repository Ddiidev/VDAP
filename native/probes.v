module native

import json2
import time

fn (mut g Gdb) wait_stop() !string {
	for {
		if g.events.len > 0 {
			line := g.events[0]
			g.events.delete(0)
			if line.starts_with('*stopped') { return line }
		} else {
			select {
				line := <-g.lines {
					if line == '\x00' { return error('GDB closed') }
					if line.starts_with('*stopped') { return line }
				}
				15 * time.second {
					return error('GDB timeout waiting for stop')
				}
			}
		}
	}
}

fn (mut g Gdb) probe_command(cmd string) !string {
	if cmd.starts_with('-interpreter-exec console ') {
		text := json2.decode[string](cmd.all_after('console '))!
		args := text.fields()
		if args[0] == 'vbreak' {
			g.choose_location(args[1].int(), if args.len > 2 { args[2].int() } else { 0 })!
			return ''
		}
		if args[0] == 'vshow' {
			info := g.mi('-stack-info-frame')!
			for v in g.snapshot(mi_field(info, 'func'), mi_field(info, 'line').int())! {
				if v.name == args[1] {
					if v.error != '' { return v.error }
					return v.name + ' ' + v.typ + ' = ' + v.raw
				}
			}
			return error('unknown symbol')
		}
		return g.cli(text)!
	}
	response := g.mi(cmd)!
	if response.starts_with('^running') { return g.wait_stop()! }
	return response
}

pub fn probe(program string, commands []string) !string {
	mut g := open_gdb()!
	defer { g.peer.close() }
	g.load_program(program)!
	mut log := ''
	for cmd in commands {
		result := g.probe_command(cmd) or { err.msg() }
		log += result + '\n'
	}
	return log
}
