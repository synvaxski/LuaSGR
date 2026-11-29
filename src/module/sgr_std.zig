const std = @import("std");
const zlua = @import("zlua");
const build_options = @import("build_options");
const Lua = zlua.Lua;
const multithread = @import("./sgr/multithread.zig");

pub fn init(lua: *Lua) i32 {
    lua.newTable();
    const tbl = lua.absIndex(-1);

    lua.pushFunction(zlua.wrap(registerCallbacks));
    lua.setField(tbl, "registerCallbackFunctions");

    lua.pushFunction(zlua.wrap(registerOnErrorFn));
    lua.setField(tbl, "registerErrorHandler");

    lua.pushBoolean(build_options.noshared);
    lua.setField(tbl, "noshared");

    lua.newTable();
    multithread.init(lua);
    lua.setField(tbl, "thread");

    return 1;
}

pub fn deinit() void {
    multithread.deinit();
}

// Callbacks method
pub const CallbacksFn = struct {
    init_fn: i32,
    event_fn: i32,
    update_fn: i32,
    quit_fn: i32,
};

pub var callbacks_status: bool = false;

pub var callbacks_fn: CallbacksFn = undefined;

fn registerCallbacks(lua: *Lua) i32 {
    if (callbacks_status) return 0;
    inline for (1..5) |i| {
        const arg: i32 = @intCast(i);
        if (!lua.isFunction(arg)) typeErrorCompat(lua, arg, "function");
    }
    lua.pushValue(1);
    callbacks_fn.init_fn = lua.ref(zlua.registry_index);

    lua.pushValue(2);
    callbacks_fn.event_fn = lua.ref(zlua.registry_index);

    lua.pushValue(3);
    callbacks_fn.update_fn = lua.ref(zlua.registry_index);

    lua.pushValue(4);
    callbacks_fn.quit_fn = lua.ref(zlua.registry_index);

    callbacks_status = true;
    return 0;
}

var onerror_fn: ?i32 = null;
pub fn getOnErrorFn() ?i32 {
    return onerror_fn;
}

fn registerOnErrorFn(lua: *Lua) i32 {
    if (onerror_fn) |_| return 0;
    if (!lua.isFunction(1)) typeErrorCompat(lua, 1, "function");

    lua.pushValue(1);
    onerror_fn = lua.ref(zlua.registry_index);
    return 0;
}
pub fn typeErrorCompat(lua: *Lua, arg: i32, expected: [:0]const u8) noreturn {
    const actual = lua.typeName(lua.typeOf(arg));

    var buf: [64]u8 = undefined;
    const msg = std.mem.printSentinel(&buf, "{s} expected, got {s}", .{ expected, actual }, 0) catch "invalid type";

    lua.argError(arg, msg);
}
