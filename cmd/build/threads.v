module main

import os

// Patch the generator's typed spawn paths, including calls through a
// function value. Never re-evaluate user expressions to obtain an address.
fn instrument_threads(file string) ! {
	mut code := os.read_file(file)!
	// Only redirect calls. The TCC compatibility header declares this Win32
	// function after the runtime, so a macro with its public name is unsafe.
	direct := 'g.write(g.direct_call_name_for_call(id, target_name))'
	code = replace_exact(code, direct,
		"if target_name in ['C.SleepConditionVariableSRW', 'C.sem_wait', 'C.pthread_cond_wait'] { g.needs_thread_runtime = true\n g.write(match target_name { 'C.SleepConditionVariableSRW' { '__vdap_sleep' } 'C.sem_wait' { '__vdap_sem_wait' } else { '__vdap_cond_wait' } }) } else { " +
			direct + ' }', 1)!
	code = replace_exact(code, "mut wrapper := ''\n\tmut arg_expr := 'NULL'", "mut vdap_target := ''\n\tmut wrapper := ''\n\tmut arg_expr := 'NULL'", 1)!
	for spec in [['ensure_noarg_spawn_wrapper(cfn, ret_ct)', 'cfn'], ['ensure_receiver_spawn_wrapper(g.cname(method_name), receiver_ct, ret_ct)',
		'g.cname(method_name)']] {
		key := 'wrapper = g.' + spec[0]
		code = replace_exact(code, key, key + '\nvdap_target = ' + spec[1], 2)!
	}
	start := r'${g.spawn_start_fn()}('
	code = replace_exact(code, start, '@VDAP@', 3)!
	for expr in ['vdap_target', 'cfn', r"'_sa${tmp}->f'"] {
		code = code.replace_once('@VDAP@', r'${g.vdap_launch(' + expr + ')}')
	}
	os.write_file(file, code)!
}

fn replace_exact(code string, key string, value string, count int) !string {
	if code.count(key) != count { return error('Unsupported V spawn generator: ' + key) }
	return code.replace(key, value)
}
