module native

import os
import wire
import vbuild
import v.gen.c.naming
import json2
import time
import crypto.sha256

struct Metadata {
	schema      int
	version     string
	source      string
	src         string
	bin         string
	flags       []string
	inputs      map[string]string
	structs     map[string]map[string]string
	field_order map[string][]string
	interfaces  []string
	sums        map[string][]string
	locals      []Symbol
	functions   []vbuild.FunctionMap
}

struct Symbol {
	fn_name string @[json: 'fn']
	name    string
	typ     string @[json: 'type']
	kind    string
	file    string
	line    int
	record_end int
	scope_end int
}

struct Local {
pub mut:
	name     string
	typ      string @[json: 'type']
	value    string
	error    string
	children []Local
	raw      string @[skip]
}

interface MiPeer {
	close()
mut:
	write_line(string)
}

struct Gdb {
	lines chan string
	read_file fn (string) !string = os.read_file
	resolve_worker fn (mut Gdb) !WorkerIdentity = resolve_native_worker
mut:
	peer MiPeer
	meta       Metadata
	sources map[string]bool
	path       string
	digest     string
	step       StepState
	entry_line int
	entry_breakpoint string
	seq        int
	console    string
	events     []string
}

fn open_gdb() !Gdb {
	peer := wire.start(os.find_abs_path_of_executable('gdb')!, ['-nx', '-q', '-i', 'mi2', '-iex',
		'set auto-load off'])!
	lines := chan string{cap: 1024}
	spawn peer.lines(lines)
	mut g := Gdb{ peer: peer, lines: lines }
	g.mi('-gdb-set mi-async on')!
	g.mi('-gdb-set pagination off')!
	g.mi('-gdb-set confirm off')!
	$if !windows {
		g.cli('handle SIGPWR nostop noprint pass')!
		g.cli('handle SIGXCPU nostop noprint pass')!
	}
	return g
}

fn unquote(text string) string {
	return json2.decode[string](text) or { text.trim('"').replace(r'\"', '"').replace(r'\n', '\n').replace(r'\\', '\\') }
}

// Scan delimited tuples without interpreting punctuation inside C strings.
fn mi_end(s string, start int) int {
	mut depth := 0
	mut quoted := false
	mut i := start
	for i < s.len {
		c := s[i]
		if quoted && c == 92 {
			i += 2
			continue
		}
		if c == 34 {
			quoted = !quoted
		} else if !quoted {
			if c == 123 || c == 91 { depth++ }
			if c == 125 || c == 93 { depth-- }
		}
		i++
		if depth == 0 && !quoted { break }
	}
	return int_min(i, s.len)
}

fn int_min(a int, b int) int { return if a < b { a } else { b } }

fn mi_field(raw string, key string) string {
	needle := key + '="'
	mut i := 0
	for i < raw.len {
		pos := raw.index_after_(needle, i)
		if pos < 0 { break }
		i = pos + needle.len - 1
		if pos == 0 || raw[pos - 1] in [u8(44), 123, 91] { return unquote(raw[i..mi_end(raw, i)]) }
	}
	return ''
}

fn mi_rows(raw string, key string) []map[string]string {
	mut rows := []map[string]string{}
	prefix := key + '=['
	if !raw.contains(prefix) { return rows }
	data := raw.all_after(prefix)
	mut i := 0
	for i < data.len && data[i] != 93 {
		if data[i] != 123 {
			i++
			continue
		}
		end := mi_end(data, i)
		mut row := map[string]string{}
		i++
		for i < end - 1 {
			eq := data.index_after_('=', i)
			if eq < 0 || eq >= end - 1 { break }
			k := data[i..eq]
			i = eq + 1
			stop := mi_end(data, i)
			if data[i] == 34 { row[k] = unquote(data[i..stop]) }
			i = stop + 1
		}
		rows << row
		i = end
		if i < data.len && data[i] == 44 { i++ }
	}
	return rows
}

