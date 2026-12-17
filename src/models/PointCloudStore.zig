const PointCloudStore = @This();

const std = @import("std");
const assert = std.debug.assert;
const builtin = @import("builtin");

const c = @import("c");
const zgp_log = std.log.scoped(.zgp);

const imgui_utils = @import("../ui/imgui.zig");
const types_utils = @import("../utils/types.zig");

const Module = @import("../modules/Module.zig");
const ModelSelection = @import("../AppContext.zig").ModelSelection;
const PointCloud = @import("point/PointCloud.zig");

const Data = @import("../utils/data.zig").Data;
const DataGen = @import("../utils/data.zig").DataGen;

const VBO = @import("../rendering/VBO.zig");
const IBO = @import("../rendering/IBO.zig");

const vec = @import("../geometry/vec.zig");
const Vec3f = vec.Vec3f;
const kdtree = @import("../geometry/kdtree.zig");

/// This struct defines the standard datas of a PointCloud
pub const PointCloudStdDatas = struct {
    position: ?PointCloud.PointData(Vec3f) = null,
    normal: ?PointCloud.PointData(Vec3f) = null,
    radius: ?PointCloud.PointData(f32) = null,
    // color: ?PointCloud.PointData(Vec3f) = null,
};
/// This tagged union is generated from the PointCloudStdDatas struct and allows to
/// easily provide a single data entry to the setPointCloudStdData function
pub const PointCloudStdData = types_utils.UnionFromStruct(PointCloudStdDatas);
pub const PointCloudStdDataTag = std.meta.Tag(PointCloudStdData);

pub const Primitive = enum {
    points,
};

/// This struct holds information related to a PointCloud, including:
/// - its standard datas
/// - KDTree,
/// - primitive IBOs (for rendering).
/// The PointCloudInfo associated with a PointCloud is accessible via the pointCloudInfo function.
const PointCloudInfo = struct {
    std_datas: PointCloudStdDatas = .{},

    kdtree: kdtree.PointsKDTree = .{},
    kdtree_last_update: ?std.Io.Timestamp = null,

    points_ibo: IBO.Lazy = .{},

    pub fn deinit(pci: *PointCloudInfo) void {
        pci.kdtree.deinit();
        pci.points_ibo.deinit();
    }
};

io: std.Io,
allocator: std.mem.Allocator,

// list of Modules that have registered interest in PointCloud events
listeners: std.ArrayList(*Module),

point_clouds: std.StringArrayHashMapUnmanaged(*PointCloud),
point_clouds_info: std.AutoHashMapUnmanaged(*const PointCloud, PointCloudInfo),
selected_model: *ModelSelection = undefined, // set in AppContext wireUp

// each DataGen can be associated with a VBO
// once a VBO has been requested for a Data (in dataVBO) it is stored in this map,
// marked dirty upon calls to pointCloudDataUpdated, and lazily filled on the next syncDataVBO call
data_vbo: std.AutoHashMapUnmanaged(*const DataGen, VBO.Lazy),
// stores the last update time for each DataGen
// updated upon calls to pointCloudDataUpdated
data_last_update: std.AutoHashMapUnmanaged(*const DataGen, std.Io.Timestamp),

pub fn init(io: std.Io, allocator: std.mem.Allocator) !PointCloudStore {
    return .{
        .io = io,
        .allocator = allocator,
        .listeners = .empty,
        .point_clouds = .empty,
        .point_clouds_info = .empty,
        .data_vbo = .empty,
        .data_last_update = .empty,
    };
}

pub fn deinit(pcs: *PointCloudStore) void {
    pcs.listeners.deinit(pcs.allocator);

    var info_it = pcs.point_clouds_info.valueIterator();
    while (info_it.next()) |info| {
        info.deinit();
    }
    pcs.point_clouds_info.deinit(pcs.allocator);

    for (pcs.point_clouds.keys(), pcs.point_clouds.values()) |name, pc| {
        const nameZ: [:0]const u8 = @ptrCast(name); // the name is a null-terminated string (dupeSentinel in registerPointCloud)
        pcs.allocator.free(nameZ); // free the name
        pc.deinit();
        pcs.allocator.destroy(pc); // destroy the PointCloud
    }
    pcs.point_clouds.deinit(pcs.allocator);

    var vbo_it = pcs.data_vbo.valueIterator();
    while (vbo_it.next()) |vbo| {
        vbo.deinit();
    }
    pcs.data_vbo.deinit(pcs.allocator);

    pcs.data_last_update.deinit(pcs.allocator);
}

