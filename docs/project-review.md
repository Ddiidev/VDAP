# VDAP project review

[Installation and first session](../README.md)

## What to ship

For a prebuilt installation, distribute **bin/vdap.exe**, the README and
the configuration for the chosen editor. Include people.v for the guided
example and this page for Winc hover. The target directory must be writable for .build.
V, GDB and the selected C compiler are external tools. MSVC also needs MinGW objcopy.

| Editor | Files to include | Notes |
| --- | --- | --- |
| Winc | [.winc/run.json](../.winc/run.json) | Adjust the adapter location. The first profile targets the folder, the second names one file. |
| Zed | [.zed/debug.json](../.zed/debug.json) | The [GDB launcher](https://github.com/zed-industries/zed/blob/main/crates/dap_adapters/src/gdb.rs) supplies `-i=dap`. |
| VS Code | [.vscode/launch.json](../.vscode/launch.json), [registration](../editors/vscode/package.json), [installer](../editors/vscode/install.ps1) | Install the local VSIX in the profile used by the project. |

## Disk usage and cleanup

The local snapshot measured 138.0 MiB allocated. **.build occupied 127.3 MiB
(92.3%)** and bin occupied 10.5 MiB. Sizes vary after every build or test.
The build directory is already ignored. Exclude it from releases.

| Contents | Action |
| --- | --- |
| Six hash-named executables in .build, about 56.8 MiB | First cleanup candidates. No current launch profile uses them. Check for running processes before deletion. |
| .build/before-zed.exe and pre-release-vscope.exe | Rollback copies. Retire after the editor and any old language servers release them and the replacement is validated. |
| Logs, entry experiments, buildcase folders, p9-build-root and hover-cpp | Keep only for reproducing those investigations. Check hand-edited sources before discarding. |
| Generated C, especially probe-line-control.c | Preserve any manual mapping changes needed for line experiments. Ordinary builds regenerate their own C. |
| .build/*.exe and matching *.exe.json for active targets | Keep each pair together. Rebuild from source before debugging if either is removed. |
| bin/vdap.exe | Keep the current binary. The editor, build commands and Winc hover alias all depend on it. |

A temporary Node verification script left in .build was removed during
this review along with the old Python cache ignore rule. No JS or Python
script is needed. Avoid deleting .build wholesale while it contains
manual experiments or active debug targets.

## What belongs in the source tree

| Component | Role and recommendation |
| --- | --- |
| cmd/vdap, v.mod | Keep the command dispatcher and module definition. |
| cmd/build, compiler | Build with `v run cmd/build`. The private compiler overlay preserves source positions during lowering and C emission. |
| vbuild | Keep. It builds the target and extracts V type and scope metadata from the compiler. This is why the V revision is pinned. |
| msdebug | Reads MSVC PDB symbols using Windows DbgHelp and writes the DWARF sections consumed by GDB. |
| native, wire | Keep. These implement DAP, GDB/MI, value decoding and Windows transport. |
| vhover, hoveripc | Keep for Winc editor hover. Other editors can request DAP evaluation directly. |
| vcheck | Keep for regression tests. A development-only entry point could separate it from releases. |
| vtrace | Optional C++/LLDB comparison using lldb-dap. |
| people.v | Keep as the single introductory example. |
| blocks.v, nested.v, probe.v, runtime.v, steps.v | Isolated under fixtures/ so that the root contains one main. The project fixture covers multiple files and a local module. |
| TASK | Preserve the history separately from release packages. |

All modules imported by [main.v](../cmd/vdap/main.v) are currently needed
to compile from source. Deleting a diagnostic module alone breaks the build.
The SQLite build and entry checks depend on the separate convert_pdf_to_db
project. Keep those checks separate from ordinary project tests.

## Winc hover

For values inside the editor, install VLS on PATH and enable the V language
plugin. The local setup uses a PATH alias named `vdaphover.exe`.
To recreate it, choose an existing directory on PATH and run from the
project root in PowerShell with symbolic link privileges. Skip this if the
link already exists.

```powershell
New-Item -ItemType SymbolicLink -Path "$HOME/bin/vdaphover.exe" -Target (Resolve-Path bin/vdap.exe).Path
Get-Command vdaphover, vls
```

In the V plugin manifest, keep existing entries and add
`{"kind":"process","command":"vdaphover"}` to permissions. Set the V
entry under contributes.languageServers to use command `vdaphover`
with args `["hover"]`. Alternatively, place the project's bin directory
on PATH and use `vdap` in both places. Use a bare command name in the
permission. Avoid a separate `lsp.commands.v` override.

Keep `"vHoverBridge": true` on the Winc debug profile, reload the plugin,
enable the language server and pause on people.v line 28. Hover over team.
The Winc tooltip shows a bounded preview (four levels, sixteen rows).
Use Variables for interactive expansion. The bridge forwards ordinary
language requests to VLS.

## Maintainer checks

From the repository root, run `v test native vbuild msdebug` for the
debugger, build options, metadata and debug symbol unit tests.
The [in-memory client](../native/debugger_test.v) sends requests to the
same DAP handlers used by editors. Each test supplies the MI stops explicitly
and checks the resulting commands and events. The thread identity comes
from the test so the scenarios do not rely on scheduling or timeouts.

For integration checks, use the commands below. The hover integration test
requires VLS.

```powershell
./bin/vdap.exe build people.v fixtures/blocks/blocks.v fixtures/steps/steps.v fixtures/probe/probe.v fixtures/nested/nested.v fixtures/runtime/runtime.v
./bin/vdap.exe test project
./bin/vdap.exe test msvc
./bin/vdap.exe test tcc
./bin/vdap.exe test matrix
./bin/vdap.exe test dap
./bin/vdap.exe test mi
v test vhover
```

To check Zed's launch argument, run the DAP suite in a fresh PowerShell session.

```powershell
$env:VDAP_TEST_MODE = '-i=dap'
try { ./bin/vdap.exe test project } finally { Remove-Item Env:VDAP_TEST_MODE }
```

The project check starts a real adapter and GDB, tests breakpoints, variable
values, DAP hover and Winc hover IPC across three source files, and then
launches the two Winc configurations. For an editor UI check, verify
breakpoint binding, expanding team, hovering, stepping into report and
continuing to exit.

## Compiler and stepping review

`vdap test matrix` runs real DAP sessions against the three supported
backends. Run it from the repository root after rebuilding VDAP.
The expected locations in [matrix.v](../vcheck/matrix.v) come from the
[fixture sources](../fixtures/launch/), independently of the emitted map.

| Case | Regression covered |
| --- | --- |
| Project, two `-d` flags, backend-specific `-ldflags`, `-o` with spaces | Check entry, F10, F11 into a module, caller, loop values and stdout `10023`. An exit from the last statement must reach termination without a runtime frame. |
| Same executable without arguments | Exercise the other branch. The program prints `missing input` and exits with 42. GDB reports that value in octal as `052`. |
| File, one define, argument `-5` | Check that an inactive branch and a closing brace are unverified. Follow F5 to the module, step out to the call, then advance past assignment. Hit one breakpoint three times with the same ID. Expect stdout `18`. |
| Stale imported module | Change the temporary module after building the standalone file. Loading its executable must fail before the target runs. |
| Script with array iteration | Both the index and item must be visible inside the body and disappear on exit. The MSVC converter groups symbols by visible scope to avoid overlapping sibling DWARF blocks. |
| Mutable method and one-line function | Read a receiver and field named `index` using V's C naming rules. Check `1` before the update, `3` afterwards, and `seed = 3` on entry to the one-line function. |

The adapter rejects an unexpected GDB breakpoint relocation in a mapped V
source. The compiler marks setup and cleanup separately from user statements.
With MSVC the DWARF line table includes a private prologue marker so GDB
can enter the function before the adapter presents its first V instruction.
The `people.v` DAP route also checks the return from an anonymous worker.
Formatting a struct for `println` generates several native statements.
They keep the call's V line so F10 can return to the suspended caller.

Windows GDB can interpret redirection and convert text through a local code
page. VDAP escapes affected UTF-16 units for transport and restores the
argument vector before V initializes `os.args`. This also protects empty
arguments, literal quotes, trailing backslashes and strings such as `-cc`
in the argument list. A native call that reads the raw process command line
can see the encoded form. Rebuild prebuilt images from older versions.

## Limits

- Inspection is read-only. Generic types, pointers and cross-module methods need
  more coverage. The mapped fixture exercises both outcomes of a branch after a
  fallible call, a record copy and an array literal. The probe test checks that
  lowered array instructions do not produce phantom stops.
- The private compiler records native Windows launches for `go` and
  `spawn`. The adapter follows the actual thread ID, target and exit events.
  [The thread fixture](../fixtures/threads/threads.v) covers detached
  workers, return values, joins and an unbuffered channel. A blocking wait
  can release the parked caller. External synchronization primitives and
  coroutine schedulers have no equivalent compiler events.
- Project mode uses V's selected files inside the target folder. External
  dependencies, including V's standard library, have no VDAP metadata.
  Structs with the same name in different modules and module-specific
  layouts can still need the raw GDB scopes.
- The converter-specific build keeps the existing output location under
  the installation for compatibility. Ordinary builds use the target folder.
