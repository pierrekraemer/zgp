const std = @import("std");
const gl = @import("gl");
const c = @import("c");

const PointCloudStore = @import("../models/PointCloudStore.zig");
const PointCloud = @import("../models/point/PointCloud.zig");

const SurfaceMeshStore = @import("../models/SurfaceMeshStore.zig");
const SurfaceMesh = @import("../models/surface/SurfaceMesh.zig");

const IncidenceGraphStore = @import("../models/IncidenceGraphStore.zig");
const IncidenceGraph = @import("../models/incidenceGraph/IncidenceGraph.zig");

const Data = @import("../utils/data.zig").Data;

const imgui_log = std.log.scoped(.imgui);

// const icons_glyph_ranges = [_]c.ImWchar{ c.ICON_MIN_FA, c.ICON_MAX_FA, 0 };

/// Resolve a font filename relative to `SDL_GetBasePath()` (`../share/zgp/fonts/<name>`),
/// falling back to `src/ui/<name>` (for `zig build run`, which executes from `.zig-cache`).
fn resolveFontPath(buf: []u8, filename: []const u8) ?[:0]const u8 {
    if (c.SDL_GetBasePath()) |base_ptr| {
        const base_path = std.mem.span(base_ptr);
        if (std.fmt.bufPrintSentinel(buf, "{s}../share/zgp/fonts/{s}", .{ base_path, filename }, 0)) |path| {
            if (c.SDL_GetPathInfo(path.ptr, null)) {
                return path;
            }
        } else |_| {}
    }
    if (std.fmt.bufPrintSentinel(buf, "src/ui/{s}", .{filename}, 0)) |fallback| {
        if (c.SDL_GetPathInfo(fallback.ptr, null)) {
            return fallback;
        }
    } else |_| {}
    imgui_log.err("Could not find font file '{s}'", .{filename});
    return null;
}

pub fn init(sdl_window: *c.SDL_Window, gl_context: c.SDL_GLContext) void {
    _ = c.CIMGUI_CHECKVERSION();
    _ = c.ImGui_CreateContext(null);
    c.ImGui_StyleColorsDark(null);

    const font_size: f32 = 16.0;

    const imstyle = c.ImGui_GetStyle();
    imstyle.*.FontSizeBase = font_size;
    imstyle.*.SeparatorTextAlign = c.ImVec2{ .x = 1.0, .y = 0.0 };
    imstyle.*.FrameRounding = 2;
    imstyle.*.WindowPadding = c.ImVec2{ .x = 4.0, .y = 4.0 };
    imstyle.*.FramePadding = c.ImVec2{ .x = 4.0, .y = 2.0 };
    imstyle.*.ItemSpacing = c.ImVec2{ .x = 6.0, .y = 2.0 };
    imstyle.*.CellPadding = c.ImVec2{ .x = 4.0, .y = 1.0 };

    const imio = c.ImGui_GetIO();
    imio.*.ConfigFlags = c.ImGuiConfigFlags_NavEnableKeyboard | c.ImGuiConfigFlags_DockingEnable | c.ImGuiConfigFlags_ViewportsEnable;

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;

    // _ = c.ImFontAtlas_AddFontDefaultVector(imio.*.Fonts, null);
    if (resolveFontPath(&path_buf, "DroidSans.ttf")) |path| {
        _ = c.ImFontAtlas_AddFontFromFileTTF(imio.*.Fonts, path.ptr, font_size, null, null);
    }
    var font_config: c.ImFontConfig = .{
        .Name = @import("std").mem.zeroes([40]u8),
        .FontData = null,
        .FontDataSize = 0,
        .FontDataOwnedByAtlas = false,
        .MergeMode = false,
        .PixelSnapH = false,
        .OversampleH = 0,
        .OversampleV = 0,
        .EllipsisChar = 0,
        .SizePixels = 0,
        .GlyphRanges = null,
        .GlyphExcludeRanges = null,
        .GlyphOffset = @import("std").mem.zeroes(c.ImVec2),
        .GlyphMinAdvanceX = 0,
        .GlyphMaxAdvanceX = 0,
        .GlyphExtraAdvanceX = 0,
        .FontNo = 0,
        .FontLoaderFlags = 0,
        .RasterizerMultiply = 0,
        .RasterizerDensity = 0,
        .ExtraSizeScale = 0,
        .Flags = 0,
        .DstFont = null,
        .FontLoader = null,
        .FontLoaderData = null,
        .PixelSnapV = false,
    };
    font_config.MergeMode = true;
    font_config.SizePixels = font_size;
    font_config.GlyphMinAdvanceX = font_size;
    font_config.GlyphMaxAdvanceX = font_size;
    font_config.RasterizerMultiply = 1.0;
    font_config.RasterizerDensity = 1.0;
    font_config.ExtraSizeScale = 1.0;
    if (resolveFontPath(&path_buf, "fa-regular-400.ttf")) |path| {
        _ = c.ImFontAtlas_AddFontFromFileTTF(imio.*.Fonts, path.ptr, font_size, &font_config, null);
    }
    if (resolveFontPath(&path_buf, "fa-solid-900.ttf")) |path| {
        _ = c.ImFontAtlas_AddFontFromFileTTF(imio.*.Fonts, path.ptr, font_size, &font_config, null);
    }

    const shader_version = switch (gl.info.api) {
        .gl => (
            \\#version 410 core
            \\
        ),
        .gles, .glsc => (
            \\#version 300 es
            \\
        ),
    };

    _ = c.cImGui_ImplSDL3_InitForOpenGL(sdl_window, gl_context);
    _ = c.cImGui_ImplOpenGL3_InitEx(shader_version);
}

