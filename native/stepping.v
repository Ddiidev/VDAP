module native

import json2
import os
import strconv
import vbuild

struct SourceLine {
	pc   u64
	line int
}

fn step_address(text string) !u64 {
	address := text.trim_space().all_before(' ')
	if !address.starts_with('0x') {
		return error('Invalid debugger address: ' + text)
	}
	return strconv.parse_uint(address[2..], 16, 64)
}

fn step_source(path string) string {
	return os.real_path(path).replace('\\', '/').to_lower()
}

fn (mut g Gdb) source_lines() ![]SourceLine {
	return g.lines_for(g.meta.source)
}

fn (mut g Gdb) lines_for(file string) ![]SourceLine {
	source := file.replace('\\', '/')
	data := g.mi('-symbol-list-lines ' + json2.encode(source))!
	mut result := []SourceLine{}
	for row in mi_rows(data, 'lines') {
		result << SourceLine{
			pc:   step_address(row['pc'])!
			line: row['line'].int()
		}
	}
	return result
}

fn source_ranges(rows []SourceLine, line int) []u64 {
	mut starts := []u64{}
	mut previous := 0
	for row in rows {
		// GCC can emit several adjacent rows for one V statement.
		if row.line == line && previous != line && row.pc !in starts {
			starts << row.pc
		}
		previous = row.line
	}
	starts.sort()
	return starts
}

fn (g &Gdb) function_map(owner string, path string) ?vbuild.FunctionMap {
	for f in g.meta.functions {
		if f.name == owner && f.file.replace('\\','/').to_lower() == path { return f }
	}
	return none
}

// Resolve function declarations to the first emitted statement with a
// machine location. Never let GDB slide a breakpoint into another function.
fn (mut g Gdb) resolve_line(source string, line int) !int {
	path := step_source(source)
	if !g.is_source(source) { return line }
	mut candidates := []int{}
	mut mapped := false
	for f in g.meta.functions {
		if f.file.replace('\\','/').to_lower() != path { continue }
		if line == f.declaration {
			candidates << f.lines
		} else if line in f.lines {
			mapped = true
		}
	}
	// An anonymous function can start on its parent's spawn statement.
	if mapped { candidates.prepend(line) }
	rows := g.lines_for(source)!
	for n in candidates {
		if rows.any(it.line == n) { return n }
	}
	return error('No executable V statement at ${source}:${line}')
}

fn break_command(source string, line int, temporary bool) string {
	prefix := if temporary { '-break-insert -t ' } else { '-break-insert ' }
	return prefix + '--source ' + json2.encode(source.replace('\\', '/')) + ' --line ${line}'
}

fn (mut g Gdb) entry() !int {
	main := g.function_map(vbuild.entry_fn, step_source(g.meta.source)) or { return error('No V main in source map') }
	line := g.resolve_line(main.file, main.declaration)!
	result := g.mi(break_command(main.file, line, true))!
	if mi_field(result, 'func') != vbuild.entry_fn || mi_field(result, 'line').int() != line {
		return error('Entry breakpoint not resolved at the first statement')
	}
	g.entry_breakpoint = mi_field(result, 'number')
	return line
}

fn (mut g Gdb) breakpoint(source string, line int) !string {
	result := g.mi(break_command(source, line, false))!
	number := mi_field(result, 'number')
	if number == '' { return error('GDB did not return a breakpoint number') }
	mapped := g.is_source(source)
	mut bound := ''
	// A launch and an anonymous declaration can share a line. GDB creates
	// an extra location on the first line of the child in this case.
	for location in mi_rows('locations=[' + result.all_after('bkpt=') + ']', 'locations') {
		if location['func'] == '' { continue }
		if mapped && (location['line'].int() != line || (location['fullname'] != ''
			&& step_source(location['fullname']) != step_source(source))) {
			if location['number'] != number { g.mi('-break-disable ' + location['number'])! }
			continue
		}
		bound = location['func']
	}
	if mapped && bound == '' {
		g.mi('-break-delete ' + number)!
		return error('GDB could not bind the requested V statement at ${source}:${line}')
	}
	if bound != '' { g.step.breaks[number] = bound }
	return number
}

fn (mut g Gdb) choose_location(line int, index int) ! {
	g.verify()!
	g.program_counter() or { return error('stop at ${vbuild.entry_fn} first') }
	pcs := source_ranges(g.source_lines()!, line)
	if index == 0 && pcs.len != 1 {
		return error('select location explicitly (1-based)')
	}
	selected := if index == 0 { 1 } else { index }
	if selected < 1 || selected > pcs.len {
		return error('invalid location')
	}
	pc := pcs[selected - 1]
	g.mi('-break-insert -t *0x${pc:x}')!
}

fn (mut g Gdb) program_counter() !u64 {
	return step_address(g.eval('$pc')!)
}

fn (g &Gdb) check_stop(owner string, line int, frame string) ! {
	file := mi_field(frame, 'fullname')
	if !g.is_source(file) { return error('wrong source') }
	f := g.function_map(owner, step_source(file)) or { return error('Function outside V source map') }
	if line !in f.lines || line != mi_field(frame, 'line').int() {
		return error('Location outside V source map')
	}
}
