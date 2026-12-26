const std = @import("std");
const zgp_log = std.log.scoped(.zgp);

const AppContext = @import("../AppContext.zig");
const SurfaceMesh = @import("../models/surface/SurfaceMesh.zig");

pub const description: []const u8 = "Compute outdated standard datas for the selected (or named) model, plus BVH for a SurfaceMesh.";

pub const usage: []const u8 =
    \\Usage: -s compute_std_data [--mesh <name>] [--all] [--no-bvh]
    \\
    \\Options:
    \\  -m, --mesh <name>    Target a specific SurfaceMesh by name
    \\  --all                Run on all loaded SurfaceMeshes
    \\  --no-bvh             Skip building/updating the BVH for SurfaceMeshes
;

fn computeForSurfaceMesh(app_ctx: *AppContext, sm: *SurfaceMesh, build_bvh: bool) !void {
    app_ctx.surface_mesh_std_datas.updateComputableStdDatas(sm);
    if (build_bvh and app_ctx.surface_mesh_store.surfaceMeshInfo(sm).std_datas.vertex_position != null) {
        try app_ctx.surface_mesh_store.updateBVH(sm);
    }
}

pub fn run(app_ctx: *AppContext, args: []const [:0]const u8) !void {
    var target_mesh_name: ?[]const u8 = null;
    var compute_all = false;
    var build_bvh = true;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--mesh") or std.mem.eql(u8, arg, "-m")) {
            if (i + 1 >= args.len) {
                zgp_log.err("compute_std_data: option '{s}' requires a mesh name", .{arg});
                return error.MissingArgs;
            }
            i += 1;
            target_mesh_name = args[i];
        } else if (std.mem.eql(u8, arg, "--all")) {
            compute_all = true;
        } else if (std.mem.eql(u8, arg, "--no-bvh")) {
            build_bvh = false;
        } else {
            zgp_log.err("compute_std_data: unknown argument '{s}'", .{arg});
            return error.InvalidArgs;
        }
    }

    if (target_mesh_name != null and compute_all) {
        zgp_log.err("compute_std_data: --mesh and --all cannot be used together", .{});
        return error.InvalidArgs;
    }

    if (target_mesh_name) |mesh_name| {
        const sm = app_ctx.surface_mesh_store.surface_meshes.get(mesh_name) orelse {
            zgp_log.err("compute_std_data: surface mesh '{s}' not found", .{mesh_name});
            return error.ModelNotFound;
        };
        try computeForSurfaceMesh(app_ctx, sm, build_bvh);
    } else if (compute_all) {
        for (app_ctx.surface_mesh_store.surface_meshes.values()) |sm| {
            try computeForSurfaceMesh(app_ctx, sm, build_bvh);
        }
    } else {
        switch (app_ctx.selected_model) {
            .surface_mesh => |sm| try computeForSurfaceMesh(app_ctx, sm, build_bvh),
            .point_cloud => zgp_log.info("compute_std_data: no computable standard datas for PointCloud", .{}),
            .incidence_graph => zgp_log.info("compute_std_data: no computable standard datas for IncidenceGraph", .{}),
            .none => {
                zgp_log.err("compute_std_data: no model selected", .{});
                return error.NoSelectedModel;
            },
        }
    }
}
