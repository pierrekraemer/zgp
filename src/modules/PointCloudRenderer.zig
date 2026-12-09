const PointCloudRenderer = @This();

const std = @import("std");
const assert = std.debug.assert;
const gl = @import("gl");

const c = @import("c");

const imgui_utils = @import("../ui/imgui.zig");
const imgui_log = std.log.scoped(.imgui);

const AppContext = @import("../AppContext.zig");
const Module = @import("Module.zig");
const PointCloud = @import("../models/point/PointCloud.zig");
const PointCloudStdData = @import("../models/PointCloudStore.zig").PointCloudStdData;
const DataGen = @import("../utils/data.zig").DataGen;

const PointSphere = @import("../rendering/shaders/point_sphere/PointSphere.zig");
const PointSphereScalarPerVertex = @import("../rendering/shaders/point_sphere_scalar_per_vertex/PointSphereScalarPerVertex.zig");
const PointSphereRGBPerVertex = @import("../rendering/shaders/point_sphere_rgb_per_vertex/PointSphereRGBPerVertex.zig");
const PointSphereRadiusPerVertex = @import("../rendering/shaders/point_sphere_radius_per_vertex/PointSphereRadiusPerVertex.zig");
const PointSphereScalarRadiusPerVertex = @import("../rendering/shaders/point_sphere_scalar_radius_per_vertex/PointSphereScalarRadiusPerVertex.zig");
const PointSphereRGBRadiusPerVertex = @import("../rendering/shaders/point_sphere_rgb_radius_per_vertex/PointSphereRGBRadiusPerVertex.zig");
const VBO = @import("../rendering/VBO.zig");

const vec = @import("../geometry/vec.zig");
const Vec3f = vec.Vec3f;
const mat = @import("../geometry/mat.zig");
const Mat4f = mat.Mat4f;

const ColorDefinedOn = enum {
    global,
    point,
};
const ColorType = enum {
    scalar,
    rgb,
};
const ColorParameters = struct {
    defined_on: ColorDefinedOn,
    type: ColorType = .rgb,
    point_scalar_data: ?PointCloud.PointData(f32) = null, // data used if defined_on is point & type is scalar
    point_rgb_data: ?PointCloud.PointData(Vec3f) = null, // data used if defined_on is point & type is rgb
};

const RadiusDefinedOn = enum {
    global,
    point,
};
const RadiusParameters = struct {
    defined_on: RadiusDefinedOn,
    // no need to store radius data here, the one configured in PointCloudStdData is used if defined_on is point
};

const PointCloudRendererParameters = struct {
    point_sphere_shader_parameters: PointSphere.Parameters,
    point_sphere_radius_per_vertex_shader_parameters: PointSphereRadiusPerVertex.Parameters,
    point_sphere_scalar_per_vertex_shader_parameters: PointSphereScalarPerVertex.Parameters,
    point_sphere_rgb_per_vertex_shader_parameters: PointSphereRGBPerVertex.Parameters,
    point_sphere_scalar_radius_per_vertex_shader_parameters: PointSphereScalarRadiusPerVertex.Parameters,
    point_sphere_rgb_radius_per_vertex_shader_parameters: PointSphereRGBRadiusPerVertex.Parameters,

    draw_points: bool = true,
    draw_points_color: ColorParameters = .{
        .defined_on = .global,
    },
    draw_points_radius: RadiusParameters = .{
        .defined_on = .global,
    },

    pub fn init() PointCloudRendererParameters {
        return .{
            .point_sphere_shader_parameters = PointSphere.Parameters.init(),
            .point_sphere_radius_per_vertex_shader_parameters = PointSphereRadiusPerVertex.Parameters.init(),
            .point_sphere_scalar_per_vertex_shader_parameters = PointSphereScalarPerVertex.Parameters.init(),
            .point_sphere_rgb_per_vertex_shader_parameters = PointSphereRGBPerVertex.Parameters.init(),
            .point_sphere_scalar_radius_per_vertex_shader_parameters = PointSphereScalarRadiusPerVertex.Parameters.init(),
            .point_sphere_rgb_radius_per_vertex_shader_parameters = PointSphereRGBRadiusPerVertex.Parameters.init(),
        };
    }

    pub fn deinit(self: *PointCloudRendererParameters) void {
        self.point_sphere_shader_parameters.deinit();
        self.point_sphere_radius_per_vertex_shader_parameters.deinit();
        self.point_sphere_scalar_per_vertex_shader_parameters.deinit();
        self.point_sphere_rgb_per_vertex_shader_parameters.deinit();
        self.point_sphere_scalar_radius_per_vertex_shader_parameters.deinit();
        self.point_sphere_rgb_radius_per_vertex_shader_parameters.deinit();
    }
};

