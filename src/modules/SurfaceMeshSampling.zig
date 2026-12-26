const SurfaceMeshSampling = @This();

const std = @import("std");
const assert = std.debug.assert;
const builtin = @import("builtin");

const imgui_utils = @import("../ui/imgui.zig");
const zgp_log = std.log.scoped(.zgp);

const c = @import("c");

const AppContext = @import("../AppContext.zig");
const Module = @import("Module.zig");
const SurfaceMesh = @import("../models/surface/SurfaceMesh.zig");
const SurfacePoint = @import("../models/surface/SurfacePoint.zig");
const PointCloud = @import("../models/point/PointCloud.zig");

const Data = @import("../utils/data.zig").Data;
const DataGen = @import("../utils/data.zig").DataGen;

const vec = @import("../geometry/vec.zig");
const Vec3f = vec.Vec3f;
const bvh = @import("../geometry/bvh.zig");

const sampling = @import("../models/surface/sampling.zig");

const SamplingData = struct {
    app_ctx: *AppContext,
    surface_mesh: *SurfaceMesh,

    samples: *PointCloud = undefined,
    sample_position: PointCloud.PointData(Vec3f) = undefined,
    sample_surface_point: PointCloud.PointData(SurfacePoint) = undefined,
    avoidance_data: ?SurfaceMesh.VertexData(f32) = null,
    initialized: bool = false,

    fn init(sd: *SamplingData, pointcloud_name: []const u8) !void {
        if (!sd.initialized) {
            // create samples PointCloud & data
            sd.samples = try sd.app_ctx.point_cloud_store.createPointCloud(pointcloud_name);
            const info = sd.app_ctx.point_cloud_store.pointCloudInfo(sd.samples);
            sd.sample_position = info.std_datas.position.?;
            sd.sample_surface_point = try sd.samples.addData(SurfacePoint, "surface_point");
            sd.initialized = true;
        } else {
            sd.samples.clearRetainingCapacity();
        }

        sd.app_ctx.point_cloud_store.pointCloudConnectivityUpdated(sd.samples);
        sd.app_ctx.point_cloud_store.pointCloudDataUpdated(sd.samples, Vec3f, sd.sample_position);
    }

    // this function is called after having being notified of the PointCloud destruction
    // (so we have to forget everything about it)
    fn deinit(sd: *SamplingData) void {
        sd.samples = undefined;
        sd.sample_position = undefined;
        sd.sample_surface_point = undefined;
        sd.initialized = false;
    }

    fn pushDataToPointCloud(
        sd: *SamplingData,
        comptime T: type,
        comptime cell_type: SurfaceMesh.CellType,
        src_data: SurfaceMesh.CellData(cell_type, T),
    ) !void {
        assert(sd.initialized);

        const Task = struct {
            const Task = @This();

            surface_point: PointCloud.PointData(SurfacePoint),
            src_data: SurfaceMesh.CellData(cell_type, T),
            dst_data: PointCloud.PointData(T),

            pub fn run(t: *const Task, point: PointCloud.Point) void {
                t.dst_data.valuePtr(point).* = t.surface_point.value(point).readData(T, cell_type, t.src_data);
            }
        };

        const dst_data, _ = try sd.samples.getOrAddData(T, src_data.name());

        const pctr: PointCloud.ParallelPointTaskRunner = try .init(sd.samples);
        try pctr.run(Task{
            .surface_point = sd.sample_surface_point,
            .src_data = src_data,
            .dst_data = dst_data,
        });

        sd.app_ctx.point_cloud_store.pointCloudDataUpdated(sd.samples, T, dst_data);
        sd.app_ctx.view.requestRedraw();
    }
};

app_ctx: *AppContext = undefined,
module: Module = .{
    .name = "Surface Mesh Sampling",
    .supported_models = .{ .surface_mesh = true },
    .vtable = &.{
        .surfaceMeshCreated = surfaceMeshCreated,
        .surfaceMeshDestroyed = surfaceMeshDestroyed,
        .pointCloudDestroyed = pointCloudDestroyed,
        .rightPanel = rightPanel,
    },
},
surface_meshes_data: std.AutoHashMapUnmanaged(*SurfaceMesh, *SamplingData) = .empty,

/// Modules are default-constructed in AppContext init function, and then initialized in AppContext wireUp function.
pub fn init(sms: *SurfaceMeshSampling, app_ctx: *AppContext) !void {
    sms.app_ctx = app_ctx;
    try app_ctx.point_cloud_store.addListener(&sms.module);
    try app_ctx.surface_mesh_store.addListener(&sms.module);
}

