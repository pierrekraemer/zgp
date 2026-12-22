const SurfaceMeshDirectionField = @This();

const std = @import("std");
const assert = std.debug.assert;

const imgui_utils = @import("../ui/imgui.zig");
const zgp_log = std.log.scoped(.zgp);

const c = @import("c");

const AppContext = @import("../AppContext.zig");
const Module = @import("Module.zig");
const SurfaceMesh = @import("../models/surface/SurfaceMesh.zig");
const SurfaceMeshStore = @import("../models/SurfaceMeshStore.zig");

const vec = @import("../geometry/vec.zig");
const Vec3f = vec.Vec3f;

const direction_field = @import("../models/surface/direction_field.zig");
const intrinsic_triangulation = @import("../models/surface/intrinsic_triangulation.zig");
const gradient = @import("../models/surface/gradient.zig");
const filtering = @import("../models/surface/filtering.zig");

const DirectionFieldData = struct {
    app_ctx: *AppContext,
    surface_mesh: *SurfaceMesh,

    vertex_scalar_field: ?SurfaceMesh.VertexData(f32) = null,
    vertex_direction_field: ?SurfaceMesh.VertexData(Vec3f) = null,

    anchor_vertex_set: ?*SurfaceMesh.VertexSet = null,
    vertex_angle_field: ?SurfaceMesh.VertexData(f32) = null,
    operator: direction_field.SmoothDirectionFieldContext.Operator = .laplacian,
    auto_update: bool = false,

    sdf_ctx: ?direction_field.SmoothDirectionFieldContext = null,
    // maybe there will be other direction field computation contexts in the future

    it_ctx: ?intrinsic_triangulation.ITContext = null,

    fn initSmoothDirectionFieldContext(
        dfd: *DirectionFieldData,
        edge_length: SurfaceMesh.EdgeData(f32),
        corner_angle: SurfaceMesh.CornerData(f32),
    ) !void {
        assert(dfd.sdf_ctx == null);
        assert(dfd.it_ctx == null);

        dfd.it_ctx = try .init(
            dfd.app_ctx.allocator,
            dfd.app_ctx.rng.random(),
            dfd.surface_mesh,
            edge_length,
            corner_angle,
        );
        errdefer {
            dfd.it_ctx.?.deinit();
            dfd.it_ctx = null;
        }
        try dfd.it_ctx.?.flipToDelaunay();
        dfd.sdf_ctx = try .init(
            dfd.app_ctx.allocator,
            &dfd.it_ctx.?,
            dfd.operator,
        );
        _ = dfd.syncAnchorsFromVertexSet();
    }

    fn syncAnchorsFromVertexSet(dfd: *DirectionFieldData) bool {
        const sdf_ctx = &(dfd.sdf_ctx orelse return false);
        if (dfd.surface_mesh.nbCells(.vertex) != sdf_ctx.nb_vertices) return false;

        const vertex_set = dfd.anchor_vertex_set orelse {
            if (sdf_ctx.anchors.items.len == 0) return false;
            sdf_ctx.clearAnchors();
            return true;
        };

        var changed = false;

        // Remove anchors that are no longer in the VertexSet.
        var i: usize = 0;
        while (i < sdf_ctx.anchors.items.len) {
            const v = sdf_ctx.anchors.items[i].vertex;
            if (!vertex_set.contains(v)) {
                sdf_ctx.removeAnchor(v);
                changed = true;
            } else {
                i += 1;
            }
        }

        // Add newly selected vertices from the VertexSet while preserving existing anchor angles.
        for (vertex_set.cells.items) |v| {
            if (!sdf_ctx.hasAnchor(v)) {
                sdf_ctx.setAnchor(v, 0.0) catch |err| {
                    zgp_log.err("Failed to set anchor on vertex {d}: {}", .{ v.index, err });
                    continue;
                };
                changed = true;
            }
        }

        return changed;
    }

    fn deinit(dfd: *DirectionFieldData) void {
        if (dfd.sdf_ctx) |*sdf_ctx| {
            sdf_ctx.deinit();
            dfd.sdf_ctx = null;
        }
        if (dfd.it_ctx) |*it_ctx| {
            it_ctx.deinit();
            dfd.it_ctx = null;
        }
    }

    fn solveAndOptionalConvert(
        dfd: *DirectionFieldData,
        sm_store: *SurfaceMeshStore,
        vertex_tangent_basis: ?SurfaceMesh.VertexData([2]Vec3f),
        convert_if_ready: bool,
    ) void {
        const sdf_ctx = &(dfd.sdf_ctx orelse return);
        const angle_field = &(dfd.vertex_angle_field orelse return);

        sdf_ctx.solve(angle_field) catch |err| {
            zgp_log.err("Failed to solve smooth direction field: {}", .{err});
            return;
        };
        sm_store.surfaceMeshDataUpdated(dfd.surface_mesh, .vertex, f32, angle_field.*);

        if (convert_if_ready) {
            if (dfd.vertex_direction_field) |*vec_field| {
                if (vertex_tangent_basis) |basis| {
                    sdf_ctx.convertToVectorField(basis, angle_field.*, vec_field);
                    sm_store.surfaceMeshDataUpdated(dfd.surface_mesh, .vertex, Vec3f, vec_field.*);
                }
            }
        }

        dfd.app_ctx.view.requestRedraw();
    }
};

