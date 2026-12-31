module vbuild

import crypto.sha256
import json2
import os
import os.filelock
import time
import msdebug

const revision = '172b051'
pub const metadata_version = 5
const sqlite_define = 'using_sqlite'

struct Local {
	fn_name string @[json: 'fn']
	name    string
	typ     string @[json: 'type']
	line    int
	kind    string
	file    string
	record_end int
	scope_end int
}

struct Metadata {
	schema  int = metadata_version
mut:
	version string
	flags   []string
	source      string
	src         string
	inputs      ?map[string]string
	structs     map[string]map[string]string
	field_order map[string][]string
	interfaces  []string
	sums        map[string][]string
	locals      []Local
	functions   []FunctionMap
	bin         string
}

// A source target owns its output directory, independently of the adapter installation.
pub fn output_path(target string) string {
	dir := if os.is_dir(target) { target } else { os.dir(target) }
	name := if os.is_dir(target) {
		os.file_name(target)
	} else {
		os.file_name(target).all_before_last('.')
	}
	return os.join_path(dir, '.build', name + exe_ext)
}

pub fn run(args []string) ! {
	cfg, paths := options(args)!
	targets := if paths.len == 0 { ['.'] } else { paths }
	for arg in targets {
		target := os.real_path(arg)
		output := cfg.destination(target)
		build(target, output, cfg)!
		println(output)
	}
}

fn build(target string, output string, cfg Options) ! {
	$if !windows {
		if cfg.cc == 'msvc' {
			return error('MSVC builds are only supported on Windows')
		}
	}
	if !os.is_dir(target) && (cfg.sqlite || !os.is_file(target) || !target.ends_with('.v')) {
		return error('Expected a V project directory or .v file: ' + target)
	}
	os.mkdir_all(os.dir(output))!
	compiler := os.find_abs_path_of_executable('v')!
	packages := setup_packages(cfg.pkgconfig, target)!
	defer { packages.restore() }
	version := capture([compiler, 'version'])!.trim_space()
	if !version.contains(revision) { return error('Unsupported V revision: ${version}') }
	compile_target(target, output, compiler, version, cfg)!
}

fn capture(args []string) !string {
	result := os.exec(args)
	if result.exit_code != 0 {
		return error('${args.join(' ')} exited with status ${result.exit_code}\n${result.output}')
	}
	return result.output
}

fn compile(args []string, cwd string, pdb string, mapping string) ! {
	compiler := os.executable()
	mut process := os.new_process(compiler)
	defer { process.close() }
	mut driver_args := ['--vdap-cc', '-nocache', '-no-parallel']
	driver_args << args
	process.set_args(driver_args)
	mut env := os.environ()
	env['VDAP_ROOT'] = cwd.trim_right('\\/') + os.path_separator
	env['VDAP_MAP'] = mapping
	process.set_work_folder(cwd)
	if pdb != '' {
		// V splits -ldflags on whitespace. Pass the quoted PDB path straight
		// to link.exe, independently of the temporary C output directory.
		env['_LINK_'] = env['_LINK_'] + ' /INCREMENTAL:NO /PDB:"' + pdb + '"'
	}
	process.set_environment(env)
	process.wait()
	if process.code != 0 {
		return error('${compiler} exited with status ${process.code}: ${process.err}')
	}
}

fn project_files(root string, lines []string) ![]string {
	prefix := root.trim_right('\\/').to_lower() + os.path_separator
	mut files := []string{}
	for line in lines {
		if !line.ends_with('.v') { continue }
		file := os.real_path(if os.is_abs_path(line) { line } else { os.join_path(root, line) })
		if file.to_lower().starts_with(prefix) && file !in files { files << file }
	}
	if files.len == 0 { return error('No compiled V files in ' + root) }
	return files
}

fn compile_target(target string, output string, compiler string, version string, cfg Options) ! {
	flags := cfg.flags()
	mut guard := filelock.new(output + '.lock')
	if !guard.wait_acquire(30 * time.second) {
		return error('Cannot acquire build lock for ' + output)
	}
	defer { guard.release() }
	project := os.is_dir(target)
	root := if project { target } else { os.dir(target) }
	staged := '${output}.${os.getpid()}${exe_ext}'
	list := staged + '.files'
	mapping := staged + '.map'
	pdb := if cfg.cc == 'msvc' { staged + '.pdb' } else { '' }
	defer {
		os.rm(mapping) or {}
		os.rm(mapping + '.inputs') or {}
		os.rm(mapping + '.types') or {}
		os.rm(list) or {}
		if pdb != '' { os.rm(pdb) or {} }
		os.rm(staged) or {}
		os.rm(staged + '.json') or {}
	}
	mut args := flags.clone()
	args << ['-dump-files', list, '-o', staged, if project { '.' } else { target }]
	// Snapshot selected files before compiling, including imported local modules.
	mut query := [compiler]
	query << flags
	query << ['-print-v-files', target]
	files := project_files(root, capture(query)!.split_into_lines())!
	mut inputs := map[string]string{}
	mut sources := map[string]string{}
	for file in files {
		sources[file] = os.read_file(file)!
		inputs[file] = sha256.hexhash(sources[file])
	}
	os.write_file(mapping, '')!
	os.write_lines(mapping + '.inputs', files)!
	compile(args, root, pdb, mapping)!
	actual := project_files(root, os.read_lines(list)!)!
	if actual.len != files.len || actual.any(it !in inputs) {
		return error('Project file selection changed during build')
	}
	mut meta := json2.decode[Metadata](os.read_file(mapping + '.types')!)!
	meta.version = version
	meta.flags = flags
	meta.functions = read_map(mapping, files)!
	if cfg.cc == 'msvc' { msdebug.convert(staged, files)! }
	if cfg.sqlite && meta.locals.any(it.typ.starts_with('db.pg.')) {
		return error('Checker selected PostgreSQL in SQLite build')
	}
	meta.src = inputs[meta.source]
	if project || files.len > 1 { meta.inputs = inputs }
	for file, bytes in sources {
		if os.read_file(file)! != bytes { return error('Source changed during build: ' + file) }
	}
	meta.bin = sha256.hexhash(os.read_file(staged)!)
	os.write_file(staged + '.json', json2.encode(meta, prettify: true))!
	os.rename(staged, output)!
	os.rename(staged + '.json', output + '.json')!
}
