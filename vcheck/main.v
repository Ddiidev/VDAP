module vcheck

import os
import rand
import json2

type Object = map[string]json2.Any

fn (o Object) get(key string) json2.Any {
	return o[key] or { json2.Any(json2.Null{}) }
}

fn (o Object) text(key string) string {
	value := o[key] or { return '' }
	return value.str()
}

fn (o Object) flag(key string) bool {
	value := o[key] or { return false }
	return value is bool && value
}

fn (o Object) number(key string) int {
	return o.get(key).int()
}

fn (o Object) list(key string) []json2.Any {
	value := o.get(key)
	return if value is []json2.Any { value } else { []json2.Any{} }
}

fn (o Object) object(key string) Object {
	value := o.get(key)
	return if value is map[string]json2.Any { Object(value) } else { Object{} }
}

pub fn run() {
	if os.args.len != 3 || os.args[2] !in ['dap', 'project', 'msvc', 'tcc', 'mi', 'sqlite', 'entry', 'matrix', 'api'] {
		eprintln('Usage: vdap.exe test dap | project | msvc | tcc | mi | sqlite | entry | matrix | api')
		exit(2)
	}
	// The compiler exports VEXE at startup. The probe expects the fixture's
	// initial executable-path setup to run and hit its first breakpoint.
	os.unsetenv('VEXE')
	executable := os.executable()
	root := os.dir(os.dir(executable))
	os.chdir(root) or {
		eprintln(err)
		exit(1)
	}
	run_check(os.args[2], root) or {
		eprintln('FAIL ${os.args[2]}: ${err.msg()}')
		exit(1)
	}
}

fn run_check(command string, root string) ! {
	match command {
		'matrix' { check_matrix(root)! }
		'api' { check_api(root)! }
		'project', 'msvc', 'tcc' { check_project(root, command)! }
		'dap' { check_dap(root)! }
		'mi' { check_mi()! }
		'sqlite' { check_sqlite(root)! }
		'entry' { check_entry(root)! }
		else {}
	}
}

fn expect(condition bool, message string) ! {
	if !condition {
		return error(message)
	}
}

fn equal[T](actual T, expected T, label string) ! {
	expect(actual == expected, '${label}: expected ${expected}, got ${actual}')!
}

fn contains(actual string, expected string) ! {
	expect(actual.contains(expected), 'Expected "${expected}" in "${actual}"')!
}

fn item(items []json2.Any, index int) !Object {
	entry := items[index] or { return error('Missing item ${index} in ${items}') }
	return Object(entry.as_map())
}

fn named(items []json2.Any, name string) !Object {
	for entry in items {
		fields := Object(entry.as_map())
		if fields.text('name') == name {
			return fields
		}
	}
	return error('Missing ${name} in ${items}')
}

fn read_profile(path string, name string) !Object {
	data := json2.decode[Object](os.read_file(path)!)!
	return named(data.list('debug'), name)
}

fn slash(path string) string {
	return path.replace('\\', '/')
}

fn scratch_dir(prefix string) !string {
	path := os.real_path(os.join_path('.build', '${prefix}-${rand.ulid()}'))
	os.mkdir(path)!
	return path
}
