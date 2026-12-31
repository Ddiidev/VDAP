module vhover

import json2
import net.urllib

fn line_start(text string, line int) int {
	mut start := 0
	for _ in 0 .. line {
		start = (text.index_after('\n', start) or { return text.len }) + 1
	}
	return start
}

// LSP positions default to UTF-16 code units while V slices use byte offsets.
fn byte_column(line string, column int) int {
	mut units := 0
	mut offset := 0
	for offset < line.len && units < column {
		byte := line[offset]
		if byte >= 0xf0 {
			if units + 1 == column {
				break
			}
			units++
		}
		units++
		offset++
		for offset < line.len && line[offset] & 0xc0 == 0x80 {
			offset++
		}
	}
	return offset
}

fn field(object map[string]json2.Any, name string) json2.Any {
	return object[name] or { json2.Any(json2.null) }
}

fn position_offset(text string, position map[string]json2.Any) int {
	start := line_start(text, field(position, 'line').int())
	line_end := text.index_after('\n', start) or { text.len }
	line := text[start..line_end].trim_right('\r')
	return start + byte_column(line, field(position, 'character').int())
}

fn update_document(mut documents map[string]string, method string, params map[string]json2.Any) {
	document := field(params, 'textDocument').as_map()
	uri := field(document, 'uri').str()
	match method {
		'textDocument/didOpen' {
			documents[uri] = field(document, 'text').str()
		}
		'textDocument/didClose' {
			documents.delete(uri)
		}
		'textDocument/didChange' {
			mut source := documents[uri]
			for raw in field(params, 'contentChanges').as_array() {
				change := raw.as_map()
				text := field(change, 'text').str()
				if range := change['range'] {
					start := position_offset(source, field(range.as_map(), 'start').as_map())
					end := position_offset(source, field(range.as_map(), 'end').as_map())
					if start <= end {
						source = source[..start] + text + source[end..]
					}
				} else {
					source = text
				}
			}
			documents[uri] = source
		}
		else {}
	}
}

fn file_path(uri string) !string {
	url := urllib.parse(uri)!
	if url.scheme != 'file' || url.path == '' || url.path.contains('\x00') {
		return error('invalid file URI')
	}
	if url.host != '' && url.host.to_lower_ascii() != 'localhost' {
		return r'\\' + url.host + url.path.replace('/', '\\')
	}
	if url.path.len < 3 || url.path[0] != `/` || url.path[2] != `:` {
		return error('file URI has no drive letter')
	}
	return url.path[1..].replace('/', '\\')
}

fn identifier_start(byte u8) bool {
	return byte.is_letter() || byte == `_`
}

fn identifier_end(line string, start int) int {
	mut end := start + 1
	for end < line.len && (identifier_start(line[end]) || line[end].is_digit()) {
		end++
	}
	return end
}

fn expression_at(line string, column int) string {
	mut start := 0
	for start <= column && start < line.len {
		if !identifier_start(line[start]) {
			start++
			continue
		}
		mut end := identifier_end(line, start)
		if column < end {
			return line[start..end]
		}
		for end + 1 < line.len {
			marker := line[end]
			part := end + 1
			if marker == `.` && identifier_start(line[part]) {
				end = identifier_end(line, part)
			} else if marker == `[` && line[part].is_digit() {
				mut close := part + 1
				for close < line.len && line[close].is_digit() {
					close++
				}
				if close >= line.len || line[close] != `]` {
					break
				}
				end = close + 1
			} else {
				break
			}
			if column < end {
				return line[start..end]
			}
		}
		start = end
	}
	return ''
}
