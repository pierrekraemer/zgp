const SurfaceMeshCurvature = @This();

const std = @import("std");
const assert = std.debug.assert;

const imgui_utils = @import("../ui/imgui.zig");
const zgp_log = std.log.scoped(.zgp);

const c = @import("c");

const AppContext = @import("../AppContext.zig");
const Module = @import("Module.zig");
const SurfaceMesh = @import("../models/surface/SurfaceMesh.zig");

const vec = @import("../geometry/vec.zig");
const Vec3f = vec.Vec3f;

const curvature = @import("../models/surface/curvature.zig");

app_ctx: *AppContext = undefined,
module: Module = .{
    .name = "Surface Mesh Curvature",
    .supported_models = .{ .surface_mesh = true },
    .vtable = &.{
        .surfaceMeshCreated = surfaceMeshCreated,
        .surfaceMeshDestroyed = surfaceMeshDestroyed,
        .rightClickMenu = rightClickMenu,
    },
},
surface_meshes_curvature_datas: std.AutoHashMapUnmanaged(*SurfaceMesh, curvature.SurfaceMeshCurvatureDatas) = .empty,

/// Modules are default-constructed in AppContext init function, and then initialized in AppContext wireUp function.
pub fn init(smc: *SurfaceMeshCurvature, app_ctx: *AppContext) !void {
    smc.app_ctx = app_ctx;
    try app_ctx.surface_mesh_store.addListener(&smc.module);
}

pub fn deinit(smc: *SurfaceMeshCurvature) void {
    smc.surface_meshes_curvature_datas.deinit(smc.app_ctx.allocator);
    smc.app_ctx.surface_mesh_store.removeListener(&smc.module);
}

pub fn surfaceMeshCurvatureDatas(smc: *SurfaceMeshCurvature, surface_mesh: *SurfaceMesh) curvature.SurfaceMeshCurvatureDatas {
    return smc.surface_meshes_curvature_datas.get(surface_mesh).?;
}

/// Part of the Module interface.
/// Create and store a CurvatureDatas for the created SurfaceMesh.
pub fn surfaceMeshCreated(m: *Module, surface_mesh: *SurfaceMesh) void {
    const smc: *SurfaceMeshCurvature = @alignCast(@fieldParentPtr("module", m));
    _ = smc.surface_meshes_curvature_datas.put(smc.app_ctx.allocator, surface_mesh, .{}) catch {
        zgp_log.err("Error creating CurvatureDatas for new SurfaceMesh", .{});
    };
}

/// Part of the Module interface.
/// Remove the CurvatureDatas associated to the destroyed SurfaceMesh.
pub fn surfaceMeshDestroyed(m: *Module, surface_mesh: *SurfaceMesh) void {
    const smc: *SurfaceMeshCurvature = @alignCast(@fieldParentPtr("module", m));
    _ = smc.surface_meshes_curvature_datas.remove(surface_mesh);
}

