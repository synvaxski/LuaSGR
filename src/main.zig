const std = @import("std");
pub const c = @import("sdl");
const init_manager = @import("manager/init_manager.zig");
const sgr_std = @import("module/sgr_std.zig");
const zlua = @import("zlua");
const Lua = zlua.Lua;
const lua_manager = @import("manager/lua_manager.zig");
const builtin = @import("builtin");

var lua: *Lua = undefined;

var debug_allocator: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});
var allocator = switch (builtin.optimize) {
    .debug, .safe => debug_allocator.allocator(),
    .fast, .small => std.heap.smp_allocator,
};
var isMainRunning = false;

// Decrale 2 function in SDL_main.h
pub const SDL_main_func = ?*const fn (argc: c_int, argv: [*c][*c]u8) callconv(.c) c_int;
pub const SDL_AppInit_func = ?*const fn (appstate: [*c]?*anyopaque, argc: c_int, argv: [*c][*c]u8) callconv(.c) c.SDL_AppResult;
pub const SDL_AppIterate_func = ?*const fn (appstate: ?*anyopaque) callconv(.c) c.SDL_AppResult;
pub const SDL_AppEvent_func = ?*const fn (appstate: ?*anyopaque, event: [*c]c.SDL_Event) callconv(.c) c.SDL_AppResult;
pub const SDL_AppQuit_func = ?*const fn (appstate: ?*anyopaque, result: c.SDL_AppResult) callconv(.c) void;
pub extern fn SDL_RunApp(argc: c_int, argv: [*c][*c]u8, mainFunction: SDL_main_func, reserved: ?*anyopaque) c_int;
pub extern fn SDL_EnterAppMainCallbacks(argc: c_int, argv: [*c][*c]u8, appinit: SDL_AppInit_func, appiter: SDL_AppIterate_func, appevent: SDL_AppEvent_func, appquit: SDL_AppQuit_func) c_int;

pub fn main(init: std.process.Init) !void {
    isMainRunning = true;
    std.log.info("SGR: Initializing the runtime(starting)", .{});

    try init_manager.init(allocator);

    lua = init_manager.getLuaVm().lua;

    // Add args for lua
    const args = try init.minimal.args.toSlice(init.arena.allocator()); // It'll be memory leak, but args too small to effect
    pushArg(args);

    // Load lua
    init_manager.getLuaVm().load();
    try init_manager.getLuaVm().run();

    // Check callbacks, if not then run main function
    if (sgr_std.callbacks_status) {
        const status = SDL_RunApp(0, null, SDL_main, null);
        if (status != 0) {
            c.SDL_Log("Failed to init sdl");
            return error.SDLRunAppFailed;
        }
    } else {
        if (lua.getGlobal("main") != .function) return;
        lua.protectedCall(.{}) catch |err| {
            if (safe_call(err) != c.SDL_APP_SUCCESS) return error.LuaError;
        };
        init_manager.deinit();
    }
}

export fn SDL_main(argc: c_int, argv: [*c][*c]u8) callconv(.c) c_int {
    if (!isMainRunning) {
        std.log.info("SGR: Running without zig's main function", .{});
        std.log.info("SGR: Initializing the runtime(starting)", .{});

        init_manager.init(allocator) catch |err| {
            c.SDL_Log("Failed to init: %s", @errorName(err).ptr);
            return 1;
        };
        lua = init_manager.getLuaVm().lua;

        if (argc != 0) {
            const args = argv[0..@intCast(argc)];

            const args_buffer = allocator.alloc([:0]const u8, @intCast(argc)) catch @panic("Out of memory");
            defer allocator.free(args_buffer);

            for (args, 0..) |arg, i| {
                args_buffer[i] = std.mem.span(arg);
            }
            pushArg(args_buffer);
        }

        init_manager.getLuaVm().load();
        init_manager.getLuaVm().run() catch return 1;
        if (!sgr_std.callbacks_status) {
            c.SDL_Log("SGR: No callback functions found(need callback)");
            return 1;
        }
    }
    return SDL_EnterAppMainCallbacks(argc, argv, appInit, appIterate, appEvent, appQuit);
}

