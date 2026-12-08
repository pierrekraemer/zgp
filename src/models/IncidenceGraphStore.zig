const IncidenceGraphStore = @This();

const std = @import("std");
const assert = std.debug.assert;
const builtin = @import("builtin");

const c = @import("c");

const imgui_log = std.log.scoped(.imgui);
const zgp_log = std.log.scoped(.zgp);

const imgui_utils = @import("../ui/imgui.zig");
const types_utils = @import("../utils/types.zig");

const Module = @import("../modules/Module.zig");
const ModelSelection = @import("../AppContext.zig").ModelSelection;
const IncidenceGraph = @import("incidenceGraph/IncidenceGraph.zig");

const Data = @import("../utils/data.zig").Data;
const DataGen = @import("../utils/data.zig").DataGen;

const VBO = @import("../rendering/VBO.zig");
const IBO = @import("../rendering/IBO.zig");

const vec = @import("../geometry/vec.zig");
const Vec3f = vec.Vec3f;

/// This struct defines the standard datas of a IncidenceGraph
pub const IncidenceGraphStdDatas = struct {
    vertex_position: ?IncidenceGraph.VertexData(Vec3f) = null,
};
/// This tagged union is generated from the IncidenceGraphStdDatas struct and allows to
/// easily provide a single data entry to the setIncidenceGraphStdData function
pub const IncidenceGraphStdData = types_utils.UnionFromStruct(IncidenceGraphStdDatas);
pub const IncidenceGraphStdDataTag = std.meta.Tag(IncidenceGraphStdData);

pub const Primitive = enum {
    points,
    lines,
    triangles,
};

/// This struct holds information related to a IncidenceGraph, including:
/// - its standard datas
/// - the IBOs (for rendering).
/// The IncidenceGraphInfo associated with a IncidenceGraph is accessible via the incidenceGraphInfo function.
const IncidenceGraphInfo = struct {
    std_datas: IncidenceGraphStdDatas = .{},

    points_ibo: IBO.Lazy = .{},
    lines_ibo: IBO.Lazy = .{},
    triangles_ibo: IBO.Lazy = .{},

    pub fn deinit(igi: *IncidenceGraphInfo) void {
        igi.points_ibo.deinit();
        igi.lines_ibo.deinit();
        igi.triangles_ibo.deinit();
    }
};

io: std.Io,
allocator: std.mem.Allocator,

// list of Modules that have registered interest in IncidenceGraph events
listeners: std.ArrayList(*Module),

incidence_graphs: std.StringArrayHashMapUnmanaged(*IncidenceGraph),
incidence_graphs_info: std.AutoHashMapUnmanaged(*const IncidenceGraph, IncidenceGraphInfo),
selected_model: *ModelSelection = undefined, // set in AppContext wireUp

// each DataGen can be associated with a VBO
// once a VBO has been requested for a Data (in dataVBO) it is stored in this map,
// marked dirty upon calls to incidenceGraphDataUpdated, and lazily filled on the next syncDataVBO call
data_vbo: std.AutoHashMapUnmanaged(*const DataGen, VBO.Lazy),
// stores the last update time for each DataGen
// updated upon calls to incidenceGraphDataUpdated
data_last_update: std.AutoHashMapUnmanaged(*const DataGen, std.Io.Timestamp),

pub fn init(io: std.Io, allocator: std.mem.Allocator) !IncidenceGraphStore {
    return .{
        .io = io,
        .allocator = allocator,
        .listeners = .empty,
        .incidence_graphs = .empty,
        .incidence_graphs_info = .empty,
        .data_vbo = .empty,
        .data_last_update = .empty,
    };
}

pub fn deinit(igs: *IncidenceGraphStore) void {
    igs.listeners.deinit(igs.allocator);

    var info_it = igs.incidence_graphs_info.valueIterator();
    while (info_it.next()) |info| {
        info.deinit();
    }
    igs.incidence_graphs_info.deinit(igs.allocator);

    for (igs.incidence_graphs.keys(), igs.incidence_graphs.values()) |name, ig| {
        const nameZ: [:0]const u8 = @ptrCast(name); // the name is a null-terminated string (dupeSentinel in registerIncidenceGraph)
        igs.allocator.free(nameZ); // free the name
        ig.deinit();
        igs.allocator.destroy(ig); // destroy the IncidenceGraph
    }
    igs.incidence_graphs.deinit(igs.allocator);

    var vbo_it = igs.data_vbo.valueIterator();
    while (vbo_it.next()) |vbo| {
        vbo.deinit();
    }
    igs.data_vbo.deinit(igs.allocator);

    igs.data_last_update.deinit(igs.allocator);
}

