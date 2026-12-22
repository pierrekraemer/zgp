const std = @import("std");
const zgp_log = std.log.scoped(.zgp);

const AppContext = @import("../AppContext.zig");
const geometry_utils = @import("../geometry/utils.zig");
const vec = @import("../geometry/vec.zig");
const Vec3f = vec.Vec3f;

pub const description: []const u8 = "Load one or more SurfaceMesh files (.off, .obj, .ply).";

pub const usage: []const u8 =
    \\Usage: -s load_surface_mesh [-n|--normalize] [-c|--center] <mesh_file1> [mesh_file2 ...]
    \\
    \\Options:
    \\  -n, --normalize    Normalize each mesh to fit in a unit cube
    \\  -c, --center       Center each mesh at the origin
    \\
    \\Arguments:
    \\  mesh_file1 [...]   List of surface mesh files to load
;

pub fn run(app_ctx: *AppContext, args: []const [:0]const u8) !void {
    var normalize = false;
    var center = false;
    var mesh_count: usize = 0;

    for (args) |arg| {
        if (std.mem.eql(u8, arg, "-n") or std.mem.eql(u8, arg, "--normalize")) {
            normalize = true;
        } else if (std.mem.eql(u8, arg, "-c") or std.mem.eql(u8, arg, "--center")) {
            center = true;
        } else if (arg.len > 0 and arg[0] == '-') {
            zgp_log.err("load_surface_mesh: unknown option '{s}'", .{arg});
            return error.InvalidArgs;
        } else {
            mesh_count += 1;
        }
    }

    if (mesh_count == 0) {
        zgp_log.err("load_surface_mesh: missing mesh file argument(s)", .{});
        return error.MissingArgs;
    }

    for (args) |arg| {
        if (std.mem.eql(u8, arg, "-n") or
            std.mem.eql(u8, arg, "--normalize") or
            std.mem.eql(u8, arg, "-c") or
            std.mem.eql(u8, arg, "--center"))
        {
            continue;
        }

        const t = std.Io.Timestamp.now(app_ctx.io, .real);

        const sm = try app_ctx.surface_mesh_store.loadSurfaceMeshFromFile(arg);
        const info = app_ctx.surface_mesh_store.surfaceMeshInfo(sm);
        const vertex_position = info.std_datas.vertex_position.?;

        if (normalize) {
            // scale the mesh position in the range [0, 1]
            const bb_min, const bb_max = geometry_utils.boundingBox(vertex_position.data);
            geometry_utils.scale(vertex_position.data, 1.0 / vec.maxComponent(vec.sub(bb_max, bb_min)));
        }
        if (center) {
            geometry_utils.centerAround(vertex_position.data, vec.zero(Vec3f));
        }

        app_ctx.surface_mesh_store.surfaceMeshDataUpdated(sm, .vertex, Vec3f, vertex_position);
        app_ctx.surface_mesh_store.surfaceMeshConnectivityUpdated(sm);
        app_ctx.selectModel(.{ .surface_mesh = sm });

        const elapsed: f64 = @floatFromInt(std.Io.Timestamp.untilNow(t, app_ctx.io, .real).nanoseconds);
        zgp_log.info("Mesh loaded in : {d:.3}ms", .{elapsed / std.time.ns_per_ms});
    }
}
