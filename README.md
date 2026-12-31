# VDAP

Debug a **V project directory** on Windows x64. Open the folder you would
pass to `v run .`, set a breakpoint and start **V: Debug Project**. VDAP
compiles the project with debug symbols and starts GDB. A second profile
runs a standalone V file. Linux and macOS are planned.

One executable handles compilation, the Debug Adapter Protocol (DAP) and
optional Winc hover. No Node.js, Python scripts or package manager required.

[Winc](#winc) · [Zed](#zed) · [VS Code](#vs-code) · [Troubleshooting](#troubleshooting) · [Project review](docs/project-review.md)

## Screenshots

Debugging [people.v](people.v) in VS Code (Default Dark+ theme) with the `V: Debug Project` configuration:

![VDAP in VS Code showing Variables scope V, Call Stack in report and wmain, inline values and Debug Console output](docs/screenshots/vscode-debug-report.png)

![VDAP in VS Code paused at breakpoint with active goroutine threads and inline values](docs/screenshots/vscode-debug-threads.png)

## Install

Use Windows x64 with **V 0.5.3 revision `172b051`** and GDB on PATH.
Choose GCC (default), MSVC or TCC. The build checks this V revision
because it uses compiler internals.
GDB 18.1 was tested. VLS is optional for debugging and needed for Winc editor hover.

Open PowerShell in the repository root. Verify the tools:

```powershell
v version
gdb --version
```

If you already have `bin/vdap.exe`, skip compilation. Building VDAP
itself requires Visual Studio C++ Build Tools with the Windows SDK.
Run this command from the repository root:

```powershell
v run cmd/build
```

Close active VDAP debug and hover sessions before replacing the executable.
You can add the full path of `bin` to your user PATH for command-line use.
The editor profiles below work without that step.

## First session

1. Open this repository or your own **runnable V directory**. The entry
   function can live in any file. Save your changes before launching.
2. Set up your editor below. For this repository, put a breakpoint in
   [people.v](people.v) on line 28 at `result := report(team, 'Staff')`.
3. Select **V: Debug Project**. Expand **Variables → V → team → [0]**.
   Look for Ada, Porto, 42 and the scores 7 and 9. Step Into enters `report`.
   Continue runs to the next breakpoint or exits.

For a multi-file example, use [fixtures/project](fixtures/project) as
the target. Set breakpoints in `app.v:7`, `helper.v:5`, `mathdemo/add.v:5`
and `app.v:9`. Continue between them to see 20, 40, 42 and 42.

## Editor setup

For another project, copy the relevant configuration file into the same
relative location there. Merge entries if the file already exists. The Winc
and Zed examples point to this installation at
`E:/GitHub/VDAP/bin/vdap.exe`. Replace that path in both profiles
if you installed elsewhere. Leave the adapter in one shared location.

### Winc

Use [.winc/run.json](.winc/run.json). Select **V: Debug Project** and press
**F5**. Both `cwd` and `program` are `.`. If the adapter starts outside the
project, set `cwd` to the absolute project folder. For **V: Debug File**,
change `program` from `people.v` to your standalone file, relative to `cwd`.
Keep the `dap` argument on the adapter command. See the
[Winc run configuration reference](https://winc.si/manual/appendix-e/).

The Variables panel works without VLS. For values in the editor see
[Winc hover](docs/project-review.md#winc-hover).

### Zed

Use [.zed/debug.json](.zed/debug.json). Run **debugger: start** from the
command palette. Select **V: Debug Project** for `$ZED_WORKTREE_ROOT` or
**V: Debug Current File** for `$ZED_FILE`. The GDB profile points
`gdb_path` to VDAP. It accepts Zed's `-i=dap` argument and starts the
real GDB from PATH. See [Zed debugging](https://zed.dev/docs/debugger).

### VS Code

With `bin/vdap.exe` built and a V language extension such as VLS enabled,
you can make and install the VSIX yourself.

1. Open PowerShell in the **VDAP** folder, where this README lives.
2. Create the VSIX with this command. It only creates a file.

   ```powershell
   .\editors\vscode\install.ps1 -PackageOnly
   ```

3. Open the `.build` folder in File Explorer. Find the `.vsix` file printed in step 2.
4. Open the **project you want to debug** in VS Code. Press **Ctrl+Shift+X**.
   Drag the VSIX onto the Extensions panel and confirm installation.
   This uses the active profile.
5. In **Run and Debug**, choose **V: Debug Project** and press **F5**.
   For a standalone script, choose **V: Debug Current File**.

If your project has no launch configuration, copy [.vscode/launch.json](.vscode/launch.json).
The VSIX registers the absolute path to your local `bin/vdap.exe`.
Keep that executable in place. Repeat these steps on another computer
or after moving the executable. No `tasks.json` is needed.

## Choosing a target

| DAP `program` | Action |
| --- | --- |
| `.` or a directory | Build the directory as a V project, including local imports. |
| `cmd/server` | Build this runnable subdirectory. Set `cwd` separately for runtime data files. |
| `scripts/demo.v` | Build one file and the local modules it imports. Use project mode for sibling declarations. |
| `.build/demo.exe` | Load an existing executable and matching `.exe.json` without rebuilding. |

Relative targets resolve against `cwd`. Pass application arguments in
`args`. Project output goes in `<project>/.build/<folder-name>.exe`.
File output goes in `.build` beside the source, using the file stem.
Keep the generated metadata beside its executable. Set breakpoints in
files compiled into the target. Unused modules and test files are excluded
by the V compiler. When debugging a subdirectory, local metadata covers
sources under that directory.

## Source mapping

VDAP builds its own debug compiler into `vdap.exe`. The build command
creates a temporary copy of the parser, lowering and C generator modules,
applies the instrumentation in [compiler](compiler/) and removes the copy
after compilation. The installed V sources and your project stay unchanged.
Keep the matching V distribution on PATH for its libraries and toolchain.

When you start a project or file, VDAP compiles the target without V's
module cache or parallel code generation to collect one complete map per build.
This can increase build times. It writes a function and statement map
into the adjacent `.exe.json` and emits V locations into the native debug
symbols. F10 follows the actual execution through GDB. A stop on a declaration
precedes its assignment. A line with no emitted instructions may have no
breakpoint. **Rebuild old executable targets once** to generate the version 5
map and argument support. A project or file launch does this automatically.

F11 enters a function at the first statement where its parameters can be
read. F10 skips compiler cleanup at the closing brace. A breakpoint on a
function declaration resolves to its first executable statement. A line
excluded by a compile-time condition stays unverified. GCC may revisit
the loop condition between iterations even when TCC or MSVC goes straight
to the next iteration.
Editor configurations that launch a directory or a V file do this automatically.

## Stepping through go and spawn

In an editor, pause on a `go` or `spawn` statement. VDAP uses the V
compiler's launch map and the Windows ID of the thread created by that
statement. It works with named functions and anonymous functions.

| Command | What happens |
| --- | --- |
| F5 (Continue) | Run to the next breakpoint, exception or program exit. |
| F10 (Step Over) | Stop at the next statement in the caller. A breakpoint inside the worker can stop the next resume. |
| F11 (Step Into) | Stop in the new worker, even without a breakpoint there. |
| Shift+F11 (Step Out) | Leave the current function. Leaving the worker returns to its caller when that thread is still parked. |

Try line 13 of [people.v](people.v). F10 goes to line 21. F11 from line 13
goes to line 14. To see both stops in sequence, set a breakpoint on line
14 and press F10 twice from line 13. The key bindings may vary by editor.

This applies to native Windows x64 threads in projects rebuilt with the
current VDAP. During a blocking channel wait or join, the debugger can
release the caller so the program can make progress. Its position may then
change. No extra channel or change to your V source is required.

## Compiler options and application arguments

Put V compiler options in `buildArgs` and the arguments to your program in
`args`. Each option and its value are separate strings. For example, this
VS Code launch profile builds with MSVC and passes exactly one argument
to the API. V reads the port as `os.args[1]`.

```json
{
  "name": "V: Debug Project",
  "type": "vdap",
  "request": "launch",
  "program": "${workspaceFolder}",
  "cwd": "${workspaceFolder}",
  "buildArgs": [
    "-cc", "msvc",
    "-d", "using_sqlite",
    "-d", "dev_static_gzip",
    "-ldflags", "-Wl,/LIBPATH:${workspaceFolder}/out/msvc-libs",
    "-o", "out/tabua-mare-api-debug.exe"
  ],
  "args": ["3330"]
}
```

For a simple project, just use `"buildArgs": ["-cc", "msvc"]`. The
defines and library directory above are specific to the API. Its
`out/msvc-libs` needs `crypto.lib` and `libpq.lib` as prepared by
`run-msvc.bat`. Put the runtime DLLs beside the executable or on PATH.
Avoid running the watch script during a debug session.

- **MSVC** needs Visual Studio C++ Build Tools and MinGW `objcopy` on PATH.
  VDAP sets `-g`, `/FS` and `/Od`, reads the temporary PDB with Windows
  DbgHelp and embeds DWARF line, type and local variable information for GDB.
- **TCC** uses `-gdwarf-4` and disables automatic fallback to GCC. Use
  `"buildArgs": ["-cc", "tcc"]` with a DWARF-capable TCC. Some aggregate
  parameters can be missing from its debug information.
- **GCC** remains the default with `-g` and `-O0`.

The output path after `-o` is relative to the target directory or the
standalone source file's folder. Use forward slashes in JSON. In a batch
file `%~dp0` means the script directory. VS Code uses `${workspaceFolder}`.
Never put `watch`, `run` or the project path in `buildArgs`. Use `program` for
the target. To debug a prebuilt executable, omit `buildArgs`.

Each string in `args` becomes one entry in `os.args`, including empty
strings, spaces, quotes, backslashes and Unicode. For example, use
`"args": ["3330", "São Paulo", "", "C:\\data\\"]`. The program receives
the port as `os.args[1]`. A NUL character is invalid.

### PostgreSQL with TCC on Windows

When TCC rejects a GNU import archive such as `libpq.dll.a`, it can
link directly to `libpq.dll`. For the API example, keep the DLL and its
dependencies in `out` and set these build arguments in a second profile.

```json
"buildArgs": [
  "-cc", "tcc",
  "-d", "using_sqlite",
  "-d", "dev_static_gzip",
  "-pkgconfig-path", ".vscode/tcc",
  "-o", "out/tabua-mare-api-debug-tcc.exe"
]
```

Create `.vscode/tcc/libpq.pc` in the API project. Adjust the header
directory to match the local V installation and PostgreSQL version.

```ini
Name: libpq
Description: PostgreSQL client for TCC on Windows
Version: 18
Cflags: -IE:/Progs/v3/thirdparty/pg/libpq
Libs: ${pcfiledir}/../../out/libpq.dll
```

`-pkgconfig-path` needs `pkg-config` or MinGW `pkgconf` on PATH.
VDAP prepends the specified folder to the build's package search path.
With MinGW `pkgconf` alone, it creates a temporary `pkg-config.exe` alias
for V and removes it after the build. No system environment change is needed.

## Command line

With `vdap.exe` on PATH, run from the project folder.

```powershell
vdap build .
vdap build -cc msvc -d my_define -o out/demo.exe .
vdap debug out/demo.exe 3330
vdap build scripts/demo.v
vdap debug .
vdap debug scripts/demo.v
```

`build` defaults to the current directory. `debug <target>` starts an
interactive GDB terminal at `wmain`. Use an editor for the V variable tree.
`vdap dap` runs the adapter over stdio. The older `vdap debug` without a
target remains a DAP alias. The converter's `build --sqlite-project <dir>`
is a separate compatibility command.

## Debugger unit tests

Run `v test native` from the repository root. For a list of the individual
scenarios, run `v -stats native/debugger_test.v`.

The tests drive the DAP session with in-memory GDB replies, compiler
metadata and thread events. They check stepping, breakpoints, variables,
hover and session cleanup without launching GDB, an editor or a target
program. The [integration checks](docs/project-review.md#maintainer-checks)
exercise real builds and debugger sessions separately.

Run `./bin/vdap.exe test matrix` from the repository root to compare
TCC, GCC and MSVC with GDB. This requires all three toolchains. The
[matrix](vcheck/matrix.v) uses temporary copies of [small V programs](fixtures/launch/).
It checks file and line numbers, breakpoints, stepping, hover, program
arguments, output and exit status. It does not start an editor or a database.

## Troubleshooting

| Symptom | What to check |
| --- | --- |
| Unsupported V revision | Check `v version` and `where.exe v`. Use the pinned compiler. |
| No variables or stale metadata | Rebuild with `vdap.exe build` and check that the matching `.exe.json` exists. |
| VS Code does not recognize `vdap` | Check the project window's profile, install the debugger into that profile and reload the window. |
| Winc shows “Not started” | Click the server name in the status bar and choose **Enable** for this folder. |
| Stepping stalls inside an external blocking call | Pause, set a breakpoint after the call and continue to let other threads run. |

For coverage, limits, tests and cleanup recommendations, see the
[project review](docs/project-review.md).