pub fn addListener(igs: *IncidenceGraphStore, module: *Module) !void {
    try igs.listeners.append(igs.allocator, module);
}

pub fn removeListener(igs: *IncidenceGraphStore, module: *Module) void {
    for (igs.listeners.items, 0..) |m, i| {
        if (m == module) {
            _ = igs.listeners.swapRemove(i);
            return;
        }
    }
}

pub fn createIncidenceGraph(igs: *IncidenceGraphStore, name: []const u8) !*IncidenceGraph {
    if (igs.incidence_graphs.contains(name)) {
        return error.ModelNameAlreadyExists;
    }

    // create and init the IncidenceGraph
    const ig = try igs.allocator.create(IncidenceGraph);
    errdefer igs.allocator.destroy(ig);
    try ig.init(igs.allocator, igs.io);
    errdefer ig.deinit();

    // register the IncidenceGraph in the IncidenceGraphStore to make it available in the UI and for other modules
    try igs.registerIncidenceGraph(name, ig);

    // create the standard datas for the IncidenceGraph (if they don't already exist)
    const info = igs.incidence_graphs_info.getPtr(ig).?;
    const std_data_info = @typeInfo(IncidenceGraphStdData).@"union";
    inline for (std_data_info.field_names, std_data_info.field_types) |field_name, field_type| {
        if (@field(info.std_datas, field_name) == null) {
            const data = try ig.addData(@typeInfo(field_type).optional.child.CellType, @typeInfo(field_type).optional.child.DataType, field_name);
            igs.setIncidenceGraphStdData(ig, @unionInit(IncidenceGraphStdData, field_name, data));
        }
    }

    return ig;
}

pub fn registerIncidenceGraph(igs: *IncidenceGraphStore, name: []const u8, ig: *IncidenceGraph) !void {
    if (igs.incidence_graphs.contains(name)) {
        return error.ModelNameAlreadyExists;
    }

    // duplicate name and store the IncidenceGraph pointer in the map
    const owned_name = try igs.allocator.dupeSentinel(u8, name, 0); // duplicate the name with a null-terminator
    errdefer igs.allocator.free(owned_name);
    try igs.incidence_graphs.put(igs.allocator, owned_name, ig);
    errdefer _ = igs.incidence_graphs.swapRemove(owned_name);

    // store the IncidenceGraphInfo in the map
    try igs.incidence_graphs_info.put(igs.allocator, ig, .{});

    // dispatch call to listeners
    for (igs.listeners.items) |module| {
        module.incidenceGraphCreated(ig);
    }
}

pub fn destroyIncidenceGraph(igs: *IncidenceGraphStore, ig: *IncidenceGraph) void {
    // unregister the IncidenceGraph from the IncidenceGraphStore
    igs.unregisterIncidenceGraph(ig);

    ig.deinit();
    igs.allocator.destroy(ig); // destroy the IncidenceGraph
}

pub fn unregisterIncidenceGraph(igs: *IncidenceGraphStore, ig: *IncidenceGraph) void {
    const name = igs.incidenceGraphName(ig) orelse {
        zgp_log.err("Could not find name for IncidenceGraph to destroy it", .{});
        return;
    };

    switch (igs.selected_model.*) {
        .incidence_graph => |selected_ig| {
            if (selected_ig == ig) {
                igs.selected_model.* = .none;
            }
        },
        else => {},
    }

    // dispatch call to listeners
    for (igs.listeners.items) |module| {
        module.incidenceGraphDestroyed(ig);
    }

    igs.incidence_graphs_info.getPtr(ig).?.deinit();
    _ = igs.incidence_graphs_info.remove(ig);

    _ = igs.incidence_graphs.swapRemove(name);
    igs.allocator.free(name); // free the name
}

pub fn incidenceGraphDataUpdated(
    igs: *IncidenceGraphStore,
    ig: *IncidenceGraph,
    comptime cell_type: IncidenceGraph.CellType,
    comptime T: type,
    data: IncidenceGraph.CellData(cell_type, T),
) void {
    // if a VBO exists for this Data, mark it dirty so it is lazily filled on next render
    if (igs.data_vbo.getPtr(data.gen())) |lazy_vbo| {
        lazy_vbo.dirty = true;
    }

    // update the last known data update time
    igs.data_last_update.put(igs.allocator, data.gen(), std.Io.Timestamp.now(igs.io, .real)) catch |err| {
        zgp_log.err("Failed to update last update time for IncidenceGraph data: {}", .{err});
    };

    // dispatch call to listeners
    for (igs.listeners.items) |module| {
        module.incidenceGraphDataUpdated(ig, cell_type, data.gen());
    }
}