pub fn deinit() void {
    c.cImGui_ImplOpenGL3_Shutdown();
    c.cImGui_ImplSDL3_Shutdown();
    c.ImGui_DestroyContext(null);
}

pub fn tooltip(text: []const u8) void {
    if (c.ImGui_BeginItemTooltip()) {
        c.ImGui_PushTextWrapPos(c.ImGui_GetFontSize() * 35.0);
        c.ImGui_TextUnformatted(text.ptr);
        c.ImGui_PopTextWrapPos();
        c.ImGui_EndTooltip();
    }
}

fn formatScalar(buf: []u8, value: f32) []const u8 {
    const abs = @abs(value);
    if (abs != 0.0 and (abs < 1e-3 or abs >= 1e4)) {
        return std.fmt.bufPrint(buf, "{e:.3}", .{value}) catch "?";
    }
    return std.fmt.bufPrint(buf, "{d:.4}", .{value}) catch "?";
}

pub fn scalarRangeText(min: f32, max: f32) void {
    if (min > max) {
        c.ImGui_TextDisabled("Range: no finite values");
        return;
    }
    var min_buf: [32]u8 = undefined;
    var max_buf: [32]u8 = undefined;
    var buf: [96]u8 = undefined;
    const min_str = formatScalar(&min_buf, min);
    const max_str = formatScalar(&max_buf, max);
    const text = std.fmt.bufPrintSentinel(&buf, "Range: [{s}, {s}]", .{ min_str, max_str }, 0) catch return;
    c.ImGui_TextDisabled(text.ptr);
}

// pub fn addDataButton(
//     id: []const u8,
//     button_text: []const u8,
//     data_name: []u8,
// ) bool {
//     c.ImGui_PushID(id.ptr);
//     defer c.ImGui_PopID();
//     if (c.ImGui_Button("+")) {
//         c.ImGui_OpenPopup("add_data_popup", c.ImGuiPopupFlags_NoReopen);
//     }
//     if (c.ImGui_BeginPopup("add_data_popup", 0)) {
//         defer c.ImGui_EndPopup();
//         _ = c.ImGui_InputText(
//             "name",
//             data_name.ptr,
//             data_name.len,
//             c.ImGuiInputTextFlags_CharsNoBlank,
//         );
//         if (c.ImGui_Button(button_text.ptr)) {
//             c.ImGui_CloseCurrentPopup();
//             return true;
//         }
//     }
//     return false;
// }

pub fn SelectionResult(comptime T: type) type {
    return union(enum) {
        unchanged,
        cleared,
        changed: T,
    };
}

pub fn pointCloudListBox(
    pc_store: *const PointCloudStore,
    height: f32,
) SelectionResult(*PointCloud) {
    if (c.ImGui_BeginListBox("##Point Clouds", c.ImVec2{ .x = 0, .y = height })) {
        defer c.ImGui_EndListBox();
        var pc_it = pc_store.point_clouds.iterator();
        while (pc_it.next()) |entry| {
            const pc = entry.value_ptr.*;
            const name = entry.key_ptr.*;
            const is_selected = pc_store.selected_model.modelType() == .point_cloud and pc_store.selected_model.point_cloud == pc;
            if (c.ImGui_SelectableEx(name.ptr, is_selected, 0, c.ImVec2{ .x = 0, .y = 0 })) {
                if (!is_selected) {
                    return .{ .changed = pc }; // only return if it was not previously selected
                } else {
                    return .cleared; // clicking on the currently selected item clears the selection
                }
            }
            if (is_selected) {
                c.ImGui_SetItemDefaultFocus();
            }
        }
    }
    return .unchanged;
}

