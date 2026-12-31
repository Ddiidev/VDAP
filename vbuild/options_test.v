module vbuild

import os

fn test_build_flags_keep_debug_information_and_user_defines_for_each_backend() {
	for cc in ['gcc', 'tcc', 'msvc'] {
		cfg, targets := options(['-cc', cc, '-d', 'extra', '-d', 'double', '-ldflags', 'lib1',
			'-ldflags', 'lib2', '-pkgconfig-path', 'local deps', 'project dir'])!
		assert targets == ['project dir']
		assert cfg.pkgconfig == 'local deps'
		assert cfg.defines == ['extra', 'double']
		mut expected := ['-d', 'extra', '-d', 'double', '-g', '-cc', cc]
		expected << match cc {
			'msvc' { ['-cflags', '/FS /Od'] }
			'tcc' { ['-no-retry-compilation', '-cflags', '-gdwarf-4'] }
			else { ['-cflags', '-O0'] }
		}
		expected << ['-ldflags', 'lib1', '-ldflags', 'lib2']
		assert cfg.flags() == expected
	}
}

fn test_build_rejects_ambiguous_flags_and_batch_only_output_paths() {
	for bad in [['-cc'], ['-cc', 'unknown'], ['-d'], ['-d', '-cc'], ['-d', 'bad name'],
		['-d extra', '-o', 'file.exe'], ['-o', '%~dp0out\\app.exe'], ['-o', 'out\tapp.exe'],
		['-o', 'out/app.v'], ['-o', 'app.exe', 'one.v', 'two.v'], ['-ldflags', ''],
		['-ldflags', 'a\nb'], ['-pkgconfig-path', 'x\x00y'], ['-prod', 'main.v']] {
		_, _ := options(bad) or { continue }
		assert false, 'Accepted malformed build options: ' + bad.str()
	}
}

fn test_default_and_custom_output_stay_relative_to_the_source_target() {
	folder := os.real_path(os.join_path(@VMODROOT, 'fixtures', 'launch'))
	file := os.join_path(folder, 'main.v')
	defaults, targets := options([])!
	assert targets.len == 0
	assert defaults.cc == 'gcc'
	assert defaults.destination(folder) == os.join_path(folder, '.build', 'launch' + exe_ext)
	assert defaults.destination(file) == os.join_path(folder, '.build', 'main' + exe_ext)
	custom, _ := options(['-o', 'out/debug app.exe'])!
	absolute := os.join_path(folder, 'out', 'debug app.exe')
	assert custom.destination(folder) == absolute
	assert custom.destination(file) == absolute
	configured, _ := options(['-o', absolute])!
	assert configured.destination(os.dir(folder)) == absolute
}