fn (mut g Gdb) mi(cmd string) !string {
	if cmd.contains_any('\r\n') { return error('Invalid MI command') }
	g.seq++
	token := g.seq.str()
	g.peer.write_line(token + cmd)
	g.console = ''
	for {
		select {
			line := <-g.lines {
				if line == '\x00' { return error('GDB closed') }
				if line.starts_with(token + '^') {
					result := line[token.len..]
					if result.starts_with('^error') { return error(mi_field(result, 'msg')) }
					return result
				}
				if line.starts_with('~') {
					g.console += unquote(line[1..])
				} else if line != '(gdb) ' {
					g.events << line
				}
			}
			20000 * time.millisecond {
				return error('GDB timeout: ' + cmd)
			}
		}
	}
}

fn (mut g Gdb) cli(cmd string) !string {
	g.mi('-interpreter-exec console ' + json2.encode(cmd))!
	return g.console
}

fn (mut g Gdb) eval(expr string) !string {
	return mi_field(g.mi('-data-evaluate-expression ' + json2.encode(expr))!, 'value')
}

fn (g &Gdb) checksum(path string) !string { return sha256.hexhash(g.read_file(path)!) }

fn (g &Gdb) verify() ! {
	if g.meta.schema != vbuild.metadata_version || g.meta.functions.len == 0 { return error('Rebuild the target with VDAP for the current source map and argument support') }
	if !g.meta.version.contains('172b051') || g.checksum(g.path + '.json')! != g.digest || g.checksum(g.path)! != g.meta.bin || g.checksum(g.meta.source)! != g.meta.src {
		return error('stale metadata')
	}
	for path, hash in g.meta.inputs {
		if g.checksum(path)! != hash { return error('stale project metadata') }
	}
}

fn (mut g Gdb) load_program(file string) ! {
	g.path = file
	data := g.read_file(file + '.json')!
	g.digest = sha256.hexhash(data)
	g.meta = json2.decode[Metadata](data)!
	g.sources[step_source(g.meta.source)] = true
	for path, _ in g.meta.inputs {
		if path.ends_with('.v') { g.sources[step_source(path)] = true }
	}
	g.verify()!
	g.mi('-file-exec-and-symbols ' + json2.encode(file.replace('\\', '/')))!
}

fn (g &Gdb) is_source(path string) bool {
	return path != '' && step_source(path) in g.sources
}

fn (mut g Gdb) snapshot(func string, line int) ![]Local {
	g.verify()!
	frame := g.mi('-stack-info-frame')!
	path := step_source(mi_field(frame, 'fullname'))
	symbols := g.meta.locals.filter((it.file == '' || it.file.replace('\\','/').to_lower() == path)
		&& (it.kind != 'loop' || (line > it.line && line < it.scope_end)))
	mapped := g.function_map(func, path) or { return error('Function outside V source map') }
	owner := if func.starts_with('__anon_fn_') { '__anon_at_' + mapped.declaration.str() } else { mapped.owner }
	entry := func == vbuild.entry_fn && line == g.entry_line
	g.check_stop(func, line, frame)!
	mut result := []Local{}
	mut names := []string{}
	for sym in symbols {
		if sym.fn_name != owner || sym.name in names { continue }
		names << sym.name
		mut item := Local{ name: sym.name }
		native_name := naming.c_name(sym.name)
		mut matches := symbols.filter(it.fn_name == owner && it.name == sym.name)
		if matches.len > 1 {
			// Ask DWARF for the active block's declaration before using a shadowed type.
			info := g.cli(r'info scope *$pc') or { '' }
			if !info.contains('Symbol ' + native_name + ' ') { item.error = 'out of scope' }
			matches = matches.filter(it.line < line)
			matches.sort(a.line > b.line)
		}
		x := matches[0] or { sym }
		if entry || (x.kind != 'param' && (x.line >= line || x.record_end >= line)) {
			item.error = 'not initialized'
		}
		if item.error == '' {
			if value := g.render(native_name, x.typ) {
				item = value
				item.name = x.name
			} else {
				item.error = err.msg()
			}
		}
		result << item
	}
	return result
}