pub fn deinit(sms: *SurfaceMeshSampling) void {
    var it = sms.surface_meshes_data.valueIterator();
    while (it.next()) |sd_ptr| {
        sms.app_ctx.allocator.destroy(sd_ptr.*);
    }
    sms.surface_meshes_data.deinit(sms.app_ctx.allocator);
    sms.app_ctx.point_cloud_store.removeListener(&sms.module);
    sms.app_ctx.surface_mesh_store.removeListener(&sms.module);
}

/// Part of the Module interface.
/// Create and store a SamplingData for the created SurfaceMesh.
pub fn surfaceMeshCreated(m: *Module, surface_mesh: *SurfaceMesh) void {
    const sms: *SurfaceMeshSampling = @alignCast(@fieldParentPtr("module", m));
    const sd = sms.app_ctx.allocator.create(SamplingData) catch |err| {
        zgp_log.err("Failed to allocate SamplingData for new SurfaceMesh: {}", .{err});
        return;
    };
    sd.* = .{
        .app_ctx = sms.app_ctx,
        .surface_mesh = surface_mesh,
    };
    sms.surface_meshes_data.put(sms.app_ctx.allocator, surface_mesh, sd) catch |err| {
        sms.app_ctx.allocator.destroy(sd);
        zgp_log.err("Failed to store SamplingData for new SurfaceMesh: {}", .{err});
        return;
    };
}

/// Part of the Module interface.
/// Remove the SamplingData associated to the destroyed SurfaceMesh
/// and remove the associated SurfacePoint data from the PointCloud (if it exists).
pub fn surfaceMeshDestroyed(m: *Module, surface_mesh: *SurfaceMesh) void {
    const sms: *SurfaceMeshSampling = @alignCast(@fieldParentPtr("module", m));
    const kv = sms.surface_meshes_data.fetchRemove(surface_mesh) orelse return;
    const sd = kv.value;
    if (sd.initialized) {
        // the SurfacePoint data of the samples PointCloud is no longer valid after the SurfaceMesh is destroyed
        // (but there is no reason to destroy the PointCloud itself)
        sd.samples.removeData(sd.sample_surface_point);
    }
    sms.app_ctx.allocator.destroy(sd);
}

/// Part of the Module interface.
/// Deinit the SamplingData associated to the destroyed PointCloud.
pub fn pointCloudDestroyed(m: *Module, point_cloud: *PointCloud) void {
    const sms: *SurfaceMeshSampling = @alignCast(@fieldParentPtr("module", m));
    var it = sms.surface_meshes_data.valueIterator();
    while (it.next()) |sd_ptr| {
        const sd = sd_ptr.*;
        if (sd.samples == point_cloud) {
            sd.deinit();
            break;
        }
    }
}

fn uniformSampling(
    sms: *SurfaceMeshSampling,
    sm: *SurfaceMesh,
    vertex_position: SurfaceMesh.VertexData(Vec3f),
    face_area: SurfaceMesh.FaceData(f32),
    nb_points: usize,
    pointcloud_name: []const u8,
) !void {
    const sd = sms.surface_meshes_data.get(sm).?;
    try sd.init(pointcloud_name);

    const t = std.Io.Timestamp.now(sms.app_ctx.io, .real);
    try sampling.uniformlySamplePointsOnSurface(
        sms.app_ctx.rng.random(),
        sm,
        vertex_position,
        face_area,
        sd.samples,
        &sd.sample_position,
        &sd.sample_surface_point,
        nb_points,
    );
    const elapsed: f64 = @floatFromInt(std.Io.Timestamp.untilNow(t, sms.app_ctx.io, .real).nanoseconds);
    zgp_log.info("Uniform sampling computed in : {d:.3}ms", .{elapsed / std.time.ns_per_ms});

    sms.app_ctx.point_cloud_store.pointCloudConnectivityUpdated(sd.samples);
    sms.app_ctx.point_cloud_store.pointCloudDataUpdated(sd.samples, Vec3f, sd.sample_position);

    sms.app_ctx.view.requestRedraw();
}