pub fn pointCloudDataComboBox(
    point_cloud: *const PointCloud,
    comptime T: type,
    selected_data: ?PointCloud.PointData(T),
) SelectionResult(PointCloud.PointData(T)) {
    if (c.ImGui_BeginCombo("", if (selected_data) |data| data.name().ptr else "-- none --", 0)) {
        defer c.ImGui_EndCombo();
        const is_none_selected = selected_data == null;
        if (c.ImGui_SelectableEx("-- none --", is_none_selected, 0, c.ImVec2{ .x = 0, .y = 0 })) {
            return .cleared;
        }
        if (is_none_selected) {
            c.ImGui_SetItemDefaultFocus();
        }

        var data_it = point_cloud.point_data.typedDataIterator(T);
        while (data_it.next()) |data| {
            const is_selected = if (selected_data) |sd| sd.data == data else false;
            if (c.ImGui_SelectableEx(data.data_gen.name.ptr, is_selected, 0, c.ImVec2{ .x = 0, .y = 0 })) {
                return .{ .changed = .{ .data = data } };
            }
            if (is_selected) {
                c.ImGui_SetItemDefaultFocus();
            }
        }
    }
    return .unchanged;
}

pub fn surfaceMeshListBox(
    sm_store: *const SurfaceMeshStore,
    height: f32,
) SelectionResult(*SurfaceMesh) {
    if (c.ImGui_BeginListBox("##Surface Meshes", c.ImVec2{ .x = 0, .y = height })) {
        defer c.ImGui_EndListBox();
        var sm_it = sm_store.surface_meshes.iterator();
        while (sm_it.next()) |entry| {
            const sm = entry.value_ptr.*;
            const name = entry.key_ptr.*;
            const is_selected = sm_store.selected_model.modelType() == .surface_mesh and sm_store.selected_model.surface_mesh == sm;
            if (c.ImGui_SelectableEx(name.ptr, is_selected, 0, c.ImVec2{ .x = 0, .y = 0 })) {
                if (!is_selected) {
                    return .{ .changed = sm }; // only return if it was not previously selected
                } else {
                    return .cleared; // clicking on the currently selected item clears the selection
                }
            }
            if (is_selected) {
                c.ImGui_SetItemDefaultFocus();
            }
        }
    }
    return .unchanged;
}

pub fn surfaceMeshCellDataComboBox(
    surface_mesh: *const SurfaceMesh,
    comptime cell_type: SurfaceMesh.CellType,
    comptime T: type,
    selected_data: ?SurfaceMesh.CellData(cell_type, T),
) SelectionResult(SurfaceMesh.CellData(cell_type, T)) {
    if (c.ImGui_BeginCombo("", if (selected_data) |data| data.name().ptr else "-- none --", 0)) {
        defer c.ImGui_EndCombo();
        const is_none_selected = selected_data == null;
        if (c.ImGui_SelectableEx("-- none --", is_none_selected, 0, c.ImVec2{ .x = 0, .y = 0 })) {
            return .cleared;
        }
        if (is_none_selected) {
            c.ImGui_SetItemDefaultFocus();
        }

        var data_container = surface_mesh.dataContainerPtr(cell_type);
        var data_it = data_container.typedDataIterator(T);
        while (data_it.next()) |data| {
            const is_selected = if (selected_data) |sd| sd.data == data else false;
            if (c.ImGui_SelectableEx(data.data_gen.name.ptr, is_selected, 0, c.ImVec2{ .x = 0, .y = 0 })) {
                return .{ .changed = .{ .data = data } };
            }
            if (is_selected) {
                c.ImGui_SetItemDefaultFocus();
            }
        }
    }
    return .unchanged;
}

pub fn surfaceMeshCellSetComboBox(
    surface_mesh: *const SurfaceMesh,
    comptime cell_type: SurfaceMesh.CellType,
    selected_cell_set: ?*SurfaceMesh.CellSet(cell_type),
) SelectionResult(*SurfaceMesh.CellSet(cell_type)) {
    if (c.ImGui_BeginCombo("", if (selected_cell_set) |cell_set| cell_set.cell_set_gen.name.ptr else "-- none --", 0)) {
        defer c.ImGui_EndCombo();
        const is_none_selected = selected_cell_set == null;
        if (c.ImGui_SelectableEx("-- none --", is_none_selected, 0, c.ImVec2{ .x = 0, .y = 0 })) {
            return .cleared;
        }
        if (is_none_selected) {
            c.ImGui_SetItemDefaultFocus();
        }

        const cell_sets = surface_mesh.cellSetContainerPtr(cell_type);
        var cell_set_it = cell_sets.valueIterator();
        while (cell_set_it.next()) |cell_set| {
            const is_selected = if (selected_cell_set) |scs| scs == cell_set else false;
            if (c.ImGui_SelectableEx(cell_set.cell_set_gen.name.ptr, is_selected, 0, c.ImVec2{ .x = 0, .y = 0 })) {
                return .{ .changed = cell_set };
            }
            if (is_selected) {
                c.ImGui_SetItemDefaultFocus();
            }
        }
    }
    return .unchanged;
}