pub fn incidenceGraphConnectivityUpdated(igs: *IncidenceGraphStore, ig: *IncidenceGraph) void {
    const info = igs.incidence_graphs_info.getPtr(ig).?;

    // mark the different primitives IBOs dirty so they are lazily filled on next render
    info.points_ibo.dirty = true;
    info.lines_ibo.dirty = true;
    info.triangles_ibo.dirty = true;

    // dispatch call to listeners
    for (igs.listeners.items) |module| {
        module.incidenceGraphConnectivityUpdated(ig);
    }
}

pub fn dataVBO(
    igs: *IncidenceGraphStore,
    data_gen: *const DataGen,
) VBO {
    const entry = igs.data_vbo.getOrPut(igs.allocator, data_gen) catch |err| {
        zgp_log.err("Failed to get or add VBO in the registry: {}", .{err});
        return VBO.init(); // return a dummy VBO
    };
    if (!entry.found_existing) {
        entry.value_ptr.* = .init();
    }
    return entry.value_ptr.vbo;
}

pub fn syncDataVBO(
    igs: *IncidenceGraphStore,
    comptime cell_type: IncidenceGraph.CellType,
    comptime T: type,
    data: IncidenceGraph.CellData(cell_type, T),
) void {
    if (igs.data_vbo.getPtr(data.gen())) |lazy_vbo| {
        lazy_vbo.syncFrom(T, data.data.storage.items);
    }
}

pub fn primitiveIBO(
    igs: *IncidenceGraphStore,
    ig: *IncidenceGraph,
    primitive: Primitive,
) IBO {
    const info = igs.incidence_graphs_info.getPtr(ig).?;
    const lazy_ibo = switch (primitive) {
        .points => &info.points_ibo,
        .lines => &info.lines_ibo,
        .triangles => &info.triangles_ibo,
    };
    if (lazy_ibo.ibo == null) {
        lazy_ibo.ibo = .init();
    }
    if (lazy_ibo.dirty) {
        const res = switch (primitive) {
            .points => lazy_ibo.ibo.?.fillFromIncidenceGraph(ig, .vertex, igs.allocator),
            .lines => lazy_ibo.ibo.?.fillFromIncidenceGraph(ig, .edge, igs.allocator),
            .triangles => lazy_ibo.ibo.?.fillFromIncidenceGraph(ig, .face, igs.allocator),
        };
        if (res) {
            lazy_ibo.dirty = false;
        } else |err| {
            zgp_log.err("Failed to fill {s} IBO for IncidenceGraph: {}", .{ @tagName(primitive), err });
            lazy_ibo.ibo.?.fillFromIndexSlice(&.{}, &.{});
        }
    }
    return lazy_ibo.ibo.?;
}

pub fn dataLastUpdate(igs: *IncidenceGraphStore, data_gen: *const DataGen) ?std.Io.Timestamp {
    return igs.data_last_update.get(data_gen);
}

pub fn incidenceGraphInfo(igs: *IncidenceGraphStore, ig: *const IncidenceGraph) *IncidenceGraphInfo {
    return igs.incidence_graphs_info.getPtr(ig).?; // should always exist
}

pub fn incidenceGraphName(igs: *IncidenceGraphStore, ig: *const IncidenceGraph) ?[:0]const u8 {
    for (igs.incidence_graphs.keys(), igs.incidence_graphs.values()) |name, ig_ptr| {
        if (ig_ptr == ig) {
            return @ptrCast(name); // the name is a null-terminated string (dupeSentinel in registerIncidenceGraph)
        }
    }
    return null;
}

pub fn setIncidenceGraphStdData(
    igs: *IncidenceGraphStore,
    ig: *IncidenceGraph,
    data: IncidenceGraphStdData,
) void {
    const info = igs.incidence_graphs_info.getPtr(ig).?;
    switch (data) {
        inline else => |val, tag| {
            @field(info.std_datas, @tagName(tag)) = val;
        },
    }

    // dispatch call to listeners
    for (igs.listeners.items) |module| {
        module.incidenceGraphStdDataChanged(ig, data);
    }
}

pub fn menuBar(_: *IncidenceGraphStore) void {}