pub fn addListener(pcs: *PointCloudStore, module: *Module) !void {
    try pcs.listeners.append(pcs.allocator, module);
}

pub fn removeListener(pcs: *PointCloudStore, module: *Module) void {
    for (pcs.listeners.items, 0..) |m, i| {
        if (m == module) {
            _ = pcs.listeners.swapRemove(i);
            return;
        }
    }
}

pub fn createPointCloud(pcs: *PointCloudStore, name: []const u8) !*PointCloud {
    if (pcs.point_clouds.contains(name)) {
        return error.ModelNameAlreadyExists;
    }

    // create and init the PointCloud
    const pc = try pcs.allocator.create(PointCloud);
    errdefer pcs.allocator.destroy(pc);
    try pc.init(pcs.allocator, pcs.io);
    errdefer pc.deinit();

    // register the PointCloud in the PointCloudStore to make it available in the UI and for other modules
    try pcs.registerPointCloud(name, pc);

    // create the standard datas for the PointCloud
    const info = pcs.point_clouds_info.getPtr(pc).?;
    const std_data_info = @typeInfo(PointCloudStdData).@"union";
    inline for (std_data_info.field_names, std_data_info.field_types) |field_name, field_type| {
        if (@field(info.std_datas, field_name) == null) {
            const data = try pc.addData(@typeInfo(field_type).optional.child.DataType, field_name);
            pcs.setPointCloudStdData(pc, @unionInit(PointCloudStdData, field_name, data));
        }
    }

    return pc;
}

pub fn registerPointCloud(pcs: *PointCloudStore, name: []const u8, pc: *PointCloud) !void {
    if (pcs.point_clouds.contains(name)) {
        return error.ModelNameAlreadyExists;
    }

    // duplicate name and store the PointCloud pointer in the map
    const owned_name = try pcs.allocator.dupeSentinel(u8, name, 0); // duplicate the name with a null-terminator
    errdefer pcs.allocator.free(owned_name);
    try pcs.point_clouds.put(pcs.allocator, owned_name, pc);
    errdefer _ = pcs.point_clouds.swapRemove(owned_name);

    // store the PointCloudInfo in the map
    try pcs.point_clouds_info.put(pcs.allocator, pc, .{});

    // dispatch call to listeners
    for (pcs.listeners.items) |module| {
        module.pointCloudCreated(pc);
    }
}

pub fn destroyPointCloud(pcs: *PointCloudStore, pc: *PointCloud) void {
    // unregister the PointCloud from the PointCloudStore
    pcs.unregisterPointCloud(pc);

    pc.deinit();
    pcs.allocator.destroy(pc); // destroy the PointCloud
}

pub fn unregisterPointCloud(pcs: *PointCloudStore, pc: *PointCloud) void {
    const name = pcs.pointCloudName(pc) orelse {
        zgp_log.err("Could not find name for PointCloud to destroy it", .{});
        return;
    };

    switch (pcs.selected_model.*) {
        .point_cloud => |selected_pc| {
            if (selected_pc == pc) {
                pcs.selected_model.* = .none;
            }
        },
        else => {},
    }

    // dispatch call to listeners
    for (pcs.listeners.items) |module| {
        module.pointCloudDestroyed(pc);
    }

    pcs.point_clouds_info.getPtr(pc).?.deinit();
    _ = pcs.point_clouds_info.remove(pc);

    _ = pcs.point_clouds.swapRemove(name);
    pcs.allocator.free(name); // free the name
}

