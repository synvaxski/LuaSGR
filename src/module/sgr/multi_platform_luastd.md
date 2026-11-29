# Lua Contract: `loadfile`, `dofile`, and the module loader
These replace the standard LuaJIT `loadfile`, `dofile` and `package.loaders[2]`. Files are read through SDL.

## `loadfile(filename [, mode [, env]])`

Loads and compiles a file without running it.

| Case | Result |
| --- | --- |
| Success | `function` |
| `filename` missing or `nil` | `nil, message` (stdin is not supported) |
| File cannot be read | `nil, message` |
| Chunk type not allowed by `mode` | `nil, message` |
| Syntax error | `nil, message` |
| `filename` or non-nil `mode` is not a string/number | raises an error |

- `mode`: `"t"` (source), `"b"` (bytecode) or `"bt"` (both, default).
- `env`: used as the function's environment if it is a table. Otherwise it is silently ignored.

## `dofile(filename)`

Loads and runs a file.

- Returns all values returned by the file.
- Raises on a missing or invalid filename, read failure, syntax error or runtime error. Runtime error objects are preserved.
- Always uses mode `"bt"` and the default environment.
- The file receives no arguments. Extra arguments to `dofile` are ignored.
- Yielding across `dofile` is not supported.

## Module loader (used by `require`)

- Each `.` in the module name becomes `/`, then replaces `?` in every `package.path` entry, tried in order.
- A leading `./` is removed before the file is opened.
- The first readable file wins. If it fails to compile, `require` raises an error and does not try later entries.
- If no file can be read, `require` continues with the next loader.
- Both source and bytecode are accepted.
- The module receives its name as `...`.

## Differences from standard LuaJIT

- `loadfile()` and `dofile()` cannot read from stdin.
- Error messages for read and mode failures are different.
- Chunk names of required modules have no leading `./` (`@x.lua`, not `@./x.lua`).
- An outer `xpcall` handler cannot see the inner stack of a runtime error raised inside `dofile`.
- The loader reads the global `package` table.
- Running out of memory may terminate the program instead of raising a Lua error.

## Important notes
- A UTF-8 BOM and a first line starting with `#` are skipped.
- File lookup follows SDL's path rules, which may differ between platforms.
