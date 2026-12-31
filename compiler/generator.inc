module c

import os
import v.flat
import v.token

pub fn vdap_version() int {
	return 1
}

// TCC may coalesce equal numeric line entries across a file switch.
// Separate the prologue from the body, including when both share one V
// line. Parameter slots are only valid at the first statement.
fn (mut g FlatGen) vdap_startup(node flat.Node) {
	if !g.line_directives || node.pos.end <= node.pos.offset { return }
	end := g.a.source_position(token.new_pos(node.pos.id, node.pos.end - 1)) or { return }
	if !os.real_path(end.filename).to_lower().starts_with(os.getenv('VDAP_ROOT').to_lower()) { return }
	g.write_line_directive_text('#line ${end.line + 1} "${generated_code_file}"')
}

fn (mut g FlatGen) vdap_function(start int, node flat.Node, name string, script bool) {
	if !g.line_directives || os.getenv('VDAP_MAP') == '' { return }
	pos := g.a.source_position(node.pos) or { return }
	path := os.real_path(pos.filename)
	if !path.to_lower().starts_with(os.getenv('VDAP_ROOT').to_lower()) { return }
	mut output := os.open_append(os.getenv('VDAP_MAP')) or { panic(err) }
	defer { output.close() }
	// The C preprocessor increments the logical line after every newline.
	// Keep each physical line in the active V statement until the next
	// compiler location. Only the V file contributes to the stop map.
	body := g.sb.cut_to(start)
	mut directive := ''
	file := '"${c_escape(path.replace('\\', '/'))}"'
	mut stops := []string{}
	mut launches := []string{}
	mut continuation := false
	mut epilogue := false
	end := g.a.source_position(token.new_pos(node.pos.id, node.pos.end - 1)) or { pos }
	lines := body.split_into_lines()
	for line in lines {
		if line == '/*vdap:epilogue*/' {
			epilogue = true
			continue
		}
		if !continuation && line.starts_with('#line ') {
			directive = line
			continue
		}
		if !continuation && line.len > 0 && !line.starts_with('#') && directive != '' {
			g.sb.writeln(directive)
			number := directive.all_after('#line ').all_before(' ')
			if !epilogue && directive.ends_with(file) {
				if number !in stops { stops << number }
				if line.contains('/*vdap:launch*/') && number !in launches { launches << number }
			}
		}
		g.sb.writeln(line)
		continuation = line.ends_with('\\')
	}
	g.last_line_directive_end = -1
	declaration := if script { 0 } else { pos.line }
	last := if script { end.line + 1 } else { end.line }
	owner := if name in ['wmain', 'main'] { name } else { node.value.replace('.', '__') }
	output.writeln('${name}\t${declaration}\t${path}\t${stops.join(',')}\t${last}\t${owner}\t${launches.join(',')},') or { panic(err) }
}

// An epilogue gets its own location, even when the C backend emits
// implicit returns or cleanup on behalf of the function.
fn (mut g FlatGen) vdap_end(node flat.Node, script bool) {
	if !g.line_directives || node.pos.end <= node.pos.offset { return }
	end := g.a.source_position(token.new_pos(node.pos.id, node.pos.end - 1)) or { return }
	path := os.real_path(end.filename)
	if path.to_lower().starts_with(os.getenv('VDAP_ROOT').to_lower()) {
		g.sb.writeln('/*vdap:epilogue*/')
		last := if script { end.line + 1 } else { end.line }
		g.write_line_directive_text('#line ${last} "${c_escape(path.replace('\\', '/'))}"')
	}
}

fn (mut g FlatGen) vdap_arguments() {
	g.writeln($embed_file('vdap_arguments.h').to_string())
}

fn (mut g FlatGen) vdap_thread_runtime() {
	g.writeln($embed_file('vdap_threads.h').to_string())
}

fn (g &FlatGen) vdap_launch(target string) string {
	original := g.spawn_start_fn()
	if target == '' || g.spawn_coroutine || !g.line_directives
		|| !os.real_path(g.cur_fn_source_file).to_lower().starts_with(os.getenv('VDAP_ROOT').to_lower()) {
		return original + '('
	}
	return '/*vdap:launch*/__vdap_dispatch(${original}, (void*)(${target}), '
}