fn poissonDiskSampling(
    sms: *SurfaceMeshSampling,
    sm: *SurfaceMesh,
    sm_bvh: *bvh.TrianglesBVH,
    vertex_position: SurfaceMesh.VertexData(Vec3f),
    face_normal: SurfaceMesh.FaceData(Vec3f),
    poisson_radius: f32,
    avoidance_bias: ?sampling.AvoidanceBiasConfig,
    pointcloud_name: []const u8,
) !void {
    const sd = sms.surface_meshes_data.get(sm).?;
    try sd.init(pointcloud_name);

    const t = std.Io.Timestamp.now(sms.app_ctx.io, .real);
    if (avoidance_bias) |bias_config| {
        try sampling.biasedPoissonDiskSamplePointsOnSurface(
            sms.app_ctx.allocator,
            sms.app_ctx.rng.random(),
            sm,
            sm_bvh,
            vertex_position,
            face_normal,
            sd.samples,
            &sd.sample_position,
            &sd.sample_surface_point,
            poisson_radius,
            bias_config,
        );
    } else {
        try sampling.poissonDiskSamplePointsOnSurface(
            sms.app_ctx.allocator,
            sms.app_ctx.rng.random(),
            sm,
            sm_bvh,
            vertex_position,
            face_normal,
            sd.samples,
            &sd.sample_position,
            &sd.sample_surface_point,
            poisson_radius,
        );
    }
    const elapsed: f64 = @floatFromInt(std.Io.Timestamp.untilNow(t, sms.app_ctx.io, .real).nanoseconds);
    zgp_log.info("Poisson disk sampling computed in : {d:.3}ms", .{elapsed / std.time.ns_per_ms});

    sms.app_ctx.point_cloud_store.pointCloudConnectivityUpdated(sd.samples);
    sms.app_ctx.point_cloud_store.pointCloudDataUpdated(sd.samples, Vec3f, sd.sample_position);

    sms.app_ctx.view.requestRedraw();
}

