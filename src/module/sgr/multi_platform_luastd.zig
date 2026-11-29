// Note: Gen by claude
const std = @import("std");
const zlua = @import("zlua");
const c = @import("sdl");
const Lua = zlua.Lua;
const init_manager = @import("../../manager/init_manager.zig");

/// loadfile has three fixed argument slots: (filename, mode, env).
/// loadFileForLua normalises the stack to exactly these three, so the
/// compiled chunk (or the error pair) always starts at index fixed_args + 1.
const fixed_args = 3;

pub fn init(lua: *Lua) void {
    lua.pushFunction(zlua.wrap(loadFileForLua));
    lua.setGlobal("loadfile");
    lua.pushFunction(zlua.wrap(doFile));
    lua.setGlobal("dofile");

    _ = lua.getGlobal("package");
    _ = lua.getField(-1, "loaders");
    lua.pushInteger(2);
    lua.pushFunction(zlua.wrap(luaload));
    lua.setTable(-3);
    lua.pop(2);
}

pub fn loadFile(file: [:0]const u8) struct { status: bool, content: []const u8 } {
    const gpa = init_manager.getGPA();

    var size: usize = 0;
    const raw_data = c.SDL_LoadFile(file.ptr, &size) orelse {
        const sdlerr: [:0]const u8 = std.mem.span(c.SDL_GetError());
        const err = gpa.print("cannot open {s}: {s}", .{ file, sdlerr }) catch @panic("Out of memory");
        return .{ .status = false, .content = err };
    };
    defer c.SDL_free(raw_data);

    const data_ptr: [*c]const u8 = @ptrCast(raw_data);
    const data = gpa.dupe(u8, data_ptr[0..size]) catch @panic("Out of memory");

    return .{ .status = true, .content = data };
}

// ============================================================================
// Shared compile step (same prefix handling as luaL_loadfile)
// ============================================================================

/// Drops a UTF-8 BOM and a first line starting with '#' (shebang).
/// The '\n' that ends the '#' line is kept so line numbers stay correct.
fn skipPrefix(content: []const u8) []const u8 {
    var s = content;
    if (std.mem.startsWith(u8, s, "\xEF\xBB\xBF")) s = s[3..];
    if (s.len > 0 and s[0] == '#') {
        s = if (std.mem.indexOfScalar(u8, s, '\n')) |nl| s[nl..] else s[s.len..];
    }
    return s;
}

/// Compiles `raw` (file content) honouring `mode` ("b", "t", "bt").
/// Success: the compiled function is on top of the stack, returns true.
/// Failure: the error message is on top of the stack, returns false.
fn compileChunk(lua: *Lua, gpa: std.mem.Allocator, raw: []const u8, path: []const u8, mode: []const u8) bool {
    const content = skipPrefix(raw);

    // LuaJIT bytecode starts with ESC (0x1B).
    const is_binary = content.len > 0 and content[0] == 0x1b;
    const wanted: u8 = if (is_binary) 'b' else 't';
    if (std.mem.indexOfScalar(u8, mode, wanted) == null) {
        const kind: []const u8 = if (is_binary) "binary" else "text";
        const msg = gpa.print("attempt to load a {s} chunk (mode is '{s}')", .{ kind, mode }) catch @panic("Out of memory");
        defer gpa.free(msg);
        _ = lua.pushString(msg);
        return false;
    }

    const chunk_name = gpa.printSentinel("@{s}", .{path}, 0) catch @panic("Out of memory");
    defer gpa.free(chunk_name);

    lua.loadBuffer(content, chunk_name) catch |err| switch (err) {
        error.OutOfMemory => @panic("Out of memory"),
        error.LuaSyntax => return false, // message is already on the stack
    };
    return true;
}

// ============================================================================
// loadfile / dofile
// ============================================================================

/// loadfile([filename [, mode [, env]]])
fn loadFileForLua(lua: *Lua) i32 {
    const gpa = init_manager.getGPA();

    // The standard loadfile reads stdin here; there is no stdin in this runtime.
    if (lua.isNoneOrNil(1)) {
        lua.pushNil();
        _ = lua.pushString("loadfile: reading from stdin is not supported");
        return 2;
    }

    // Everything that can raise a Lua error happens before the first allocation,
    // because raising skips Zig `defer`s.
    const file = lua.checkString(1);
    lua.setTop(fixed_args); // [file, mode, env]

    var mode: []const u8 = "bt";
    if (!lua.isNoneOrNil(2)) {
        mode = lua.toString(2) catch {
            lua.argError(2, "string expected");
        };
    }
    // Like LuaJIT, `env` is only applied when it is a table.
    const env_is_table = lua.typeOf(3) == .table;

    const result = loadFile(file);
    defer gpa.free(result.content);

    if (!result.status) {
        lua.pushNil();
        _ = lua.pushString(result.content);
        return 2;
    }

    if (!compileChunk(lua, gpa, result.content, file, mode)) {
        lua.pushNil();
        lua.insert(-2); // [.., nil, message]
        return 2;
    }

    if (env_is_table) {
        lua.pushValue(3);
        lua.setFnEnvironment(-2) catch unreachable; // pops the table, sets the function's env
    }
    return 1;
}

