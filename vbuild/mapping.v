module vbuild

import os

pub struct FunctionMap {
pub:
	name        string
	file        string
	declaration int
	end         int
	lines       []int
	owner       string
	launches    []int
}

fn read_map(path string, files []string) ![]FunctionMap {
	mut functions := []FunctionMap{}
	mut known := map[string]string{}
	for file in files { known[file.to_lower()] = file }
	for record in os.read_lines(path)! {
		fields := record.split('\t')
		if fields.len != 7 { return error('Invalid compiler source map') }
		file := known[fields[2].to_lower()] or { continue }
		lines := fields[3].split(',').map(it.int()).filter(it > 0)
		if lines.len == 0 { continue }
		functions << FunctionMap{fields[0], file, fields[1].int(), fields[4].int(), lines, fields[5], fields[6].split(',').map(it.int()).filter(it > 0)}
	}
	if functions.len == 0 {
		return error('No V functions mapped. Rebuild VDAP using v run cmd/build')
	}
	return functions
}
