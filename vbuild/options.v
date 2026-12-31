module vbuild

import os

pub const exe_ext = $if windows { '.exe' } $else { '' }
pub const entry_fn = $if windows { 'wmain' } $else { 'main' }

pub fn is_binary_target(target string) bool {
	if os.is_dir(target) {
		return false
	}
	$if windows {
		return target.to_lower().ends_with('.exe')
	} $else {
		return !target.to_lower().ends_with('.v') && !target.ends_with('/') && !target.ends_with('\\')
	}
}

pub struct Options {
pub:
	cc        string = 'gcc'
	defines   []string
	output    string
	linker    []string
	pkgconfig string
	sqlite    bool
}

// Only consume explicit compiler options. Everything after the options is
// a source target. Program arguments never enter the build command.
pub fn options(args []string) !(Options, []string) {
	mut cc := 'gcc'
	mut defines := []string{}
	mut output := ''
	mut linker := []string{}
	mut pkgconfig := ''
	mut index := 0
	if args.len > 0 && args[0] == '--sqlite-project' {
		if args.len != 2 { return error('Usage: vdap build --sqlite-project <directory>') }
		return Options{ defines: [sqlite_define], sqlite: true }, args[1..]
	}
	for index < args.len && args[index].starts_with('-') {
		option := args[index]
		value := args[index + 1] or { return error('Missing value for ' + option) }
		if value == '' || value.contains_any('\r\n\x00') {
			return error('Invalid value for ' + option)
		}
		match option {
			'-cc' {
				if value !in ['gcc', 'msvc', 'tcc'] {
					return error('Expected -cc msvc, tcc or gcc')
				}
				cc = value
			}
			'-d' {
				if !is_word(value) { return error('Expected a V define name after -d') }
				defines << value
			}
			'-o' {
				$if windows {
					if !value.to_lower().ends_with('.exe') || value.contains('%~dp0') || value.contains('\t') {
						return error('Use an .exe path relative to the project, e.g. out/app-debug.exe')
					}
				} $else {
					if value.to_lower().ends_with('.v') || value.ends_with('/') || value.ends_with('\\')
						|| value.contains('%~dp0') || value.contains('\t') {
						return error('Use a binary path relative to the project, e.g. out/app-debug')
					}
				}
				output = value
			}
			'-ldflags' { linker << value }
			'-pkgconfig-path' { pkgconfig = value }
			else { return error('Unsupported build option: ' + option) }
		}
		index += 2
	}
	if output != '' && args.len - index > 1 { return error('-o accepts a single build target') }
	return Options{ cc: cc, defines: defines, output: output, linker: linker, pkgconfig: pkgconfig }, args[index..]
}

pub fn (o Options) destination(target string) string {
	if o.sqlite {
		return os.join_path(os.dir(os.dir(os.executable())), '.build', os.file_name(target) + exe_ext)
	}
	if o.output == '' { return output_path(target) }
	if os.is_abs_path(o.output) { return os.norm_path(o.output) }
	dir := if os.is_dir(target) { target } else { os.dir(target) }
	return os.norm_path(os.join_path(dir, o.output))
}

fn (o Options) flags() []string {
	mut result := []string{}
	for define in o.defines { result << ['-d', define] }
	result << ['-g', '-cc', o.cc]
	match o.cc {
		'msvc' { result << ['-cflags', '/FS /Od'] }
		'tcc' { result << ['-no-retry-compilation', '-cflags', '-gdwarf-4'] }
		else { result << ['-cflags', '-O0'] }
	}
	for value in o.linker { result << ['-ldflags', value] }
	return result
}
