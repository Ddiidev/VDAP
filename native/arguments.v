module native

import encoding.utf16
import json2
import os
import strings
import vbuild

const escaped_args_env = 'VDAP_ESCAPED_ARGS=1'
const argument_metacharacters = r'"&*<>?\|~'

fn (o Obj) strings(key string) ![]string {
	value := o[key] or { return []string{} }
	if value !is []json2.Any { return error(key + ' must be an array of strings') }
	mut result := []string{}
	for i, item in value {
		if item !is string { return error('${key}[${i}] must be a string') }
		if item.contains('\x00') { return error('${key}[${i}] contains a NUL character') }
		result << item
	}
	return result
}

// -exec-arguments is a raw Windows command line, not a JSON string list.
// Keep simple arguments readable and escape the units that GDB or the
// Windows runtime could reinterpret. See compiler/arguments.h.
fn encode_argument(arg string) string {
	mut result := strings.new_builder(arg.len)
	$if windows {
		for unit in utf16.encode(arg) {
			if unit < 32 || unit > 126 || argument_metacharacters.contains_u8(u8(unit)) {
				result.write_string('~${unit:04x}')
			} else {
				result.write_u8(u8(unit))
			}
		}
	} $else {
		for b in arg.bytes() {
			if b < 32 || b > 126 || argument_metacharacters.contains_u8(b) {
				result.write_string('~${b:02x}')
			} else {
				result.write_u8(b)
			}
		}
	}
	return result.str()
}

fn command_line(args []string) (string, bool) {
	if args.len == 0 { return '', false }
	encoded := args.map(encode_argument(it))
	return '"' + encoded.join('" "') + '"', encoded != args
}

fn (mut g Gdb) set_arguments(args []string) ! {
	line, escaped := command_line(args)
	if escaped { g.mi('-gdb-set environment ' + escaped_args_env)! }
	if line != '' { g.mi('-exec-arguments ' + line)! }
}

// The interactive frontend also passes its arguments through GDB. Only
// send escaped units to images built with the matching startup decoder.
pub fn terminal_options(program string, args []string) ![]string {
	mut options := ['-nx', '-q', '-ex', 'tbreak ' + vbuild.entry_fn]
	line, escaped := command_line(args)
	if escaped {
		message := 'Rebuild the target with VDAP before passing special characters to GDB'
		data := os.read_file(program + '.json') or { return error(message) }
		meta := json2.decode[Metadata](data) or { return error(message) }
		if meta.schema != vbuild.metadata_version { return error(message) }
		options << ['-ex', 'set environment ' + escaped_args_env]
	}
	if line != '' { options << ['-ex', 'set args ' + line] }
	options << ['-ex', 'run', program]
	return options
}