fn detectAndUpdateSingularFaces(
    sm_store: *SurfaceMeshStore,
    sm: *SurfaceMesh,
    face_normal: SurfaceMesh.FaceData(Vec3f),
    vector_field: SurfaceMesh.VertexData(Vec3f),
) void {
    const singular_faces = sm.getOrAddCellSet(.face, "singular_faces") catch |err| {
        zgp_log.err("Failed to get or add singular_faces FaceSet: {}", .{err});
        return;
    };
    direction_field.detectVectorFieldSingularFaces(sm, face_normal, vector_field, singular_faces) catch |err| {
        zgp_log.err("Failed to detect singular faces: {}", .{err});
        return;
    };
    sm_store.surfaceMeshCellSetUpdated(sm, .face, singular_faces);
    zgp_log.info("Detected {d} singular faces", .{singular_faces.cells.items.len});
}

app_ctx: *AppContext = undefined,
module: Module = .{
    .name = "Surface Mesh Direction Field",
    .supported_models = .{ .surface_mesh = true },
    .vtable = &.{
        .surfaceMeshCreated = surfaceMeshCreated,
        .surfaceMeshDestroyed = surfaceMeshDestroyed,
        .surfaceMeshConnectivityUpdated = surfaceMeshConnectivityUpdated,
        .surfaceMeshCellSetUpdated = surfaceMeshCellSetUpdated,
        .rightPanel = rightPanel,
    },
},
surface_meshes_data: std.AutoHashMapUnmanaged(*SurfaceMesh, *DirectionFieldData) = .empty,

/// Modules are default-constructed in AppContext init function, and then initialized in AppContext wireUp function.
pub fn init(smdf: *SurfaceMeshDirectionField, app_ctx: *AppContext) !void {
    smdf.app_ctx = app_ctx;
    try app_ctx.surface_mesh_store.addListener(&smdf.module);
}

pub fn deinit(smdf: *SurfaceMeshDirectionField) void {
    var it = smdf.surface_meshes_data.valueIterator();
    while (it.next()) |dfd_ptr| {
        const dfd = dfd_ptr.*;
        dfd.deinit();
        smdf.app_ctx.allocator.destroy(dfd);
    }
    smdf.surface_meshes_data.deinit(smdf.app_ctx.allocator);
    smdf.app_ctx.surface_mesh_store.removeListener(&smdf.module);
}

/// Part of the Module interface.
/// Create and store a DirectionFieldData for the created SurfaceMesh.
pub fn surfaceMeshCreated(m: *Module, surface_mesh: *SurfaceMesh) void {
    const smdf: *SurfaceMeshDirectionField = @alignCast(@fieldParentPtr("module", m));
    const dfd = smdf.app_ctx.allocator.create(DirectionFieldData) catch |err| {
        zgp_log.err("Failed to allocate DirectionFieldData for new SurfaceMesh: {}", .{err});
        return;
    };
    dfd.* = .{
        .app_ctx = smdf.app_ctx,
        .surface_mesh = surface_mesh,
    };
    smdf.surface_meshes_data.put(smdf.app_ctx.allocator, surface_mesh, dfd) catch |err| {
        smdf.app_ctx.allocator.destroy(dfd);
        zgp_log.err("Failed to store DirectionFieldData for new SurfaceMesh: {}", .{err});
        return;
    };
}

