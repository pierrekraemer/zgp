const IBO = @This();

const std = @import("std");
const gl = @import("gl");

const type_utils = @import("../utils/types.zig");

const PointCloud = @import("../models/point/PointCloud.zig");
const SurfaceMesh = @import("../models/surface/SurfaceMesh.zig");
const IncidenceGraph = @import("../models/incidenceGraph/IncidenceGraph.zig");

const Primitive = enum {
    points,
    lines,
    triangles,
};

pub const Lazy = struct {
    ibo: ?IBO = null,
    dirty: bool = true,

    pub fn deinit(self: *Lazy) void {
        if (self.ibo) |*ibo| {
            ibo.deinit();
        }
        self.ibo = null;
        self.dirty = true;
    }
};

// this buffer stores the vertex indices of the primitives to render
// (1 index per point, 2 indices per line, 3 indices per triangle, etc.)
index: c_uint = 0,
nb_indices: usize = 0,
allocated_bytes: usize = 0,

primitive: Primitive = undefined,

// for primitives that are not vertices (line, triangle),
// this buffer stores the cell index corresponding to each primitive in the order they appear in the index buffer
// (e.g. for line primitives, it stores the edge index corresponding to each pair of vertex indices in the index buffer,
// for triangle primitives it stores the face index corresponding to each triplet of vertex indices in the index buffer, etc.),
// so that data associated to the cell corresponding to a primitive can be accessed in the shader via PrimitiveID and a texture buffer
cell_index_buffer_index: c_uint = 0,
cell_index_buffer_nb_indices: usize = 0,
cell_index_buffer_allocated_bytes: usize = 0,

pub fn init() IBO {
    var i: IBO = .{};
    gl.GenBuffers(1, (&i.index)[0..1]);
    gl.GenBuffers(1, (&i.cell_index_buffer_index)[0..1]);
    return i;
}

pub fn deinit(i: *IBO) void {
    if (i.index != 0) {
        gl.DeleteBuffers(1, (&i.index)[0..1]);
        i.index = 0;
        i.nb_indices = 0;
        i.allocated_bytes = 0;
    }
    if (i.cell_index_buffer_index != 0) {
        gl.DeleteBuffers(1, (&i.cell_index_buffer_index)[0..1]);
        i.cell_index_buffer_index = 0;
        i.cell_index_buffer_nb_indices = 0;
        i.cell_index_buffer_allocated_bytes = 0;
    }
}

pub fn fillFromIndexSlice(i: *IBO, indices: []const u32, cell_indices: []const u32) void {
    i.nb_indices = indices.len;
    i.cell_index_buffer_nb_indices = cell_indices.len;

    const index_bytes = indices.len * @sizeOf(u32);
    if (index_bytes > 0) {
        gl.BindBuffer(gl.ELEMENT_ARRAY_BUFFER, i.index);
        if (index_bytes <= i.allocated_bytes) {
            gl.BufferSubData(gl.ELEMENT_ARRAY_BUFFER, 0, @intCast(index_bytes), indices.ptr);
        } else {
            gl.BufferData(gl.ELEMENT_ARRAY_BUFFER, @intCast(index_bytes), indices.ptr, gl.STATIC_DRAW);
            i.allocated_bytes = index_bytes;
        }
    }

    const cell_index_bytes = cell_indices.len * @sizeOf(u32);
    if (cell_index_bytes > 0) {
        gl.BindBuffer(gl.ELEMENT_ARRAY_BUFFER, i.cell_index_buffer_index);
        if (cell_index_bytes <= i.cell_index_buffer_allocated_bytes) {
            gl.BufferSubData(gl.ELEMENT_ARRAY_BUFFER, 0, @intCast(cell_index_bytes), cell_indices.ptr);
        } else {
            gl.BufferData(gl.ELEMENT_ARRAY_BUFFER, @intCast(cell_index_bytes), cell_indices.ptr, gl.STATIC_DRAW);
            i.cell_index_buffer_allocated_bytes = cell_index_bytes;
        }
    }

    if (index_bytes > 0 or cell_index_bytes > 0) {
        gl.BindBuffer(gl.ELEMENT_ARRAY_BUFFER, 0);
    }
}

// TODO: PointCloud, SurfaceMesh & IncidenceGraph types should not really be here

pub fn fillFromPointCloud(i: *IBO, pc: *PointCloud, allocator: std.mem.Allocator) !void {
    i.primitive = .points;
    const nb_points = pc.nbPoints();
    if (nb_points == 0) {
        i.fillFromIndexSlice(&.{}, &.{});
        return;
    }
    var indices = try std.ArrayList(u32).initCapacity(allocator, nb_points);
    defer indices.deinit(allocator);
    var p_it = pc.pointIterator();
    while (p_it.next()) |p| {
        try indices.append(allocator, p);
    }
    i.fillFromIndexSlice(indices.items, &.{});
}