/// dofile([filename]) - extra arguments are ignored, like the standard one.
fn doFile(lua: *Lua) i32 {
    lua.setTop(1);
    const count = loadFileForLua(lua);
    if (count == 2) lua.raiseError(); // message is on top

    // Stack: [file, mode, env, chunk]. The call replaces `chunk` with its results.
    lua.protectedCall(.{ .results = @intCast(zlua.mult_return) }) catch |err| {
        if (err == error.OutOfMemory) @panic("Out of memory");
        lua.raiseError(); // rethrow the original error object
    };
    return lua.getTop() - fixed_args;
}

// ============================================================================
// package.loaders[2]
// ============================================================================

const SearchResult = union(enum) {
    /// A compiled chunk is on top of the Lua stack. Payload: owned file path.
    loaded: []u8,
    /// Nothing found in package.path. Payload: owned "\n\tno file '...'" lines.
    /// `require` goes on with the next loader.
    not_found: []u8,
    /// A real error (bad package table, syntax error in the module).
    /// Payload: owned message. The caller must raise it AFTER freeing everything.
    failed: []u8,
};

/// Does all the work of the loader without ever raising a Lua error, so every
/// `defer` here runs normally. Raising is left to `luaload`.
fn searchModule(lua: *Lua, gpa: std.mem.Allocator, name: []const u8) SearchResult {
    if (lua.getGlobal("package") != .table) {
        lua.pop(1);
        return .{ .failed = gpa.dupe(u8, "'package' must be a table") catch @panic("Out of memory") };
    }
    _ = lua.getField(-1, "path");
    const path = lua.toString(-1) catch {
        lua.pop(2);
        return .{ .failed = gpa.dupe(u8, "'package.path' must be a string") catch @panic("Out of memory") };
    };
    const path_copy = gpa.dupe(u8, path) catch @panic("Out of memory");
    defer gpa.free(path_copy);
    lua.pop(2);

    const module_path = gpa.dupe(u8, name) catch @panic("Out of memory");
    defer gpa.free(module_path);
    std.mem.replaceScalar(u8, module_path, '.', '/');

    var not_found: std.ArrayList(u8) = .empty;
    defer not_found.deinit(gpa);

    var it = std.mem.tokenizeScalar(u8, path_copy, ';');
    while (it.next()) |token| {
        const new_len = std.mem.replacementSize(u8, token, "?", module_path);
        const fullpath: [:0]u8 = gpa.allocSentinel(u8, new_len, 0) catch @panic("Out of memory");
        defer gpa.free(fullpath);
        _ = std.mem.replace(u8, token, "?", module_path, fullpath);

        const currentpath: [:0]const u8 = if (std.mem.startsWith(u8, fullpath, "./")) fullpath[2..] else fullpath;

        const file = loadFile(currentpath);
        defer gpa.free(file.content);

        if (!file.status) {
            const line = gpa.print("\n\tno file '{s}'", .{fullpath}) catch @panic("Out of memory");
            defer gpa.free(line);
            not_found.appendSlice(gpa, line) catch @panic("Out of memory");
            continue;
        }

        if (!compileChunk(lua, gpa, file.content, currentpath, "bt")) {
            // The file exists but is broken: this is an error, not "not found".
            const err_mes = lua.toString(-1) catch "Unknown Error!";
            const final_err = gpa.print("error loading module '{s}' from file '{s}':\n\t{s}", .{ name, currentpath, err_mes }) catch @panic("Out of memory");
            lua.pop(1);
            return .{ .failed = final_err };
        }
        return .{ .loaded = gpa.dupe(u8, currentpath) catch @panic("Out of memory") };
    }

    return .{ .not_found = not_found.toOwnedSlice(gpa) catch @panic("Out of memory") };
}

fn luaload(lua: *Lua) i32 {
    const gpa = init_manager.getGPA();
    const name = lua.checkString(1); // raises (if at all) before any allocation

    switch (searchModule(lua, gpa, name)) {
        .loaded => |p| {
            _ = lua.pushString(p);
            gpa.free(p);
            return 2; // chunk, file path
        },
        .not_found => |m| {
            _ = lua.pushString(m);
            gpa.free(m);
            return 1;
        },
        .failed => |m| {
            _ = lua.pushString(m); // Lua copies the string
            gpa.free(m);
            lua.raiseError();
        },
    }
}