fn computeVertexCurvatures(
    smc: *SurfaceMeshCurvature,
    sm: *SurfaceMesh,
    vertex_position: SurfaceMesh.VertexData(Vec3f),
    vertex_normal: SurfaceMesh.VertexData(Vec3f),
    edge_dihedral_angle: SurfaceMesh.EdgeData(f32),
    edge_length: SurfaceMesh.EdgeData(f32),
    face_area: SurfaceMesh.FaceData(f32),
    radius_ratio: f32,
    vertex_curvature: *curvature.SurfaceMeshCurvatureDatas,
) !void {
    const t = std.Io.Timestamp.now(smc.app_ctx.io, .real);

    try curvature.computeVertexCurvatures(
        sm,
        vertex_position,
        vertex_normal,
        edge_dihedral_angle,
        edge_length,
        face_area,
        radius_ratio,
        vertex_curvature,
    );

    const elapsed: f64 = @floatFromInt(std.Io.Timestamp.untilNow(t, smc.app_ctx.io, .real).nanoseconds);
    zgp_log.info("Curvatures computed in : {d:.3}ms", .{elapsed / std.time.ns_per_ms});

    smc.app_ctx.surface_mesh_store.surfaceMeshDataUpdated(sm, .vertex, f32, vertex_curvature.vertex_kmin.?);
    smc.app_ctx.surface_mesh_store.surfaceMeshDataUpdated(sm, .vertex, Vec3f, vertex_curvature.vertex_Kmin.?);
    smc.app_ctx.surface_mesh_store.surfaceMeshDataUpdated(sm, .vertex, f32, vertex_curvature.vertex_kmax.?);
    smc.app_ctx.surface_mesh_store.surfaceMeshDataUpdated(sm, .vertex, Vec3f, vertex_curvature.vertex_Kmax.?);
    smc.app_ctx.surface_mesh_store.surfaceMeshDataUpdated(sm, .vertex, f32, vertex_curvature.vertex_kgaussian.?);
    smc.app_ctx.surface_mesh_store.surfaceMeshDataUpdated(sm, .vertex, f32, vertex_curvature.vertex_kmean.?);
    smc.app_ctx.view.requestRedraw();
}

