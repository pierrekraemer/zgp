const SurfaceMeshScalarField = @This();

const AppContext = @import("../AppContext.zig");
const Module = @import("Module.zig");

app_ctx: *AppContext = undefined,
module: Module = .{
    .name = "Surface Mesh Scalar Field",
    .supported_models = .{ .surface_mesh = true },
    .vtable = &.{},
},

/// Modules are default-constructed in AppContext init function, and then initialized in AppContext wireUp function.
pub fn init(smsf: *SurfaceMeshScalarField, app_ctx: *AppContext) !void {
    smsf.app_ctx = app_ctx;
    try app_ctx.surface_mesh_store.addListener(&smsf.module);
}

pub fn deinit(smsf: *SurfaceMeshScalarField) void {
    smsf.app_ctx.surface_mesh_store.removeListener(&smsf.module);
}