pub fn pointCloudDataUpdated(
    pcs: *PointCloudStore,
    pc: *PointCloud,
    comptime T: type,
    data: PointCloud.PointData(T),
) void {
    // if a VBO exists for this Data, mark it dirty so it is lazily filled on next render
    if (pcs.data_vbo.getPtr(data.gen())) |lazy_vbo| {
        lazy_vbo.dirty = true;
    }

    // update the last known data update time
    pcs.data_last_update.put(pcs.allocator, data.gen(), std.Io.Timestamp.now(pcs.io, .real)) catch |err| {
        zgp_log.err("Failed to update last update time for PointCloud data: {}", .{err});
    };

    // dispatch call to listeners
    for (pcs.listeners.items) |module| {
        module.pointCloudDataUpdated(pc, data.gen());
    }
}

pub fn pointCloudConnectivityUpdated(pcs: *PointCloudStore, pc: *PointCloud) void {
    const info = pcs.point_clouds_info.getPtr(pc).?;

    // mark the primitive IBO dirty so it is lazily filled on next render
    info.points_ibo.dirty = true;

    // dispatch call to listeners
    for (pcs.listeners.items) |module| {
        module.pointCloudConnectivityUpdated(pc);
    }
}

pub fn dataVBO(
    pcs: *PointCloudStore,
    data_gen: *const DataGen,
) VBO {
    const entry = pcs.data_vbo.getOrPut(pcs.allocator, data_gen) catch |err| {
        zgp_log.err("Failed to get or add VBO in the registry: {}", .{err});
        return VBO.init(); // return a dummy VBO
    };
    if (!entry.found_existing) {
        entry.value_ptr.* = .init();
    }
    return entry.value_ptr.vbo;
}

pub fn syncDataVBO(
    pcs: *PointCloudStore,
    comptime T: type,
    data: PointCloud.PointData(T),
) void {
    if (pcs.data_vbo.getPtr(data.gen())) |lazy_vbo| {
        lazy_vbo.syncFrom(T, data.data.storage.items);
    }
}

pub fn primitiveIBO(
    pcs: *PointCloudStore,
    pc: *PointCloud,
    primitive: Primitive,
) IBO {
    const info = pcs.point_clouds_info.getPtr(pc).?;
    const lazy_ibo = switch (primitive) {
        .points => &info.points_ibo,
    };
    if (lazy_ibo.ibo == null) {
        lazy_ibo.ibo = .init();
    }
    if (lazy_ibo.dirty) {
        const res = switch (primitive) {
            .points => lazy_ibo.ibo.?.fillFromPointCloud(pc, pcs.allocator),
        };
        if (res) {
            lazy_ibo.dirty = false;
        } else |err| {
            zgp_log.err("Failed to fill {s} IBO for PointCloud: {}", .{ @tagName(primitive), err });
            lazy_ibo.ibo.?.fillFromIndexSlice(&.{}, &.{});
        }
    }
    return lazy_ibo.ibo.?;
}

pub fn dataLastUpdate(pcs: *PointCloudStore, data_gen: *const DataGen) ?std.Io.Timestamp {
    return pcs.data_last_update.get(data_gen);
}

pub fn pointCloudInfo(pcs: *PointCloudStore, pc: *const PointCloud) *PointCloudInfo {
    return pcs.point_clouds_info.getPtr(pc).?; // should always exist
}

pub fn pointCloudName(pcs: *PointCloudStore, pc: *const PointCloud) ?[:0]const u8 {
    for (pcs.point_clouds.keys(), pcs.point_clouds.values()) |name, pc_ptr| {
        if (pc_ptr == pc) {
            return @ptrCast(name); // the name is a null-terminated string (dupeSentinel in registerPointCloud)
        }
    }
    return null;
}

pub fn setPointCloudStdData(
    pcs: *PointCloudStore,
    pc: *PointCloud,
    data: PointCloudStdData,
) void {
    const info = pcs.point_clouds_info.getPtr(pc).?;
    switch (data) {
        inline else => |val, tag| {
            @field(info.std_datas, @tagName(tag)) = val;
        },
    }

    // dispatch call to listeners
    for (pcs.listeners.items) |module| {
        module.pointCloudStdDataChanged(pc, data);
    }
}

pub fn menuBar(_: *PointCloudStore) void {}