app_ctx: *AppContext = undefined,
module: Module = .{
    .name = "Point Cloud Renderer",
    .supported_models = .{ .point_cloud = true },
    .vtable = &.{
        .pointCloudCreated = pointCloudCreated,
        .pointCloudDestroyed = pointCloudDestroyed,
        .pointCloudStdDataChanged = pointCloudStdDataChanged,
        .pointCloudDataUpdated = pointCloudDataUpdated,
        .rightPanel = rightPanel,
        .draw = draw,
    },
},
parameters: std.AutoHashMapUnmanaged(*PointCloud, PointCloudRendererParameters) = .empty,

/// Modules are default-constructed in AppContext init function, and then initialized in AppContext wireUp function.
pub fn init(pcr: *PointCloudRenderer, app_ctx: *AppContext) !void {
    pcr.app_ctx = app_ctx;
    try app_ctx.point_cloud_store.addListener(&pcr.module);
}

pub fn deinit(pcr: *PointCloudRenderer) void {
    var p_it = pcr.parameters.iterator();
    while (p_it.next()) |entry| {
        entry.value_ptr.deinit();
    }
    pcr.parameters.deinit(pcr.app_ctx.allocator);
    pcr.app_ctx.point_cloud_store.removeListener(&pcr.module);
}

/// Part of the Module interface.
/// Create and store a PointCloudRendererParameters for the created PointCloud.
pub fn pointCloudCreated(m: *Module, point_cloud: *PointCloud) void {
    const pcr: *PointCloudRenderer = @alignCast(@fieldParentPtr("module", m));
    pcr.parameters.put(pcr.app_ctx.allocator, point_cloud, PointCloudRendererParameters.init()) catch |err| {
        std.debug.print("Failed to create PointCloudRendererParameters for new PointCloud: {}\n", .{err});
        return;
    };
}

/// Part of the Module interface.
/// Remove the PointCloudRendererParameters associated to the destroyed PointCloud.
pub fn pointCloudDestroyed(m: *Module, point_cloud: *PointCloud) void {
    const pcr: *PointCloudRenderer = @alignCast(@fieldParentPtr("module", m));
    const p = pcr.parameters.getPtr(point_cloud) orelse return;
    p.deinit();
    _ = pcr.parameters.remove(point_cloud);
}

