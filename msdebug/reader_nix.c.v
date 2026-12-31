module msdebug

pub fn convert(exe string, files []string) ! {
	return error('MSVC debug symbols are only supported on Windows (${exe}, ${files.len} files)')
}
