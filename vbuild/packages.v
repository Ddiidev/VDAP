module vbuild

import os
import rand

// Only the build child needs the project-specific package search path.
// Keep the compiler's file query and actual compilation in the same environment.
struct PackageEnv {
	path     string
	original ?string
	alias    string
}

fn setup_packages(path string, target string) !PackageEnv {
	if path == '' { return PackageEnv{} }
	root := if os.is_dir(target) { target } else { os.dir(target) }
	dir := if os.is_abs_path(path) { path } else { os.join_path(root, path) }
	if !os.is_dir(dir) { return error('Missing pkg-config directory: ' + dir) }
	old := os.getenv('PATH')
	original := os.getenv_opt('PKG_CONFIG_PATH')
	mut alias := ''
	if _ := os.find_abs_path_of_executable('pkg-config') {
		// Prefer an existing installation.
	} else {
		// Some MinGW distributions ship pkgconf only under its own name.
		// V calls pkg-config explicitly. Use a private, ephemeral alias.
		exe := os.find_abs_path_of_executable('pkgconf') or { return error('Install pkg-config or pkgconf for -pkgconfig-path') }
		alias = os.join_path(os.temp_dir(), 'vdap-pc-' + rand.ulid())
		os.mkdir(alias)!
		copy_pkgconf(exe, alias) or {
			remove_alias(alias)
			return err
		}
		os.setenv('PATH', alias + os.path_delimiter + old, true)
	}
	mut search := [os.real_path(dir)]
	if prev := original { search << prev }
	os.setenv('PKG_CONFIG_PATH', search.join(os.path_delimiter), true)
	return PackageEnv{ path: old, original: original, alias: alias }
}

fn copy_pkgconf(exe string, dir string) ! {
	os.cp(exe, os.join_path(dir, 'pkg-config' + exe_ext))!
	$if windows {
		for file in os.ls(os.dir(exe))! {
			if file.starts_with('libpkgconf-') && file.ends_with('.dll') {
				os.cp(os.join_path(os.dir(exe), file), os.join_path(dir, file))!
			}
		}
	}
}

fn remove_alias(dir string) {
	for file in os.ls(dir) or { return } {
		if file == 'pkg-config' + exe_ext || (file.starts_with('libpkgconf-') && file.ends_with('.dll')) {
			os.rm(os.join_path(dir, file)) or {}
		}
	}
	os.rmdir(dir) or {}
}

fn (p PackageEnv) restore() {
	if p.path == '' { return }
	if p.alias != '' {
		os.setenv('PATH', p.path, true)
		remove_alias(p.alias)
	}
	if prev := p.original {
		os.setenv('PKG_CONFIG_PATH', prev, true)
	} else {
		os.unsetenv('PKG_CONFIG_PATH')
	}
}