/// Part of the Module interface.
/// Update the PointCloudRendererParameters when a standard data of the PointCloud changes.
pub fn pointCloudStdDataChanged(
    m: *Module,
    point_cloud: *PointCloud,
    std_data: PointCloudStdData,
) void {
    const pcr: *PointCloudRenderer = @alignCast(@fieldParentPtr("module", m));
    const p = pcr.parameters.getPtr(point_cloud) orelse return;
    switch (std_data) {
        .position => |maybe_position| {
            if (maybe_position) |position| {
                const position_vbo = pcr.app_ctx.point_cloud_store.dataVBO(position.gen());
                p.point_sphere_shader_parameters.setVertexAttribArray(.position, position_vbo, 0, 0);
                p.point_sphere_radius_per_vertex_shader_parameters.setVertexAttribArray(.position, position_vbo, 0, 0);
                p.point_sphere_scalar_per_vertex_shader_parameters.setVertexAttribArray(.position, position_vbo, 0, 0);
                p.point_sphere_rgb_per_vertex_shader_parameters.setVertexAttribArray(.position, position_vbo, 0, 0);
                p.point_sphere_scalar_radius_per_vertex_shader_parameters.setVertexAttribArray(.position, position_vbo, 0, 0);
                p.point_sphere_rgb_radius_per_vertex_shader_parameters.setVertexAttribArray(.position, position_vbo, 0, 0);
            } else {
                p.point_sphere_shader_parameters.unsetVertexAttribArray(.position);
                p.point_sphere_radius_per_vertex_shader_parameters.unsetVertexAttribArray(.position);
                p.point_sphere_scalar_per_vertex_shader_parameters.unsetVertexAttribArray(.position);
                p.point_sphere_rgb_per_vertex_shader_parameters.unsetVertexAttribArray(.position);
                p.point_sphere_scalar_radius_per_vertex_shader_parameters.unsetVertexAttribArray(.position);
                p.point_sphere_rgb_radius_per_vertex_shader_parameters.unsetVertexAttribArray(.position);
            }
        },
        .radius => |maybe_radius| {
            if (maybe_radius) |radius| {
                const radius_vbo = pcr.app_ctx.point_cloud_store.dataVBO(radius.gen());
                p.point_sphere_radius_per_vertex_shader_parameters.setVertexAttribArray(.radius, radius_vbo, 0, 0);
                p.point_sphere_scalar_radius_per_vertex_shader_parameters.setVertexAttribArray(.radius, radius_vbo, 0, 0);
                p.point_sphere_rgb_radius_per_vertex_shader_parameters.setVertexAttribArray(.radius, radius_vbo, 0, 0);
            } else {
                p.point_sphere_radius_per_vertex_shader_parameters.unsetVertexAttribArray(.radius);
                p.point_sphere_scalar_radius_per_vertex_shader_parameters.unsetVertexAttribArray(.radius);
                p.point_sphere_rgb_radius_per_vertex_shader_parameters.unsetVertexAttribArray(.radius);
            }
        },
        else => return, // Ignore other standard data changes
    }
}

const CompareScalarContext = struct {};
fn compareScalar(_: CompareScalarContext, a: f32, b: f32) std.math.Order {
    return std.math.order(a, b);
}

/// Part of the Module interface.
/// Check if the updated data is used here for coloring and update the associated min/max values.
pub fn pointCloudDataUpdated(
    m: *Module,
    point_cloud: *PointCloud,
    data_gen: *const DataGen,
) void {
    const pcr: *PointCloudRenderer = @alignCast(@fieldParentPtr("module", m));
    const p = pcr.parameters.getPtr(point_cloud) orelse return;

    if (p.draw_points_color.point_scalar_data != null and
        p.draw_points_color.point_scalar_data.?.gen() == data_gen)
    {
        const min, const max = p.draw_points_color.point_scalar_data.?.data.finiteMinMaxValues(CompareScalarContext{}, compareScalar) orelse .{ std.math.floatMax(f32), -std.math.floatMax(f32) };
        p.point_sphere_scalar_per_vertex_shader_parameters.min_value = min;
        p.point_sphere_scalar_per_vertex_shader_parameters.max_value = max;
        p.point_sphere_scalar_radius_per_vertex_shader_parameters.min_value = min;
        p.point_sphere_scalar_radius_per_vertex_shader_parameters.max_value = max;
    }
}