pub fn leftPanel(igs: *IncidenceGraphStore) void {
    assert(igs.selected_model.modelType() == .incidence_graph);

    const CreateDataTypes = union(enum) { bool: bool, u32: u32, f32: f32, Vec3f: Vec3f };
    const CreateDataTypesTag = std.meta.Tag(CreateDataTypes);
    const UiData = struct {
        var selected_incidence_graph_cell_type: IncidenceGraph.CellType = .vertex;
        var selected_data_type: CreateDataTypesTag = .f32;
        var data_name_buf: [32]u8 = @splat(0);
    };

    const style = c.ImGui_GetStyle();

    c.ImGui_PushItemWidth(c.ImGui_GetWindowWidth() - style.*.ItemSpacing.x * 2);
    defer c.ImGui_PopItemWidth();

    const ig = igs.selected_model.incidence_graph;

    if (c.ImGui_BeginTable("CellStats", 2, c.ImGuiTableFlags_Borders | c.ImGuiTableFlags_RowBg)) {
        defer c.ImGui_EndTable();

        c.ImGui_TableSetupColumn("CellType", c.ImGuiTableColumnFlags_WidthStretch);
        c.ImGui_TableSetupColumn("Count", c.ImGuiTableColumnFlags_WidthFixed);
        // c.ImGui_TableSetupColumn("ContainerDensity", c.ImGuiTableColumnFlags_WidthFixed);
        c.ImGui_TableHeadersRow();

        inline for ([_]IncidenceGraph.CellType{ .vertex, .edge, .face }) |cell_type| {
            var buf_name: [32]u8 = undefined;
            var buf_count: [16]u8 = undefined;
            // var buf_density: [16]u8 = undefined;

            const cells = std.fmt.bufPrintSentinel(&buf_name, "{s}", .{@tagName(cell_type)}, 0) catch "";
            const count = std.fmt.bufPrintSentinel(&buf_count, "{d}", .{ig.nbCells(cell_type)}, 0) catch "";
            // const density = std.fmt.bufPrintSentinel(&buf_density, "{d:.1}%", .{ig.dataContainerPtr(cell_type).density() * 100}, 0) catch "";

            c.ImGui_TableNextRow();
            _ = c.ImGui_TableNextColumn();
            c.ImGui_Text(cells.ptr);
            _ = c.ImGui_TableNextColumn();
            c.ImGui_Text(count.ptr);
            // _ = c.ImGui_TableNextColumn();
            // c.ImGui_Text(density.ptr);
        }
    }

    if (c.ImGui_ButtonEx("Create cell data", c.ImVec2{ .x = c.ImGui_GetContentRegionAvail().x, .y = 0.0 })) {
        _ = c.ImGui_OpenPopup("Create Cell Data", c.ImGuiPopupFlags_NoReopen);
    }
    if (c.ImGui_BeginPopupModal("Create Cell Data", 0, c.ImGuiWindowFlags_AlwaysAutoResize)) {
        defer c.ImGui_EndPopup();
        c.ImGui_PushItemWidth(c.ImGui_GetWindowWidth() - style.*.ItemSpacing.x * 2);
        defer c.ImGui_PopItemWidth();
        c.ImGui_Text("Cell type:");
        c.ImGui_PushID("cell type");
        if (imgui_utils.incidenceGraphCellTypeComboBox(UiData.selected_incidence_graph_cell_type)) |cell_type| {
            UiData.selected_incidence_graph_cell_type = cell_type;
        }
        c.ImGui_PopID();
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
            switch (UiData.selected_incidence_graph_cell_type) {
                inline else => |cell_type| {
                    switch (UiData.selected_data_type) {
                        inline else => |data_type| {
                            const data_name = std.mem.sliceTo(&UiData.data_name_buf, 0);
                            _ = ig.addData(cell_type, @FieldType(CreateDataTypes, @tagName(data_type)), data_name) catch |err| {
                                zgp_log.err("Error adding {s} ({s}: {s}) data: {}", .{ data_name, @tagName(cell_type), @tagName(data_type), err });
                            };
                            UiData.data_name_buf = @splat(0);
                        },
                    }
                },
            }
        }
    }

    {
        c.ImGui_PushStyleColor(c.ImGuiCol_Button, c.IM_COL32(255, 128, 128, 200));
        c.ImGui_PushStyleColor(c.ImGuiCol_ButtonHovered, c.IM_COL32(255, 128, 128, 255));
        c.ImGui_PushStyleColor(c.ImGuiCol_ButtonActive, c.IM_COL32(255, 128, 128, 128));
        if (c.ImGui_ButtonEx(c.ICON_FA_TRASH ++ " Delete", c.ImVec2{ .x = c.ImGui_GetContentRegionAvail().x, .y = 0.0 })) {
            igs.destroyIncidenceGraph(ig);
        }
        c.ImGui_PopStyleColorEx(3);
    }
}

// TODO: put the IO code in a separate module

pub fn loadIncidenceGraphFromFile(igs: *IncidenceGraphStore, filename: []const u8) !*IncidenceGraph {
    const ig = try igs.createIncidenceGraph(filename);
    // read the file and fill the incidence graph
    return ig;
}