pub fn fillFromSurfaceMeshCellSlice(i: *IBO, sm: *SurfaceMesh, cells: anytype, allocator: std.mem.Allocator) !void {
    const cell_type = type_utils.collectionElementType(@TypeOf(cells)).CellType;
    i.primitive = switch (cell_type) {
        .vertex => .points,
        .edge => .lines,
        .face => .triangles,
        else => unreachable,
    };
    if (cells.len == 0) {
        i.fillFromIndexSlice(&.{}, &.{});
        return;
    }
    var indices = try std.ArrayList(u32).initCapacity(allocator, switch (cell_type) {
        .vertex => cells.len,
        .edge => cells.len * 2,
        .face => cells.len * 3, // TODO: this assumes all faces are triangles
        else => unreachable,
    });
    defer indices.deinit(allocator);
    var cell_indices: std.ArrayList(u32) = try std.ArrayList(u32).initCapacity(allocator, if (cell_type == .vertex) 0 else cells.len);
    defer cell_indices.deinit(allocator);
    switch (cell_type) {
        .vertex => {
            for (cells) |v| {
                try indices.append(allocator, v.index);
            }
        },
        .edge => {
            for (cells) |e| {
                const d = sm.dart(e);
                try indices.append(allocator, sm.vertex(d).index);
                try indices.append(allocator, sm.vertex(sm.phi1(d)).index);
                // line primitive is associated to its edge index
                try cell_indices.append(allocator, e.index);
            }
        },
        .face => {
            for (cells) |f| {
                // TODO: should perform ear-triangulation on polygonal faces instead of just a triangle fan
                var dart_it = sm.faceDartIterator(sm.dart(f));
                const dart_start = dart_it.next() orelse continue;
                const start_v = sm.vertex(dart_start);
                var dart_v1 = dart_it.next() orelse continue;
                var v1 = sm.vertex(dart_v1);
                while (dart_it.next()) |dart_v2| {
                    const v2 = sm.vertex(dart_v2);
                    try indices.append(allocator, start_v.index);
                    try indices.append(allocator, v1.index);
                    try indices.append(allocator, v2.index);
                    // triangle primitive is associated to its face index
                    // (for polygonal faces, multiple triangle primitives are associated to the same face index)
                    try cell_indices.append(allocator, f.index);
                    dart_v1 = dart_v2;
                    v1 = v2;
                }
            }
        },
        else => unreachable,
    }
    i.fillFromIndexSlice(indices.items, cell_indices.items);
}

pub fn fillFromSurfaceMesh(i: *IBO, sm: *SurfaceMesh, comptime cell_type: SurfaceMesh.CellType, allocator: std.mem.Allocator) !void {
    i.primitive = switch (cell_type) {
        .vertex => .points,
        .edge => .lines,
        .face => .triangles,
        else => unreachable,
    };
    const nb_cells = sm.nbCells(cell_type);
    if (nb_cells == 0) {
        i.fillFromIndexSlice(&.{}, &.{});
        return;
    }
    var indices: std.ArrayList(u32) = try .initCapacity(allocator, switch (cell_type) {
        .vertex => nb_cells,
        .edge => nb_cells * 2,
        .face => nb_cells * 3, // TODO: this assumes all faces are triangles
        else => unreachable,
    });
    defer indices.deinit(allocator);
    var cell_indices: std.ArrayList(u32) = try .initCapacity(allocator, if (cell_type == .vertex) 0 else nb_cells);
    defer cell_indices.deinit(allocator);
    switch (cell_type) {
        .vertex => {
            var v_it = sm.vertexIterator();
            while (v_it.next()) |v| {
                try indices.append(allocator, v.index);
            }
        },
        .edge => {
            var e_it = sm.edgeIterator();
            while (e_it.next()) |e| {
                const d = sm.dart(e);
                try indices.append(allocator, sm.vertex(d).index);
                try indices.append(allocator, sm.vertex(sm.phi1(d)).index);
                // line primitive is associated to its edge index
                try cell_indices.append(allocator, e.index);
            }
        },
        .face => {
            var f_it = sm.faceIterator();
            while (f_it.next()) |f| {
                // TODO: should perform ear-triangulation on polygonal faces instead of just a triangle fan
                var dart_it = sm.faceDartIterator(sm.dart(f));
                const dart_start = dart_it.next() orelse continue;
                const start_v = sm.vertex(dart_start);
                var dart_v1 = dart_it.next() orelse continue;
                var v1 = sm.vertex(dart_v1);
                while (dart_it.next()) |dart_v2| {
                    const v2 = sm.vertex(dart_v2);
                    try indices.append(allocator, start_v.index);
                    try indices.append(allocator, v1.index);
                    try indices.append(allocator, v2.index);
                    // triangle primitive is associated to its face index
                    // (for polygonal faces, multiple triangle primitives are associated to the same face index)
                    try cell_indices.append(allocator, f.index);
                    dart_v1 = dart_v2;
                    v1 = v2;
                }
            }
        },
        else => unreachable,
    }
    i.fillFromIndexSlice(indices.items, cell_indices.items);
}