fn setPointCloudDrawPointsColorData(
    pcr: *PointCloudRenderer,
    point_cloud: *PointCloud,
    T: type,
    data: ?PointCloud.PointData(T),
) void {
    const p = pcr.parameters.getPtr(point_cloud) orelse return;
    switch (@typeInfo(T)) {
        .float => {
            var min: f32 = std.math.floatMax(f32);
            var max: f32 = -std.math.floatMax(f32);
            if (data) |d| {
                min, max = d.data.finiteMinMaxValues(CompareScalarContext{}, compareScalar) orelse .{ min, max };
            }
            p.draw_points_color.point_scalar_data = data;
            if (p.draw_points_color.point_scalar_data) |scalar| {
                const scalar_vbo = pcr.app_ctx.point_cloud_store.dataVBO(scalar.gen());
                p.point_sphere_scalar_per_vertex_shader_parameters.setVertexAttribArray(.scalar, scalar_vbo, 0, 0);
                p.point_sphere_scalar_radius_per_vertex_shader_parameters.setVertexAttribArray(.scalar, scalar_vbo, 0, 0);
            } else {
                p.point_sphere_scalar_per_vertex_shader_parameters.unsetVertexAttribArray(.scalar);
                p.point_sphere_scalar_radius_per_vertex_shader_parameters.unsetVertexAttribArray(.scalar);
            }
            p.point_sphere_scalar_per_vertex_shader_parameters.min_value = min;
            p.point_sphere_scalar_per_vertex_shader_parameters.max_value = max;
            p.point_sphere_scalar_radius_per_vertex_shader_parameters.min_value = min;
            p.point_sphere_scalar_radius_per_vertex_shader_parameters.max_value = max;
        },
        .array => {
            if (@typeInfo(@typeInfo(T).array.child) != .float) {
                @compileError("PointCloudRenderer bad vertex color data type");
            }
            p.draw_points_color.point_rgb_data = data;
            if (p.draw_points_color.point_rgb_data) |rgb| {
                const rgb_vbo = pcr.app_ctx.point_cloud_store.dataVBO(rgb.gen());
                p.point_sphere_rgb_per_vertex_shader_parameters.setVertexAttribArray(.rgb, rgb_vbo, 0, 0);
                p.point_sphere_rgb_radius_per_vertex_shader_parameters.setVertexAttribArray(.rgb, rgb_vbo, 0, 0);
            } else {
                p.point_sphere_rgb_per_vertex_shader_parameters.unsetVertexAttribArray(.rgb);
                p.point_sphere_rgb_radius_per_vertex_shader_parameters.unsetVertexAttribArray(.rgb);
            }
        },
        else => @compileError("PointCloudRenderer bad vertex color data type"),
    }
    pcr.app_ctx.view.requestRedraw();
}