/// Part of the Module interface.
/// Remove the DirectionFieldData associated to the destroyed SurfaceMesh.
pub fn surfaceMeshDestroyed(m: *Module, surface_mesh: *SurfaceMesh) void {
    const smdf: *SurfaceMeshDirectionField = @alignCast(@fieldParentPtr("module", m));
    if (smdf.surface_meshes_data.fetchRemove(surface_mesh)) |kv| {
        kv.value.deinit();
        smdf.app_ctx.allocator.destroy(kv.value);
    }
}

/// Part of the Module interface.
/// Deinitialize cached solver state when SurfaceMesh topology changes.
pub fn surfaceMeshConnectivityUpdated(m: *Module, surface_mesh: *SurfaceMesh) void {
    const smdf: *SurfaceMeshDirectionField = @alignCast(@fieldParentPtr("module", m));
    if (smdf.surface_meshes_data.get(surface_mesh)) |dfd| {
        dfd.deinit();
    }
}

/// Part of the Module interface.
/// Synchronize solver anchors when the selected anchor VertexSet is modified.
pub fn surfaceMeshCellSetUpdated(
    m: *Module,
    surface_mesh: *SurfaceMesh,
    cell_type: SurfaceMesh.CellType,
    cell_set_gen: *const SurfaceMesh.CellSetGen,
) void {
    if (cell_type != .vertex) return;
    const smdf: *SurfaceMeshDirectionField = @alignCast(@fieldParentPtr("module", m));
    const dfd = smdf.surface_meshes_data.get(surface_mesh) orelse return;
    if (dfd.sdf_ctx == null) return;
    const anchor_set = dfd.anchor_vertex_set orelse return;
    if (anchor_set.gen() != cell_set_gen) return;

    const changed = dfd.syncAnchorsFromVertexSet();
    if (changed and dfd.auto_update) {
        const sm_store = &smdf.app_ctx.surface_mesh_store;
        const info = sm_store.surfaceMeshInfo(surface_mesh);
        dfd.solveAndOptionalConvert(sm_store, info.std_datas.vertex_tangent_basis, true);
    }
}