pub fn fillFromSurfaceMeshBoundary(i: *IBO, sm: *SurfaceMesh, allocator: std.mem.Allocator) !void {
    i.primitive = .lines;
    if (sm.nb_boundary_darts == 0) {
        i.fillFromIndexSlice(&.{}, &.{});
        return;
    }
    var indices: std.ArrayList(u32) = try .initCapacity(allocator, sm.nb_boundary_darts * 2);
    defer indices.deinit(allocator);
    var cell_indices: std.ArrayList(u32) = try .initCapacity(allocator, sm.nb_boundary_darts);
    defer cell_indices.deinit(allocator);
    var dm: SurfaceMesh.DartMarker = try .init(sm);
    defer dm.deinit();
    var it = sm.dartIterator();
    while (it.next()) |d| {
        if (dm.isMarked(d)) continue;
        if (sm.isBoundaryDart(d)) {
            var dart_it = sm.faceDartIterator(d);
            while (dart_it.next()) |bd| {
                dm.mark(bd);
                try indices.append(allocator, sm.vertex(bd).index);
                try indices.append(allocator, sm.vertex(sm.phi1(bd)).index);
                // boundary line primitive is associated to its edge index
                try cell_indices.append(allocator, sm.edge(bd).index);
            }
        }
    }
    i.fillFromIndexSlice(indices.items, cell_indices.items);
}

pub fn fillFromIncidenceGraph(i: *IBO, ig: *IncidenceGraph, comptime cell_type: IncidenceGraph.CellType, allocator: std.mem.Allocator) !void {
    i.primitive = switch (cell_type) {
        .vertex => .points,
        .edge => .lines,
        .face => .triangles,
    };
    const nb_cells = ig.nbCells(cell_type);
    if (nb_cells == 0) {
        i.fillFromIndexSlice(&.{}, &.{});
        return;
    }
    var indices = try std.ArrayList(u32).initCapacity(allocator, switch (cell_type) {
        .vertex => nb_cells,
        .edge => nb_cells * 2,
        .face => nb_cells * 3, // TODO: this assumes all faces are triangles
    });
    defer indices.deinit(allocator);
    var cell_indices: std.ArrayList(u32) = try std.ArrayList(u32).initCapacity(allocator, if (cell_type == .vertex) 0 else nb_cells);
    defer cell_indices.deinit(allocator);
    switch (cell_type) {
        .vertex => {
            var v_it = ig.vertexIterator();
            while (v_it.next()) |v| {
                try indices.append(allocator, v.index);
            }
        },
        .edge => {
            var e_it = ig.edgeIterator();
            while (e_it.next()) |e| {
                const e_idx = e.index;
                const iv = ig.edge_incident_vertices.value(e_idx);
                try indices.append(allocator, iv[0].index);
                try indices.append(allocator, iv[1].index);
                // line primitive is associated to its edge index
                try cell_indices.append(allocator, e_idx);
            }
        },
        .face => {
            var f_it = ig.faceIterator();
            while (f_it.next()) |f| {
                // TODO: should perform ear-triangulation on polygonal faces instead of just a triangle fan
                const f_idx = f.index;
                const ie = ig.face_incident_edges.value(f_idx);
                if (ie.items.len < 3) continue;
                const ie_dir = ig.face_incident_edges_dir.value(f_idx);
                const start_v = if (ie_dir.items[0]) ig.edge_incident_vertices.value(ie.items[0].index)[0] else ig.edge_incident_vertices.value(ie.items[0].index)[1];
                for (1..ie.items.len) |ie_idx| {
                    const v1 = if (ie_dir.items[ie_idx]) ig.edge_incident_vertices.value(ie.items[ie_idx].index)[0] else ig.edge_incident_vertices.value(ie.items[ie_idx].index)[1];
                    const v2 = if (ie_dir.items[ie_idx]) ig.edge_incident_vertices.value(ie.items[ie_idx].index)[1] else ig.edge_incident_vertices.value(ie.items[ie_idx].index)[0];
                    try indices.append(allocator, start_v.index);
                    try indices.append(allocator, v1.index);
                    try indices.append(allocator, v2.index);
                    // triangle primitive is associated to its face index
                    // (for polygonal faces, multiple triangle primitives are associated to the same face index)
                    try cell_indices.append(allocator, f_idx);
                }
            }
        },
    }
    i.fillFromIndexSlice(indices.items, cell_indices.items);
}
