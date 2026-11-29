const std = @import("std");
const zlua = @import("zlua");
const luafile = @import("../lua/luafile.zig");
const sgr_std = @import("../module/sgr_std.zig");
const multiplatform_luastd = @import("../module/sgr/multi_platform_luastd.zig");
const Lua = zlua.Lua;
const sdl = @import("sdl");

pub const ffi_lib: [:0]const u8 = "sgr.ffi";
pub const sgr_init_name: [:0]const u8 = "sgr.init";

const c = zlua.c;
const integrated_lib_err = "Integrated LuaSGR's File Syntax error!";
pub const LuaInitError = error{
    LuaInitError,
};
pub const LuaVm = struct {
    lua: *Lua,
    allocator: std.mem.Allocator,
    pub fn init(allocator: std.mem.Allocator) error{OutOfMemory}!*LuaVm {
        const L = try Lua.init(allocator);
        errdefer L.deinit();
        L.openLibs();

        // Get ffi library
        _ = L.getGlobal("require");
        _ = L.pushString("ffi");
        L.protectedCall(.{
            .args = 1,
            .results = 1,
        }) catch @panic("LuaJIT FFI is not available");
        L.setField(zlua.registry_index, ffi_lib);

        const lua_vm = try allocator.create(LuaVm);
        errdefer allocator.destroy(lua_vm);
        lua_vm.* = LuaVm{
            .lua = L,
            .allocator = allocator,
        };
        multiplatform_luastd.init(L);

        return lua_vm;
    }

    pub fn load(self: *LuaVm) void {
        self.registerModule("sgr_std", zlua.wrap(sgr_std.init));
        const L = self.lua;

        L.loadBuffer(luafile.sdl3_ffi, "@sdl3_ffi") catch |err| switch (err) {
            error.OutOfMemory => @panic("Out of memory"),
            else => @panic(integrated_lib_err),
        };
        self.registerLuaModule("sdl3_ffi", -1);

        L.loadBuffer(luafile.sgr_init, "@sgr_init") catch |err| switch (err) {
            error.LuaSyntax => @panic(integrated_lib_err),
            error.OutOfMemory => @panic("Out of memory"),
        };
        L.protectedCall(.{}) catch |err| switch (err) {
            error.OutOfMemory => @panic("Out of memory"),
            else => {
                const luaerr = L.toString(-1) catch "Unknown Error!";
                std.debug.panic("Error while run init file: {s}", .{luaerr});
            },
        };
    }

    pub fn run(self: *LuaVm) LuaInitError!void {
        const L = self.lua;
        L.loadBuffer(luafile.sgr_run, "@sgr_run") catch |err| switch (err) {
            error.LuaSyntax => @panic(integrated_lib_err),
            error.OutOfMemory => @panic("Out of memory"),
        };
        L.protectedCall(.{ .results = 1 }) catch |err| switch (err) {
            error.OutOfMemory => @panic("Out of memory"),
            else => {
                const luaerr = L.toString(-1) catch "Unknown Error!";
                std.debug.panic("Error while run runner file: {s}", .{luaerr});
            },
        };
        defer L.pop(1);
        if (L.isString(-1)) {
            const err = L.toString(-1) catch "Unknown Error";
            sdl.SDL_Log("%s", err.ptr);
            return LuaInitError.LuaInitError;
        }
    }

    pub fn registerModule(self: *LuaVm, name: [:0]const u8, init_fn: zlua.CFn) void {
        const lua = self.lua;
        _ = lua.getGlobal("package");
        _ = lua.getField(-1, "preload");
        lua.pushFunction(init_fn);
        lua.setField(-2, name);
        lua.pop(2);
    }
    pub fn registerLuaModule(self: *LuaVm, name: [:0]const u8, index: i32) void {
        const lua = self.lua;
        const idx = lua.absIndex(index);

        _ = lua.getGlobal("package");
        _ = lua.getField(-1, "preload");
        lua.pushValue(idx);
        lua.setField(-2, name);
        lua.pop(2);
        lua.remove(idx);
    }

    pub fn deinit(self: *LuaVm) void {
        self.lua.deinit();
        self.allocator.destroy(self);
    }
};