/// Part of the Module interface.
/// Show a UI panel to compute a vertex direction field on the selected SurfaceMesh.
pub fn rightPanel(m: *Module) void {
    const smdf: *SurfaceMeshDirectionField = @alignCast(@fieldParentPtr("module", m));
    const sm_store = &smdf.app_ctx.surface_mesh_store;

    assert(smdf.app_ctx.selected_model.modelType() == .surface_mesh);
    const sm = smdf.app_ctx.selected_model.surface_mesh;
    const dfd = smdf.surface_meshes_data.get(sm).?;
    const info = sm_store.surfaceMeshInfo(sm);

    const style = c.ImGui_GetStyle();

    c.ImGui_PushItemWidth(c.ImGui_GetWindowWidth() - style.*.ItemSpacing.x * 2);
    defer c.ImGui_PopItemWidth();

    c.ImGui_SeparatorText("As gradient of vertex scalar field");

    c.ImGui_Text("Scalar field");
    c.ImGui_PushID("ScalarFieldComboBox");
    switch (imgui_utils.surfaceMeshCellDataComboBox(sm, .vertex, f32, dfd.vertex_scalar_field)) {
        .unchanged => {},
        .cleared => dfd.vertex_scalar_field = null,
        .changed => |data| dfd.vertex_scalar_field = data,
    }
    c.ImGui_PopID();

    c.ImGui_Text("Direction field");
    c.ImGui_PushID("DirectionFieldComboBox");
    switch (imgui_utils.surfaceMeshCellDataComboBox(sm, .vertex, Vec3f, dfd.vertex_direction_field)) {
        .unchanged => {},
        .cleared => dfd.vertex_direction_field = null,
        .changed => |data| dfd.vertex_direction_field = data,
    }
    c.ImGui_PopID();

    if (c.ImGui_ButtonEx(c.ICON_FA_DATABASE ++ " Create direction field data", c.ImVec2{ .x = c.ImGui_GetContentRegionAvail().x, .y = 0.0 })) {
        if (dfd.vertex_direction_field == null) {
            const maybe_data = sm.addData(.vertex, Vec3f, "direction_field");
            if (maybe_data) |data| {
                dfd.vertex_direction_field = data;
            } else |err| {
                zgp_log.err("Error adding direction field data: {}", .{err});
            }
        }
    }

    const gradient_disabled =
        dfd.vertex_scalar_field == null or
        dfd.vertex_direction_field == null or
        info.std_datas.vertex_position == null or
        info.std_datas.face_area == null or
        info.std_datas.face_normal == null;
    if (gradient_disabled) {
        c.ImGui_BeginDisabled(true);
    }
    if (c.ImGui_ButtonEx("Compute vertex gradient", c.ImVec2{ .x = c.ImGui_GetContentRegionAvail().x, .y = 0.0 })) blk: {
        var face_gradient = sm.addData(.face, Vec3f, "face_gradient") catch |err| {
            zgp_log.err("Error adding face gradient data: {}", .{err});
            break :blk;
        };
        defer sm.removeData(face_gradient);
        gradient.computeVertexScalarFieldFaceGradients(
            sm,
            info.std_datas.vertex_position.?,
            info.std_datas.face_area.?,
            info.std_datas.face_normal.?,
            f32,
            dfd.vertex_scalar_field.?,
            &face_gradient,
        ) catch |err| {
            zgp_log.err("Error computing face gradient of vertex scalar field: {}", .{err});
            break :blk;
        };
        filtering.computeFaceDataVertexAverages(
            sm,
            Vec3f,
            face_gradient,
            &dfd.vertex_direction_field.?,
        ) catch |err| {
            zgp_log.err("Error computing vertex average of incident face gradients: {}", .{err});
            break :blk;
        };
        sm_store.surfaceMeshDataUpdated(sm, .vertex, Vec3f, dfd.vertex_direction_field.?);
        smdf.app_ctx.view.requestRedraw();
    }
    if (gradient_disabled) {
        imgui_utils.tooltip(
            \\ Following data should be available:
            \\ - selected vertex scalar field
            \\ - selected vertex direction field
            \\ - vertex position
            \\ - face area
            \\ - face normal
        );
        c.ImGui_EndDisabled();
    }

    c.ImGui_SeparatorText("Smooth direction field");

    // Step 1: Anchor VertexSet & Initialize / Deinitialize context
    c.ImGui_Text("Anchor vertex set:");
    c.ImGui_PushID("AnchorVertexSetComboBox");
    switch (imgui_utils.surfaceMeshCellSetComboBox(sm, .vertex, dfd.anchor_vertex_set)) {
        .unchanged => {},
        .cleared => {
            dfd.anchor_vertex_set = null;
            if (dfd.syncAnchorsFromVertexSet() and dfd.auto_update) {
                dfd.solveAndOptionalConvert(sm_store, info.std_datas.vertex_tangent_basis, true);
            }
        },
        .changed => |cell_set| {
            dfd.anchor_vertex_set = cell_set;
            if (dfd.syncAnchorsFromVertexSet() and dfd.auto_update) {
                dfd.solveAndOptionalConvert(sm_store, info.std_datas.vertex_tangent_basis, true);
            }
        },
    }
    c.ImGui_PopID();

    {
        const op_disabled = dfd.sdf_ctx != null;
        if (op_disabled) {
            c.ImGui_BeginDisabled(true);
        }
        c.ImGui_Text("Operator:");
        if (c.ImGui_RadioButton("Laplacian", dfd.operator == .laplacian)) {
            dfd.operator = .laplacian;
        }
        c.ImGui_SameLine();
        if (c.ImGui_RadioButton("Bi-Laplacian", dfd.operator == .bilaplacian)) {
            dfd.operator = .bilaplacian;
        }
        if (op_disabled) {
            imgui_utils.tooltip("Deinitialize context to change operator.");
            c.ImGui_EndDisabled();
        }
    }

    {
        const init_disabled =
            dfd.sdf_ctx != null or
            info.std_datas.edge_length == null or
            info.std_datas.corner_angle == null;
        if (init_disabled) {
            c.ImGui_BeginDisabled(true);
        }
        if (c.ImGui_ButtonEx(
            if (dfd.sdf_ctx != null) "Context initialized" else "Initialize context",
            c.ImVec2{ .x = c.ImGui_GetContentRegionAvail().x, .y = 0.0 },
        )) {
            const t = std.Io.Timestamp.now(smdf.app_ctx.io, .real);
            dfd.initSmoothDirectionFieldContext(
                info.std_datas.edge_length.?,
                info.std_datas.corner_angle.?,
            ) catch |err| {
                zgp_log.err("Failed to initialize SmoothDirectionFieldContext: {}", .{err});
            };
            if (dfd.sdf_ctx != null) {
                const elapsed: f64 = @floatFromInt(std.Io.Timestamp.untilNow(t, smdf.app_ctx.io, .real).nanoseconds);
                zgp_log.info("SmoothDirectionFieldContext ({s}) initialized in : {d:.3}ms", .{ @tagName(dfd.operator), elapsed / std.time.ns_per_ms });
            }
        }
        if (init_disabled) {
            if (dfd.sdf_ctx != null) {
                imgui_utils.tooltip("SmoothDirectionFieldContext is already initialized.");
            } else {
                imgui_utils.tooltip(
                    \\ Following data should be available:
                    \\ - std edge_length
                    \\ - std corner_angle
                );
            }
            c.ImGui_EndDisabled();
        }
    }

    {
        const deinit_disabled = dfd.sdf_ctx == null;
        if (deinit_disabled) {
            c.ImGui_BeginDisabled(true);
        }
        if (c.ImGui_ButtonEx("Deinitialize context", c.ImVec2{ .x = c.ImGui_GetContentRegionAvail().x, .y = 0.0 })) {
            dfd.deinit();
        }
        if (deinit_disabled) {
            c.ImGui_EndDisabled();
        }
    }

    if (dfd.sdf_ctx) |*sdf_ctx| {
        // Step 2: Anchor angles management (synced from selected VertexSet)
        c.ImGui_Separator();
        _ = c.ImGui_Checkbox("Auto-update on anchor change", &dfd.auto_update);

        var anchors_changed = false;

        if (sdf_ctx.anchors.items.len > 0) {
            var count_buf: [48]u8 = undefined;
            const count_str = std.fmt.bufPrintSentinel(&count_buf, "Active anchors: {d}", .{sdf_ctx.anchors.items.len}, 0) catch "Active anchors";
            c.ImGui_TextUnformatted(count_str.ptr);

            for (sdf_ctx.anchors.items) |anchor| {
                var id_buf: [32]u8 = undefined;
                const id_str = std.fmt.bufPrintSentinel(&id_buf, "anchor_{d}", .{anchor.vertex.index}, 0) catch "anchor";
                c.ImGui_PushID(id_str.ptr);
                defer c.ImGui_PopID();

                var label_buf: [24]u8 = undefined;
                const label_str = std.fmt.bufPrintSentinel(&label_buf, "v{d}", .{anchor.vertex.index}, 0) catch "v";
                c.ImGui_TextUnformatted(label_str.ptr);
                c.ImGui_SameLine();

                const slider_width = @max(40.0, c.ImGui_GetContentRegionAvail().x);
                c.ImGui_PushItemWidth(slider_width);
                var angle_f32: f32 = @floatCast(anchor.angle);
                if (c.ImGui_SliderFloatEx("##angle", &angle_f32, 0.0, std.math.tau, "%.3f rad", c.ImGuiSliderFlags_AlwaysClamp)) {
                    sdf_ctx.setAnchor(anchor.vertex, @floatCast(angle_f32)) catch |err| {
                        zgp_log.err("Failed to update anchor on vertex {d}: {}", .{ anchor.vertex.index, err });
                    };
                    anchors_changed = true;
                }
                c.ImGui_PopItemWidth();
            }
        }

        if (anchors_changed and dfd.auto_update) {
            dfd.solveAndOptionalConvert(sm_store, info.std_datas.vertex_tangent_basis, true);
        }

        // Step 3: Compute smooth direction field
        c.ImGui_Separator();
        c.ImGui_Text("Angle field");
        c.ImGui_PushID("AngleFieldComboBox");
        switch (imgui_utils.surfaceMeshCellDataComboBox(sm, .vertex, f32, dfd.vertex_angle_field)) {
            .unchanged => {},
            .cleared => dfd.vertex_angle_field = null,
            .changed => |data| dfd.vertex_angle_field = data,
        }
        c.ImGui_PopID();

        if (c.ImGui_ButtonEx(c.ICON_FA_DATABASE ++ " Create angle field data", c.ImVec2{ .x = c.ImGui_GetContentRegionAvail().x, .y = 0.0 })) {
            if (dfd.vertex_angle_field == null) {
                const maybe_data = sm.addData(.vertex, f32, "direction_field_angle");
                if (maybe_data) |data| {
                    dfd.vertex_angle_field = data;
                } else |err| {
                    zgp_log.err("Error adding angle field data: {}", .{err});
                }
            }
        }

        {
            const solve_disabled =
                sdf_ctx.anchors.items.len == 0 or
                dfd.vertex_angle_field == null;
            if (solve_disabled) {
                c.ImGui_BeginDisabled(true);
            }
            if (c.ImGui_ButtonEx("Compute smooth direction field", c.ImVec2{ .x = c.ImGui_GetContentRegionAvail().x, .y = 0.0 })) {
                const t = std.Io.Timestamp.now(smdf.app_ctx.io, .real);
                dfd.solveAndOptionalConvert(sm_store, info.std_datas.vertex_tangent_basis, false);
                const elapsed: f64 = @floatFromInt(std.Io.Timestamp.untilNow(t, smdf.app_ctx.io, .real).nanoseconds);
                zgp_log.info("Smooth direction field computed in : {d:.3}ms", .{elapsed / std.time.ns_per_ms});
            }
            if (solve_disabled) {
                imgui_utils.tooltip(
                    \\ Requires:
                    \\ - at least 1 active anchor
                    \\ - selected vertex angle field
                );
                c.ImGui_EndDisabled();
            }
        }

        // Step 4: Convert to 3D vector field
        c.ImGui_Separator();
        c.ImGui_Text("3D vector field");
        c.ImGui_PushID("SmoothVectorFieldComboBox");
        switch (imgui_utils.surfaceMeshCellDataComboBox(sm, .vertex, Vec3f, dfd.vertex_direction_field)) {
            .unchanged => {},
            .cleared => dfd.vertex_direction_field = null,
            .changed => |data| dfd.vertex_direction_field = data,
        }
        c.ImGui_PopID();

        if (c.ImGui_ButtonEx(c.ICON_FA_DATABASE ++ " Create 3D vector field data", c.ImVec2{ .x = c.ImGui_GetContentRegionAvail().x, .y = 0.0 })) {
            if (dfd.vertex_direction_field == null) {
                const maybe_data = sm.addData(.vertex, Vec3f, "direction_field");
                if (maybe_data) |data| {
                    dfd.vertex_direction_field = data;
                } else |err| {
                    zgp_log.err("Error adding 3D vector field data: {}", .{err});
                }
            }
        }

        {
            const convert_disabled =
                dfd.vertex_angle_field == null or
                dfd.vertex_direction_field == null or
                info.std_datas.vertex_tangent_basis == null;
            if (convert_disabled) {
                c.ImGui_BeginDisabled(true);
            }
            if (c.ImGui_ButtonEx("Convert to 3D vector field", c.ImVec2{ .x = c.ImGui_GetContentRegionAvail().x, .y = 0.0 })) {
                sdf_ctx.convertToVectorField(
                    info.std_datas.vertex_tangent_basis.?,
                    dfd.vertex_angle_field.?,
                    &dfd.vertex_direction_field.?,
                );
                sm_store.surfaceMeshDataUpdated(sm, .vertex, Vec3f, dfd.vertex_direction_field.?);
                smdf.app_ctx.view.requestRedraw();
            }
            if (convert_disabled) {
                imgui_utils.tooltip(
                    \\ Following data should be available:
                    \\ - selected vertex angle field
                    \\ - selected 3D vector field
                    \\ - std vertex_tangent_basis
                );
                c.ImGui_EndDisabled();
            }
        }
    }

    c.ImGui_SeparatorText("Singularities");

    c.ImGui_Text("Direction field");
    c.ImGui_PushID("SingularitiesDirectionFieldComboBox");
    switch (imgui_utils.surfaceMeshCellDataComboBox(sm, .vertex, Vec3f, dfd.vertex_direction_field)) {
        .unchanged => {},
        .cleared => dfd.vertex_direction_field = null,
        .changed => |data| dfd.vertex_direction_field = data,
    }
    c.ImGui_PopID();

    {
        const detect_disabled =
            dfd.vertex_direction_field == null or
            info.std_datas.face_normal == null;
        if (detect_disabled) {
            c.ImGui_BeginDisabled(true);
        }
        if (c.ImGui_ButtonEx("Detect singular faces", c.ImVec2{ .x = c.ImGui_GetContentRegionAvail().x, .y = 0.0 })) {
            detectAndUpdateSingularFaces(sm_store, sm, info.std_datas.face_normal.?, dfd.vertex_direction_field.?);
            smdf.app_ctx.view.requestRedraw();
        }
        if (detect_disabled) {
            imgui_utils.tooltip(
                \\ Following data should be available:
                \\ - selected vertex direction field
                \\ - face normal
            );
            c.ImGui_EndDisabled();
        }
    }
}
