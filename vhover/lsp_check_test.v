module vhover

import hoveripc
import json2
import net.urllib
import os
import time
import wire

fn fixture_lookup(expression string) string {
	return match expression {
		'@' { '17' }
		'team' { 'team = [Ada]' }
		'@team[0]' {
			'{"generation":17,"item":{"type":"Person","children":[{"name":"name","value":"Ada"}]}}'
		}
		'@team[0].home.zip' { '{"generation":17,"item":{"value":"42"}}' }
		'huge' { 'é'.repeat(70000) }
		else { '' }
	}
}

fn read_replies(peer &wire.Peer, replies chan string) {
	for {
		message := peer.read() or { break }
		replies <- message
	}
	replies <- ''
}

fn await_reply(replies chan string, id int) !map[string]json2.Any {
	// A cold VLS index can overlap compilation of the embedded type checker.
	deadline := time.ticks() + 30000
	for time.ticks() < deadline {
		select {
			message := <-replies {
				if message == '' {
					return error('hover exited while awaiting LSP reply ${id}')
				}
				decoded := json2.decode[map[string]json2.Any](message)!
				if field(decoded, 'id').int() == id {
					if failure := decoded['error'] {
						return error('LSP reply ${id}: ${failure}')
					}
					return field(decoded, 'result').as_map()
				}
			}
			100 * time.millisecond {
			}
		}
	}
	return error('timed out waiting for LSP reply ${id}')
}

fn check_hover(peer &wire.Peer, replies chan string, uri string, line int, column int, id int) !json2.Any {
	peer.send('{"jsonrpc":"2.0","id":${id},"method":"textDocument/hover","params":{"textDocument":{"uri":${json2.encode(uri)}},"position":{"line":${line},"character":${column}}}}')
	result := await_reply(replies, id)!
	return result['contents'] or { error('hover reply ${id} has no contents') }
}

fn test_hover_against_vls() ! {
	root := os.real_path(os.join_path(@DIR, '..'))
	file := os.join_path(root, '.build', 'hover-check-${os.getpid()}.v')
	source := 'struct Home {\n\tzip int\n}\nstruct Person {\n\thome Home\n}\nfn main() {\n\tteam := [Person{Home{42}}]\n\tprintln(team[0].home.zip)\n}\n'
	os.write_file(file, source)!
	defer { os.rm(file) or {} }
	hoveripc.listen(file, fixture_lookup)!
	assert hoveripc.lookup(file, '@') == '17'
	large := hoveripc.lookup(file, 'huge')
	assert large.len == 140000
	assert large == 'é'.repeat(70000)
	assert hoveripc.lookup(file, '@team[0].home.zip()') == ''
	assert hoveripc.lookup(file + '.missing', 'team') == ''
	uri := 'file:///' + urllib.path_escape(file.replace('\\', '/'))
	root_uri := 'file:///' + urllib.path_escape(root.replace('\\', '/'))
	server := os.getenv_opt('VDAP_TEST_SERVER') or {
		os.join_path(root, 'bin', 'vdap' + $if windows { '.exe' } $else { '' })
	}
	vls_bin := 'vls' + $if windows { '.exe' } $else { '' }
	if _ := os.find_abs_path_of_executable('vls') {
	} else if !os.is_file(os.join_path(os.home_dir(), '.vls', 'src', 'bin', vls_bin)) {
		println('skipping VLS roundtrip (vls not installed)')
		return
	}
	peer := wire.start(os.find_abs_path_of_executable(server)!, ['hover'])!
	defer { peer.close() }
	replies := chan string{cap: 32}
	spawn read_replies(peer, replies)
	peer.send('{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"processId":${os.getpid()},"rootUri":${json2.encode(root_uri)},"capabilities":{}}}')
	initialized := await_reply(replies, 1)!
	assert field(field(initialized, 'capabilities').as_map(), 'hoverProvider').bool()
	peer.send('{"jsonrpc":"2.0","method":"initialized","params":{}}')
	peer.send('{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":${json2.encode(uri)},"languageId":"v","version":1,"text":${json2.encode(source)}}}}')
	plain := check_hover(peer, replies, uri, 7, 2, 2)!.as_map()
	assert field(plain, 'kind').str() == 'plaintext'
	assert field(plain, 'value').str() == 'team = [Ada]'
	rich := check_hover(peer, replies, uri, 8, 14, 3)!.as_map()
	assert field(rich, 'kind').str() == 'markdown'
	assert field(rich, 'value').str() == '```v\nteam[0] = Person\n  name = Ada\n```'
	static_hover := check_hover(peer, replies, uri, 7, 11, 4)!
	assert json2.encode(static_hover).contains('Person')
	edit := '\t// café 😀 team[0].home.zip'
	peer.send('{"jsonrpc":"2.0","method":"textDocument/didChange","params":{"textDocument":{"uri":${json2.encode(uri)},"version":2},"contentChanges":[{"range":{"start":{"line":8,"character":0},"end":{"line":8,"character":26}},"text":${json2.encode(edit)}}]}}')
	updated := check_hover(peer, replies, uri, 8, 25, 5)!.as_map()
	assert field(updated, 'value').str() == '```v\nteam[0].home.zip = 42\n```'
	peer.send('{"jsonrpc":"2.0","id":6,"method":"shutdown","params":null}')
	await_reply(replies, 6)!
	peer.send('{"jsonrpc":"2.0","method":"exit","params":null}')
	select {
		message := <-replies {
			assert message == ''
		}
		12 * time.second {
			return error('hover did not exit after LSP shutdown')
		}
	}
}