fn appInit(appstate: ?*?*anyopaque, argc: c_int, argv: [*c][*c]u8) callconv(.c) c.SDL_AppResult {
    _ = appstate;
    _ = argc;
    _ = argv;

    std.log.info("SGR: Initializing the runtime(in callbacks)", .{});

    _ = lua.getIndexRaw(zlua.registry_index, sgr_std.callbacks_fn.init_fn);
    lua.protectedCall(.{ .results = 1 }) catch |err| {
        return safe_call(err);
    };
    return toStatus(lua);
}

fn appEvent(appstate: ?*anyopaque, event: ?*c.SDL_Event) callconv(.c) c.SDL_AppResult {
    _ = appstate;
    if (event) |ev| {
        if (ev.type == c.SDL_EVENT_QUIT) {
            return c.SDL_APP_SUCCESS;
        }

        _ = lua.getIndexRaw(zlua.registry_index, sgr_std.callbacks_fn.event_fn);
        lua.pushLightUserdata(ev);
        lua.protectedCall(.{ .args = 1, .results = 1 }) catch |err| {
            return safe_call(err);
        };
        return toStatus(lua);
    }
    return c.SDL_APP_CONTINUE;
}

fn appIterate(appstate: ?*anyopaque) callconv(.c) c.SDL_AppResult {
    _ = appstate;

    _ = lua.getIndexRaw(zlua.registry_index, sgr_std.callbacks_fn.update_fn);
    lua.protectedCall(.{ .results = 1 }) catch |err| {
        return safe_call(err);
    };

    return toStatus(lua);
}

fn appQuit(appstate: ?*anyopaque, result: c.SDL_AppResult) callconv(.c) void {
    _ = appstate;

    _ = lua.getIndexRaw(zlua.registry_index, sgr_std.callbacks_fn.quit_fn);
    lua.pushInteger(@intCast(result));
    lua.protectedCall(.{ .args = 1 }) catch {};

    init_manager.deinit();
}
// Util Function
fn safe_call(err: anyerror) c.SDL_AppResult { // Cause CallError isnt public, we use anyerror and check LuaRuntime
    if (err == error.LuaRuntime or err == error.LuaMsgHandler) {
        const onerror = sgr_std.getOnErrorFn() orelse {
            const luaerr = lua.toString(-1) catch "Unknown Lua Error";
            c.SDL_Log("%s", luaerr.ptr);
            return c.SDL_APP_FAILURE;
        };
        _ = lua.getIndexRaw(zlua.registry_index, onerror);
        lua.pushValue(-2);
        lua.protectedCall(.{ .args = 1 }) catch {
            const luaerr = lua.toString(-1) catch "Unknown Lua Error";
            c.SDL_Log("%s", luaerr.ptr);
            lua.pop(2);
            return c.SDL_APP_FAILURE;
        };
        lua.pop(1);
        return c.SDL_APP_CONTINUE;
    } else if (err == error.OutOfMemory) @panic("Out of memory");

    c.SDL_Log("Panic! Unknown Lua Error!");
    return c.SDL_APP_FAILURE;
}

fn pushArg(args: []const []const u8) void {
    const len: i32 = @intCast(args.len);
    lua.createTable(len - 1, 2);

    var index: i32 = -1; // We can use i64, but use i32 and intcast for peace of mind
    for (args) |arg| {
        lua.pushInteger(@intCast(index));
        _ = lua.pushString(arg);
        lua.setTable(-3);

        index += 1;
    }
    lua.setGlobal("arg");
}
fn toStatus(l: *Lua) c.SDL_AppResult {
    const v = l.toInteger(-1) catch 0;
    l.pop(1);
    std.debug.assert(l.getTop() == 0);
    return if (v >= 0 and v <= 2) @intCast(v) else c.SDL_APP_CONTINUE;
}