/// Part of the Module interface.
/// Show a UI panel to control the sampling of the selected SurfaceMesh.
pub fn rightPanel(m: *Module) void {
    const sms: *SurfaceMeshSampling = @alignCast(@fieldParentPtr("module", m));
    const sm_store = &sms.app_ctx.surface_mesh_store;

    assert(sms.app_ctx.selected_model.modelType() == .surface_mesh);
    const sm = sms.app_ctx.selected_model.surface_mesh;

    const DataTypes = union(enum) { u32: u32, f32: f32, Vec3f: Vec3f };
    const DataTypesTag = std.meta.Tag(DataTypes);
    const data_types_info = @typeInfo(DataTypesTag).@"enum";
    const UiData = struct {
        var nb_points: usize = 1000;
        var poisson_radius: f32 = 0.02;
        var avoidance_transform: sampling.AvoidanceTransform = .identity;
        var num_buckets: c_int = 6;
        var max_valid_candidates: c_int = 5;
        var use_hard_reject: bool = false;
        var hard_reject_threshold: f32 = 0.8;
        var pointcloud_name_buf: [32]u8 = @splat(0);
        var selected_surface_mesh_cell_type: SurfaceMesh.CellType = .vertex;
        var selected_data_type: DataTypesTag = .Vec3f;
        var selected_data_gen: ?*DataGen = null;
    };

    const style = c.ImGui_GetStyle();

    c.ImGui_PushItemWidth(c.ImGui_GetWindowWidth() - style.*.ItemSpacing.x * 2);
    defer c.ImGui_PopItemWidth();

    const info = sm_store.surfaceMeshInfo(sm);
    const sd = sms.surface_meshes_data.get(sm).?;

    if (!sd.initialized) {
        c.ImGui_Text("Samples PointCloud name:");
        _ = c.ImGui_InputText("##Name", &UiData.pointcloud_name_buf, UiData.pointcloud_name_buf.len, c.ImGuiInputTextFlags_CharsNoBlank);
    } else {
        c.ImGui_TextDisabled("Samples PointCloud: ");
        c.ImGui_SameLine();
        c.ImGui_Text(sms.app_ctx.point_cloud_store.pointCloudName(sd.samples).?);
        c.ImGui_Separator();
    }
    const pointcloud_name = if (!sd.initialized) std.mem.sliceTo(&UiData.pointcloud_name_buf, 0) else "_"; // only used when not initialized

    {
        c.ImGui_SeparatorText("Uniform sampling");
        c.ImGui_Text("Number of points");
        c.ImGui_PushID("Number of points");
        _ = c.ImGui_InputInt("", @ptrCast(&UiData.nb_points));
        c.ImGui_PopID();
        const disabled =
            info.std_datas.vertex_position == null or
            info.std_datas.face_area == null or
            pointcloud_name.len == 0;
        if (disabled) {
            c.ImGui_BeginDisabled(true);
        }
        if (c.ImGui_ButtonEx("Uniform sampling", c.ImVec2{ .x = c.ImGui_GetContentRegionAvail().x, .y = 0.0 })) {
            sms.uniformSampling(
                sm,
                info.std_datas.vertex_position.?,
                info.std_datas.face_area.?,
                UiData.nb_points,
                pointcloud_name,
            ) catch |err| {
                std.debug.print("Error during uniform sampling: {}\n", .{err});
            };
            UiData.pointcloud_name_buf = @splat(0);
        }
        if (disabled) {
            imgui_utils.tooltip(
                \\ Requires:
                \\ - an already sampled PointCloud or a name
                \\ Following data should be available:
                \\ - std vertex_position
                \\ - std face_area
            );
            c.ImGui_EndDisabled();
        }
    }

    {
        c.ImGui_SeparatorText("Poisson disk sampling");
        c.ImGui_Text("Minimum distance");
        c.ImGui_PushID("Minimum distance");
        _ = c.ImGui_InputFloat("", @ptrCast(&UiData.poisson_radius));
        c.ImGui_PopID();
        c.ImGui_Text("Avoidance data (optional):");
        c.ImGui_PushID("Avoidance data");
        switch (imgui_utils.surfaceMeshCellDataComboBox(sm, .vertex, f32, sd.avoidance_data)) {
            .unchanged => {},
            .cleared => sd.avoidance_data = null,
            .changed => |data| sd.avoidance_data = data,
        }
        c.ImGui_PopID();
        if (sd.avoidance_data != null) {
            c.ImGui_Text("Transform:");
            c.ImGui_PushID("AvoidanceTransform");
            if (c.ImGui_BeginCombo("", @tagName(UiData.avoidance_transform), 0)) {
                defer c.ImGui_EndCombo();
                const transform_enum = @typeInfo(sampling.AvoidanceTransform).@"enum";
                inline for (transform_enum.field_names, transform_enum.field_values) |field_name, field_value| {
                    const is_selected = @backingInt(UiData.avoidance_transform) == field_value;
                    if (c.ImGui_SelectableEx(field_name, is_selected, 0, c.ImVec2{ .x = 0, .y = 0 })) {
                        UiData.avoidance_transform = @fromBackingInt(@intCast(field_value));
                    }
                    if (is_selected) {
                        c.ImGui_SetItemDefaultFocus();
                    }
                }
            }
            c.ImGui_PopID();
            c.ImGui_Text("Buckets");
            c.ImGui_PushID("SamplingBiasBuckets");
            _ = c.ImGui_SliderIntEx("", &UiData.num_buckets, 1, 16, "%d", c.ImGuiSliderFlags_AlwaysClamp);
            c.ImGui_PopID();
            c.ImGui_Text("Max valid candidates");
            c.ImGui_PushID("SamplingBiasMaxValidCandidates");
            _ = c.ImGui_SliderIntEx("", &UiData.max_valid_candidates, 1, 20, "%d", c.ImGuiSliderFlags_AlwaysClamp);
            c.ImGui_PopID();
            _ = c.ImGui_Checkbox("Hard reject threshold", &UiData.use_hard_reject);
            if (UiData.use_hard_reject) {
                c.ImGui_PushID("SamplingBiasHardRejectThreshold");
                _ = c.ImGui_SliderFloatEx("", &UiData.hard_reject_threshold, 0.0, 1.0, "%.2f", c.ImGuiSliderFlags_AlwaysClamp);
                c.ImGui_PopID();
            }
        }
        const disabled =
            !info.bvh.initialized or
            info.std_datas.vertex_position == null or
            info.std_datas.face_normal == null or
            pointcloud_name.len == 0;
        if (disabled) {
            c.ImGui_BeginDisabled(true);
        }
        if (c.ImGui_ButtonEx("Poisson disk sampling", c.ImVec2{ .x = c.ImGui_GetContentRegionAvail().x, .y = 0.0 })) {
            const avoidance_bias: ?sampling.AvoidanceBiasConfig = if (sd.avoidance_data) |avoidance| .{
                .avoidance = avoidance,
                .transform = UiData.avoidance_transform,
                .vertex_area = info.std_datas.vertex_area,
                .num_buckets = @intCast(@max(UiData.num_buckets, 1)),
                .max_valid_candidates = @intCast(@max(UiData.max_valid_candidates, 1)),
                .hard_reject_threshold = if (UiData.use_hard_reject) UiData.hard_reject_threshold else null,
            } else null;
            sms.poissonDiskSampling(
                sm,
                &info.bvh,
                info.std_datas.vertex_position.?,
                info.std_datas.face_normal.?,
                UiData.poisson_radius,
                avoidance_bias,
                pointcloud_name,
            ) catch |err| {
                std.debug.print("Error during Poisson disk sampling: {}\n", .{err});
            };
            UiData.pointcloud_name_buf = @splat(0);
        }
        if (disabled) {
            imgui_utils.tooltip(
                \\ Requires:
                \\ - an already sampled PointCloud or a name
                \\ - BVH
                \\ Following data should be available:
                \\ - std vertex_position
                \\ - std face_normal
            );
            c.ImGui_EndDisabled();
        }
    }

    if (sd.initialized) {
        c.ImGui_SeparatorText("Samples post-processing");

        c.ImGui_SeparatorText("Push data SurfaceMesh -> PointCloud");
        {
            c.ImGui_Text("Cell type:");
            c.ImGui_PushID("cell type");
            if (c.ImGui_BeginCombo("", @tagName(UiData.selected_surface_mesh_cell_type), 0)) {
                defer c.ImGui_EndCombo();
                inline for ([_]SurfaceMesh.CellType{ .vertex, .edge, .face }) |cell_type| {
                    const is_selected = UiData.selected_surface_mesh_cell_type == cell_type;
                    if (c.ImGui_SelectableEx(@tagName(cell_type), is_selected, 0, c.ImVec2{ .x = 0, .y = 0 })) {
                        UiData.selected_surface_mesh_cell_type = cell_type;
                        UiData.selected_data_gen = null;
                    }
                    if (is_selected) {
                        c.ImGui_SetItemDefaultFocus();
                    }
                }
            }
            c.ImGui_PopID();
            c.ImGui_Text("Data type:");
            c.ImGui_PushID("data type");
            if (c.ImGui_BeginCombo("", @tagName(UiData.selected_data_type), 0)) {
                defer c.ImGui_EndCombo();
                inline for (data_types_info.field_names, data_types_info.field_values) |field_name, field_value| {
                    const is_selected = @backingInt(UiData.selected_data_type) == field_value;
                    if (c.ImGui_SelectableEx(field_name, is_selected, 0, c.ImVec2{ .x = 0, .y = 0 })) {
                        if (!is_selected) {
                            UiData.selected_data_type = @fromBackingInt(field_value);
                            UiData.selected_data_gen = null;
                        }
                    }
                    if (is_selected) {
                        c.ImGui_SetItemDefaultFocus();
                    }
                }
            }
            c.ImGui_PopID();
            c.ImGui_Text("Source data:");
            inline for ([_]SurfaceMesh.CellType{ .vertex, .edge, .face }) |cell_type| {
                if (UiData.selected_surface_mesh_cell_type == cell_type) {
                    inline for (data_types_info.field_names, data_types_info.field_values) |field_name, field_value| {
                        if (UiData.selected_data_type == @as(DataTypesTag, @fromBackingInt(field_value))) {
                            const T = @FieldType(DataTypes, field_name);
                            const selected_cell_data: ?SurfaceMesh.CellData(cell_type, T) = if (UiData.selected_data_gen) |data_gen| blk: {
                                const selected_data: *Data(T) = @fieldParentPtr("data_gen", data_gen);
                                break :blk .{ .data = selected_data };
                            } else null;
                            switch (imgui_utils.surfaceMeshCellDataComboBox(sm, cell_type, @FieldType(DataTypes, field_name), selected_cell_data)) {
                                .unchanged => {},
                                .cleared => UiData.selected_data_gen = null,
                                .changed => |data| UiData.selected_data_gen = &data.data.data_gen,
                            }
                            const disabled = selected_cell_data == null;
                            if (disabled) {
                                c.ImGui_BeginDisabled(true);
                            }
                            if (c.ImGui_ButtonEx(c.ICON_FA_DATABASE ++ " Push data", c.ImVec2{ .x = c.ImGui_GetContentRegionAvail().x, .y = 0.0 })) {
                                sd.pushDataToPointCloud(T, cell_type, selected_cell_data.?) catch |err| {
                                    std.debug.print("Error pushing data from SurfaceMesh to PointCloud: {}\n", .{err});
                                };
                            }
                            if (disabled) {
                                imgui_utils.tooltip(
                                    \\ Requires:
                                    \\ - an already sampled PointCloud
                                    \\ - a selected source data
                                );
                                c.ImGui_EndDisabled();
                            }
                        }
                    }
                }
            }
        }
    }
}