pub fn surfaceMeshCellTypeComboBox(
    selected_cell_type: SurfaceMesh.CellType,
) ?SurfaceMesh.CellType {
    if (c.ImGui_BeginCombo("", @tagName(selected_cell_type), 0)) {
        defer c.ImGui_EndCombo();
        const cell_types_enum = @typeInfo(SurfaceMesh.CellType).@"enum";
        inline for (cell_types_enum.field_names, cell_types_enum.field_values) |cell_type_name, cell_type_value| {
            const is_selected = @backingInt(selected_cell_type) == cell_type_value;
            if (c.ImGui_SelectableEx(cell_type_name, is_selected, 0, c.ImVec2{ .x = 0, .y = 0 })) {
                return @fromBackingInt(cell_type_value);
            }
            if (is_selected) {
                c.ImGui_SetItemDefaultFocus();
            }
        }
    }
    return null;
}

pub fn incidenceGraphListBox(
    ig_store: *const IncidenceGraphStore,
    height: f32,
) SelectionResult(*IncidenceGraph) {
    if (c.ImGui_BeginListBox("##Incidence Graphs", c.ImVec2{ .x = 0, .y = height })) {
        defer c.ImGui_EndListBox();
        var ig_it = ig_store.incidence_graphs.iterator();
        while (ig_it.next()) |entry| {
            const ig = entry.value_ptr.*;
            const name = entry.key_ptr.*;
            const is_selected = ig_store.selected_model.modelType() == .incidence_graph and ig_store.selected_model.incidence_graph == ig;
            if (c.ImGui_SelectableEx(name.ptr, is_selected, 0, c.ImVec2{ .x = 0, .y = 0 })) {
                if (!is_selected) {
                    return .{ .changed = ig }; // only return if it was not previously selected
                } else {
                    return .cleared; // clicking on the currently selected item clears the selection
                }
            }
            if (is_selected) {
                c.ImGui_SetItemDefaultFocus();
            }
        }
    }
    return .unchanged;
}

pub fn incidenceGraphCellDataComboBox(
    incidence_graph: *const IncidenceGraph,
    comptime cell_type: IncidenceGraph.CellType,
    comptime T: type,
    selected_data: ?IncidenceGraph.CellData(cell_type, T),
) SelectionResult(IncidenceGraph.CellData(cell_type, T)) {
    if (c.ImGui_BeginCombo("", if (selected_data) |data| data.name().ptr else "-- none --", 0)) {
        defer c.ImGui_EndCombo();
        const is_none_selected = selected_data == null;
        if (c.ImGui_SelectableEx("-- none --", is_none_selected, 0, c.ImVec2{ .x = 0, .y = 0 })) {
            return .cleared;
        }
        if (is_none_selected) {
            c.ImGui_SetItemDefaultFocus();
        }

        var data_container = incidence_graph.dataContainerPtr(cell_type);
        var data_it = data_container.typedDataIterator(T);
        while (data_it.next()) |data| {
            const is_selected = if (selected_data) |sd| sd.data == data else false;
            if (c.ImGui_SelectableEx(data.data_gen.name.ptr, is_selected, 0, c.ImVec2{ .x = 0, .y = 0 })) {
                return .{ .changed = .{ .data = data } };
            }
            if (is_selected) {
                c.ImGui_SetItemDefaultFocus();
            }
        }
    }
    return .unchanged;
}

pub fn incidenceGraphCellTypeComboBox(
    selected_cell_type: IncidenceGraph.CellType,
) ?IncidenceGraph.CellType {
    if (c.ImGui_BeginCombo("", @tagName(selected_cell_type), 0)) {
        defer c.ImGui_EndCombo();
        const cell_types_enum = @typeInfo(IncidenceGraph.CellType).@"enum";
        inline for (cell_types_enum.field_names, cell_types_enum.field_values) |cell_type_name, cell_type_value| {
            const is_selected = @backingInt(selected_cell_type) == cell_type_value;
            if (c.ImGui_SelectableEx(cell_type_name, is_selected, 0, c.ImVec2{ .x = 0, .y = 0 })) {
                return @fromBackingInt(cell_type_value);
            }
            if (is_selected) {
                c.ImGui_SetItemDefaultFocus();
            }
        }
    }
    return null;
}