pub fn leftPanel(pcs: *PointCloudStore) void {
    assert(pcs.selected_model.modelType() == .point_cloud);

    const CreateDataTypes = union(enum) { bool: bool, u32: u32, f32: f32, Vec3f: Vec3f };
    const CreateDataTypesTag = std.meta.Tag(CreateDataTypes);
    const UiData = struct {
        var selected_data_type: CreateDataTypesTag = .f32;
        var data_name_buf: [32]u8 = @splat(0);
    };

    const style = c.ImGui_GetStyle();

    c.ImGui_PushItemWidth(c.ImGui_GetWindowWidth() - style.*.ItemSpacing.x * 2);
    defer c.ImGui_PopItemWidth();

    const pc = pcs.selected_model.point_cloud;

    if (c.ImGui_BeginTable("CellStats", 2, c.ImGuiTableFlags_Borders | c.ImGuiTableFlags_RowBg)) {
        defer c.ImGui_EndTable();

        c.ImGui_TableSetupColumn("CellType", c.ImGuiTableColumnFlags_WidthStretch);
        c.ImGui_TableSetupColumn("Count", c.ImGuiTableColumnFlags_WidthFixed);
        // c.ImGui_TableSetupColumn("ContainerDensity", c.ImGuiTableColumnFlags_WidthFixed);
        c.ImGui_TableHeadersRow();

        var buf_count: [16]u8 = undefined;
        // var buf_density: [16]u8 = undefined;

        const count = std.fmt.bufPrintSentinel(&buf_count, "{d}", .{pc.nbPoints()}, 0) catch "";
        // const density = std.fmt.bufPrintSentinel(&buf_density, "{d:.1}%", .{pc.point_data.density() * 100}, 0) catch "";

        c.ImGui_TableNextRow();
        _ = c.ImGui_TableNextColumn();
        c.ImGui_Text("Points");
        _ = c.ImGui_TableNextColumn();
        c.ImGui_Text(count.ptr);
        // _ = c.ImGui_TableNextColumn();
        // c.ImGui_Text(density.ptr);
    }

    if (c.ImGui_ButtonEx("Create cell data", c.ImVec2{ .x = c.ImGui_GetContentRegionAvail().x, .y = 0.0 })) {
        _ = c.ImGui_OpenPopup("Create Cell Data", c.ImGuiPopupFlags_NoReopen);
    }
    if (c.ImGui_BeginPopupModal("Create Cell Data", 0, c.ImGuiWindowFlags_AlwaysAutoResize)) {
        defer c.ImGui_EndPopup();
        c.ImGui_PushItemWidth(c.ImGui_GetWindowWidth() - style.*.ItemSpacing.x * 2);
        defer c.ImGui_PopItemWidth();
        c.ImGui_Text("Data type:");
        c.ImGui_PushID("data type");
        if (c.ImGui_BeginCombo("", @tagName(UiData.selected_data_type), 0)) {
            defer c.ImGui_EndCombo();
            const data_types_enum = @typeInfo(CreateDataTypesTag).@"enum";
            inline for (data_types_enum.field_names, data_types_enum.field_values) |type_name, type_value| {
                const is_selected = @backingInt(UiData.selected_data_type) == type_value;
                if (c.ImGui_SelectableEx(type_name, is_selected, 0, c.ImVec2{ .x = 0, .y = 0 })) {
                    if (!is_selected) {
                        UiData.selected_data_type = @fromBackingInt(type_value);
                    }
                }
                if (is_selected) {
                    c.ImGui_SetItemDefaultFocus();
                }
            }
        }
        c.ImGui_PopID();
        c.ImGui_Text("Name:");
        _ = c.ImGui_InputText("##Name", &UiData.data_name_buf, UiData.data_name_buf.len, c.ImGuiInputTextFlags_CharsNoBlank);
        if (c.ImGui_ButtonEx("Close", c.ImVec2{ .x = 0.5 * c.ImGui_GetContentRegionAvail().x, .y = 0.0 })) {
            UiData.data_name_buf = @splat(0);
            c.ImGui_CloseCurrentPopup();
        }
        c.ImGui_SameLine();
        if (c.ImGui_ButtonEx("Create", c.ImVec2{ .x = c.ImGui_GetContentRegionAvail().x, .y = 0.0 })) {
            switch (UiData.selected_data_type) {
                inline else => |data_type| {
                    const data_name = std.mem.sliceTo(&UiData.data_name_buf, 0);
                    _ = pc.addData(@FieldType(CreateDataTypes, @tagName(data_type)), data_name) catch |err| {
                        zgp_log.err("Error adding {s} ({s}) data: {}", .{ data_name, @tagName(data_type), err });
                    };
                    UiData.data_name_buf = @splat(0);
                },
            }
        }
    }

    {
        const info = pcs.point_clouds_info.getPtr(pc).?;

        var kdtree_computable = true;
        if (info.std_datas.position == null) {
            kdtree_computable = false;
        }
        var kdtree_upToDate = true;
        if (!kdtree_computable or info.kdtree_last_update == null or std.math.order(info.kdtree_last_update.?.nanoseconds, pcs.dataLastUpdate(info.std_datas.position.?.gen()).?.nanoseconds) == .lt) {
            kdtree_upToDate = false;
        }
        if (!kdtree_computable) {
            c.ImGui_BeginDisabled(true);
        }
        if (!kdtree_upToDate) {
            c.ImGui_PushStyleColor(c.ImGuiCol_Button, c.IM_COL32(255, 128, 128, 200));
            c.ImGui_PushStyleColor(c.ImGuiCol_ButtonHovered, c.IM_COL32(255, 128, 128, 255));
            c.ImGui_PushStyleColor(c.ImGuiCol_ButtonActive, c.IM_COL32(255, 128, 128, 128));
        } else {
            c.ImGui_PushStyleColor(c.ImGuiCol_Button, c.IM_COL32(128, 200, 128, 200));
            c.ImGui_PushStyleColor(c.ImGuiCol_ButtonHovered, c.IM_COL32(128, 200, 128, 255));
            c.ImGui_PushStyleColor(c.ImGuiCol_ButtonActive, c.IM_COL32(128, 200, 128, 128));
        }
        var buf_kdtree_button: [32]u8 = undefined;
        const kdtree_button = std.fmt.bufPrintSentinel(&buf_kdtree_button, c.ICON_FA_SITEMAP ++ " {s} KdTree", .{if (info.kdtree.initialized) "Update" else "Build"}, 0) catch "";
        if (c.ImGui_ButtonEx(kdtree_button, c.ImVec2{ .x = c.ImGui_GetContentRegionAvail().x, .y = 0.0 })) {
            info.kdtree.deinit();
            info.kdtree = kdtree.PointsKDTree.init(pc, info.std_datas.position.?) catch |err| blk: {
                zgp_log.err("Failed to build KdTree: {}", .{err});
                break :blk .{};
            };
            if (info.kdtree.initialized) {
                info.kdtree_last_update = std.Io.Timestamp.now(pcs.io, .real);
            }
        }
        c.ImGui_PopStyleColorEx(3);
        if (!kdtree_computable) {
            c.ImGui_EndDisabled();
        }
    }

    {
        c.ImGui_PushStyleColor(c.ImGuiCol_Button, c.IM_COL32(255, 128, 128, 200));
        c.ImGui_PushStyleColor(c.ImGuiCol_ButtonHovered, c.IM_COL32(255, 128, 128, 255));
        c.ImGui_PushStyleColor(c.ImGuiCol_ButtonActive, c.IM_COL32(255, 128, 128, 128));
        if (c.ImGui_ButtonEx(c.ICON_FA_TRASH ++ " Delete", c.ImVec2{ .x = c.ImGui_GetContentRegionAvail().x, .y = 0.0 })) {
            pcs.destroyPointCloud(pc);
        }
        c.ImGui_PopStyleColorEx(3);
    }
}

// TODO: put the IO code in a separate module

pub fn loadPointCloudFromFile(pcs: *PointCloudStore, filename: []const u8) !*PointCloud {
    const pc = try pcs.createPointCloud(filename);
    // read the file and fill the point cloud
    return pc;
}