/// Part of the Module interface.
/// Render all PointClouds with their PointCloudRendererParameters and the given view and projection matrices.
pub fn draw(
    m: *Module,
    view_matrix: Mat4f,
    projection_matrix: Mat4f,
) void {
    const pcr: *PointCloudRenderer = @alignCast(@fieldParentPtr("module", m));
    var pc_it = pcr.app_ctx.point_cloud_store.point_clouds.iterator();
    while (pc_it.next()) |entry| {
        const pc = entry.value_ptr.*;
        const info = pcr.app_ctx.point_cloud_store.pointCloudInfo(pc);
        const p = pcr.parameters.getPtr(pc).?;
        if (!p.draw_points) continue;
        const pos = info.std_datas.position orelse continue;
        pcr.app_ctx.point_cloud_store.syncDataVBO(Vec3f, pos);
        if (p.draw_points_radius.defined_on == .point) {
            const radius = info.std_datas.radius orelse continue;
            pcr.app_ctx.point_cloud_store.syncDataVBO(f32, radius);
        }
        if (p.draw_points_color.defined_on == .point) {
            switch (p.draw_points_color.type) {
                .scalar => {
                    const scalar = p.draw_points_color.point_scalar_data orelse continue;
                    pcr.app_ctx.point_cloud_store.syncDataVBO(f32, scalar);
                },
                .rgb => {
                    const rgb = p.draw_points_color.point_rgb_data orelse continue;
                    pcr.app_ctx.point_cloud_store.syncDataVBO(Vec3f, rgb);
                },
            }
        }
        const points_ibo = pcr.app_ctx.point_cloud_store.primitiveIBO(pc, .points);
        switch (p.draw_points_color.defined_on) {
            .global => {
                switch (p.draw_points_radius.defined_on) {
                    .global => {
                        p.point_sphere_shader_parameters.model_view_matrix = @bitCast(view_matrix);
                        p.point_sphere_shader_parameters.projection_matrix = @bitCast(projection_matrix);
                        p.point_sphere_shader_parameters.draw(points_ibo);
                    },
                    .point => {
                        p.point_sphere_radius_per_vertex_shader_parameters.model_view_matrix = @bitCast(view_matrix);
                        p.point_sphere_radius_per_vertex_shader_parameters.projection_matrix = @bitCast(projection_matrix);
                        p.point_sphere_radius_per_vertex_shader_parameters.draw(points_ibo);
                    },
                }
            },
            .point => {
                switch (p.draw_points_color.type) {
                    .scalar => {
                        switch (p.draw_points_radius.defined_on) {
                            .global => {
                                p.point_sphere_scalar_per_vertex_shader_parameters.model_view_matrix = @bitCast(view_matrix);
                                p.point_sphere_scalar_per_vertex_shader_parameters.projection_matrix = @bitCast(projection_matrix);
                                p.point_sphere_scalar_per_vertex_shader_parameters.draw(points_ibo);
                            },
                            .point => {
                                p.point_sphere_scalar_radius_per_vertex_shader_parameters.model_view_matrix = @bitCast(view_matrix);
                                p.point_sphere_scalar_radius_per_vertex_shader_parameters.projection_matrix = @bitCast(projection_matrix);
                                p.point_sphere_scalar_radius_per_vertex_shader_parameters.draw(points_ibo);
                            },
                        }
                    },
                    .rgb => {
                        switch (p.draw_points_radius.defined_on) {
                            .global => {
                                p.point_sphere_rgb_per_vertex_shader_parameters.model_view_matrix = @bitCast(view_matrix);
                                p.point_sphere_rgb_per_vertex_shader_parameters.projection_matrix = @bitCast(projection_matrix);
                                p.point_sphere_rgb_per_vertex_shader_parameters.draw(points_ibo);
                            },
                            .point => {
                                p.point_sphere_rgb_radius_per_vertex_shader_parameters.model_view_matrix = @bitCast(view_matrix);
                                p.point_sphere_rgb_radius_per_vertex_shader_parameters.projection_matrix = @bitCast(projection_matrix);
                                p.point_sphere_rgb_radius_per_vertex_shader_parameters.draw(points_ibo);
                            },
                        }
                    },
                }
            },
        }
    }
}