/// Part of the Module interface.
/// Describe the right-click menu interface.
pub fn rightClickMenu(m: *Module) void {
    const smc: *SurfaceMeshCurvature = @alignCast(@fieldParentPtr("module", m));
    const sm_store = &smc.app_ctx.surface_mesh_store;

    assert(smc.app_ctx.selected_model.modelType() == .surface_mesh);
    const sm = smc.app_ctx.selected_model.surface_mesh;
    var curvature_datas = smc.surface_meshes_curvature_datas.getPtr(sm).?;
    const info = sm_store.surfaceMeshInfo(sm);

    const UiData = struct {
        var radius_ratio: f32 = 1.5;
    };

    const style = c.ImGui_GetStyle();

    c.ImGui_PushItemWidth(c.ImGui_GetWindowWidth() - style.*.ItemSpacing.x * 2);
    defer c.ImGui_PopItemWidth();

    if (c.ImGui_BeginMenu(m.name.ptr)) {
        defer c.ImGui_EndMenu();

        if (c.ImGui_BeginMenu("Curvature")) {
            defer c.ImGui_EndMenu();
            c.ImGui_Text("Min curvature");
            c.ImGui_PushID("MinCurvature");
            switch (imgui_utils.surfaceMeshCellDataComboBox(sm, .vertex, f32, curvature_datas.vertex_kmin)) {
                .unchanged => {},
                .cleared => curvature_datas.vertex_kmin = null,
                .changed => |data| curvature_datas.vertex_kmin = data,
            }
            c.ImGui_PopID();
            c.ImGui_Text("Min curvature dir");
            c.ImGui_PushID("MinCurvatureDir");
            switch (imgui_utils.surfaceMeshCellDataComboBox(sm, .vertex, Vec3f, curvature_datas.vertex_Kmin)) {
                .unchanged => {},
                .cleared => curvature_datas.vertex_Kmin = null,
                .changed => |data| curvature_datas.vertex_Kmin = data,
            }
            c.ImGui_PopID();
            c.ImGui_Text("Max curvature");
            c.ImGui_PushID("MaxCurvature");
            switch (imgui_utils.surfaceMeshCellDataComboBox(sm, .vertex, f32, curvature_datas.vertex_kmax)) {
                .unchanged => {},
                .cleared => curvature_datas.vertex_kmax = null,
                .changed => |data| curvature_datas.vertex_kmax = data,
            }
            c.ImGui_PopID();
            c.ImGui_Text("Max curvature dir");
            c.ImGui_PushID("MaxCurvatureDir");
            switch (imgui_utils.surfaceMeshCellDataComboBox(sm, .vertex, Vec3f, curvature_datas.vertex_Kmax)) {
                .unchanged => {},
                .cleared => curvature_datas.vertex_Kmax = null,
                .changed => |data| curvature_datas.vertex_Kmax = data,
            }
            c.ImGui_PopID();
            c.ImGui_Text("Gaussian curvature");
            c.ImGui_PushID("GaussianCurvature");
            switch (imgui_utils.surfaceMeshCellDataComboBox(sm, .vertex, f32, curvature_datas.vertex_kgaussian)) {
                .unchanged => {},
                .cleared => curvature_datas.vertex_kgaussian = null,
                .changed => |data| curvature_datas.vertex_kgaussian = data,
            }
            c.ImGui_PopID();
            c.ImGui_Text("Mean curvature");
            c.ImGui_PushID("MeanCurvature");
            switch (imgui_utils.surfaceMeshCellDataComboBox(sm, .vertex, f32, curvature_datas.vertex_kmean)) {
                .unchanged => {},
                .cleared => curvature_datas.vertex_kmean = null,
                .changed => |data| curvature_datas.vertex_kmean = data,
            }
            c.ImGui_PopID();

            if (c.ImGui_ButtonEx(c.ICON_FA_DATABASE ++ " Create curvature datas", c.ImVec2{ .x = c.ImGui_GetContentRegionAvail().x, .y = 0.0 })) {
                const curvature_datas_info = @typeInfo(curvature.SurfaceMeshCurvatureDatas).@"struct";
                inline for (curvature_datas_info.field_names, curvature_datas_info.field_types) |field_name, field_type| {
                    if (@field(curvature_datas, field_name) == null) {
                        const maybe_data = sm.addData(@typeInfo(field_type).optional.child.CellType, @typeInfo(field_type).optional.child.DataType, field_name);
                        if (maybe_data) |data| {
                            @field(curvature_datas, field_name) = data;
                        } else |err| {
                            zgp_log.err("Error adding {s} ({s}: {s}) data: {}", .{ field_name, @tagName(@typeInfo(field_type).optional.child.CellType), @typeName(@typeInfo(field_type).optional.child.DataType), err });
                        }
                    }
                }
            }

            const disabled =
                info.std_datas.vertex_position == null or
                info.std_datas.vertex_normal == null or
                info.std_datas.edge_dihedral_angle == null or
                info.std_datas.edge_length == null or
                info.std_datas.face_area == null or
                curvature_datas.vertex_kmin == null or
                curvature_datas.vertex_Kmin == null or
                curvature_datas.vertex_kmax == null or
                curvature_datas.vertex_Kmax == null or
                curvature_datas.vertex_kgaussian == null or
                curvature_datas.vertex_kmean == null;
            if (disabled) {
                c.ImGui_BeginDisabled(true);
            }
            c.ImGui_Text("Radius ratio (w.r.t. mean edge length)");
            c.ImGui_PushID("Radius ratio");
            _ = c.ImGui_SliderFloatEx("", &UiData.radius_ratio, 1.0, 10.0, "%.1f", c.ImGuiSliderFlags_Logarithmic);
            c.ImGui_PopID();
            if (c.ImGui_ButtonEx(c.ICON_FA_GEAR ++ " Compute curvatures", c.ImVec2{ .x = c.ImGui_GetContentRegionAvail().x, .y = 0.0 })) {
                smc.computeVertexCurvatures(
                    sm,
                    info.std_datas.vertex_position.?,
                    info.std_datas.vertex_normal.?,
                    info.std_datas.edge_dihedral_angle.?,
                    info.std_datas.edge_length.?,
                    info.std_datas.face_area.?,
                    UiData.radius_ratio,
                    curvature_datas,
                ) catch |err| {
                    std.debug.print("Error computing curvatures: {}\n", .{err});
                };
            }
            if (disabled) {
                imgui_utils.tooltip(
                    \\ Following data should be available:
                    \\ - std vertex_position
                    \\ - std vertex_normal
                    \\ - std edge_dihedral_angle
                    \\ - std edge_length
                    \\ - std face_area
                    \\ - selected curvature data (kmin, Kmin, kmax, Kmax)
                );
                c.ImGui_EndDisabled();
            }
        }
    }
}