/// Part of the Module interface.
/// Show a UI panel to control the PointCloudRendererParameters of the selected PointCloud.
pub fn rightPanel(m: *Module) void {
    const pcr: *PointCloudRenderer = @alignCast(@fieldParentPtr("module", m));

    assert(pcr.app_ctx.selected_model.modelType() == .point_cloud);
    const pc = pcr.app_ctx.selected_model.point_cloud;

    const style = c.ImGui_GetStyle();

    c.ImGui_PushItemWidth(c.ImGui_GetWindowWidth() - style.*.ItemSpacing.x * 2);
    defer c.ImGui_PopItemWidth();

    const p = pcr.parameters.getPtr(pc).?;
    if (c.ImGui_Checkbox("draw points", &p.draw_points)) {
        pcr.app_ctx.view.requestRedraw();
    }
    if (p.draw_points) {
        c.ImGui_Text("Size");
        {
            c.ImGui_BeginGroup();
            defer c.ImGui_EndGroup();
            if (c.ImGui_RadioButton("Global##DrawPointsRadiusGlobal", p.draw_points_radius.defined_on == .global)) {
                p.draw_points_radius.defined_on = .global;
                pcr.app_ctx.view.requestRedraw();
            }
            c.ImGui_SameLine();
            if (c.ImGui_RadioButton("Per point##DrawPointsRadiusPerPoint", p.draw_points_radius.defined_on == .point)) {
                p.draw_points_radius.defined_on = .point;
                pcr.app_ctx.view.requestRedraw();
            }
        }
        switch (p.draw_points_radius.defined_on) {
            .global => {
                c.ImGui_PushID("DrawPointsSize");
                if (c.ImGui_SliderFloatEx("", &p.point_sphere_shader_parameters.sphere_radius, 0.0001, 0.1, "%.4f", c.ImGuiSliderFlags_Logarithmic)) {
                    // sync value to other point sphere shaders
                    p.point_sphere_scalar_per_vertex_shader_parameters.sphere_radius = p.point_sphere_shader_parameters.sphere_radius;
                    p.point_sphere_rgb_per_vertex_shader_parameters.sphere_radius = p.point_sphere_shader_parameters.sphere_radius;
                    pcr.app_ctx.view.requestRedraw();
                }
                c.ImGui_PopID();
            },
            .point => {
                c.ImGui_TextWrapped("Uses the radius defined as a standard radius data in the left panel.");
            },
        }

        c.ImGui_Text("Color");
        {
            c.ImGui_BeginGroup();
            defer c.ImGui_EndGroup();
            if (c.ImGui_RadioButton("Global##DrawPointsColorGlobal", p.draw_points_color.defined_on == .global)) {
                p.draw_points_color.defined_on = .global;
                pcr.app_ctx.view.requestRedraw();
            }
            c.ImGui_SameLine();
            if (c.ImGui_RadioButton("Per point##DrawPointsColorPerPoint", p.draw_points_color.defined_on == .point)) {
                p.draw_points_color.defined_on = .point;
                pcr.app_ctx.view.requestRedraw();
            }
        }
        switch (p.draw_points_color.defined_on) {
            .global => {
                if (c.ImGui_ColorEdit3("Global color##DrawPointsColorGlobalEdit", &p.point_sphere_shader_parameters.sphere_color, c.ImGuiColorEditFlags_NoInputs)) {
                    // sync value to other point sphere shaders
                    p.point_sphere_radius_per_vertex_shader_parameters.sphere_color = p.point_sphere_shader_parameters.sphere_color;
                    pcr.app_ctx.view.requestRedraw();
                }
            },
            .point => {
                {
                    c.ImGui_BeginGroup();
                    defer c.ImGui_EndGroup();
                    if (c.ImGui_RadioButton("Scalar##DrawPointsColorPointScalar", p.draw_points_color.type == .scalar)) {
                        p.draw_points_color.type = .scalar;
                        pcr.app_ctx.view.requestRedraw();
                    }
                    c.ImGui_SameLine();
                    if (c.ImGui_RadioButton("RGB##DrawPointsColorPointRGB", p.draw_points_color.type == .rgb)) {
                        p.draw_points_color.type = .rgb;
                        pcr.app_ctx.view.requestRedraw();
                    }
                }
                c.ImGui_PushID("DrawPointsColorPointData");
                switch (p.draw_points_color.type) {
                    .scalar => {
                        switch (imgui_utils.pointCloudDataComboBox(pc, f32, p.draw_points_color.point_scalar_data)) {
                            .unchanged => {},
                            .cleared => pcr.setPointCloudDrawPointsColorData(pc, f32, null),
                            .changed => |data| pcr.setPointCloudDrawPointsColorData(pc, f32, data),
                        }
                        if (p.draw_points_color.point_scalar_data != null) {
                            imgui_utils.scalarRangeText(
                                p.point_sphere_scalar_per_vertex_shader_parameters.min_value,
                                p.point_sphere_scalar_per_vertex_shader_parameters.max_value,
                            );
                        }
                    },
                    .rgb => switch (imgui_utils.pointCloudDataComboBox(pc, Vec3f, p.draw_points_color.point_rgb_data)) {
                        .unchanged => {},
                        .cleared => pcr.setPointCloudDrawPointsColorData(pc, Vec3f, null),
                        .changed => |data| pcr.setPointCloudDrawPointsColorData(pc, Vec3f, data),
                    },
                }
                c.ImGui_PopID();
            },
        }
    }
}
