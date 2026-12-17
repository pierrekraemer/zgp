const TextureBuffer = @This();

const std = @import("std");
const gl = @import("gl");

const SurfaceMesh = @import("../models/surface/SurfaceMesh.zig");
const vec = @import("../geometry/vec.zig");
const Vec3f = vec.Vec3f;
const Data = @import("../utils/data.zig").Data;

texture_index: c_uint = 0,
buffer_index: c_uint = 0,
own_buffer: bool = false,
buffer_bytes: usize = 0,

pub fn init() TextureBuffer {
    var t: TextureBuffer = .{};

    gl.GenTextures(1, (&t.texture_index)[0..1]);

    return t;
}

pub fn bufferMemoryAllocation(t: *TextureBuffer, size: usize, internal_format: u32) void {
    gl.GenBuffers(1, (&t.buffer_index)[0..1]);
    t.own_buffer = true;
    gl.BindBuffer(gl.TEXTURE_BUFFER, t.buffer_index);
    defer gl.BindBuffer(gl.TEXTURE_BUFFER, 0);
    t.buffer_bytes = size;
    gl.BufferData(gl.TEXTURE_BUFFER, @intCast(size), null, gl.DYNAMIC_DRAW);
    zeroBoundBuffer(t.buffer_bytes);
    gl.BindTexture(gl.TEXTURE_BUFFER, t.texture_index);
    defer gl.BindTexture(gl.TEXTURE_BUFFER, 0);
    gl.TexBuffer(gl.TEXTURE_BUFFER, internal_format, t.buffer_index);
}

pub fn clearBuffer(t: *TextureBuffer) void {
    gl.BindBuffer(gl.TEXTURE_BUFFER, t.buffer_index);
    defer gl.BindBuffer(gl.TEXTURE_BUFFER, 0);
    zeroBoundBuffer(t.buffer_bytes);
}

// OpenGL 4.1 has no glClearBufferData. Reuse a fixed zero block for both scalar and vector fields.
fn zeroBoundBuffer(size: usize) void {
    const zeros: [64 * 1024]u8 = @splat(0);
    var offset: usize = 0;
    while (offset < size) {
        const count = @min(zeros.len, size - offset);
        gl.BufferSubData(gl.TEXTURE_BUFFER, @intCast(offset), @intCast(count), &zeros);
        offset += count;
    }
}

pub fn updateTextureBufferObject(tbo: *TextureBuffer, index: usize, comptime T: type, value: T) void {
    const offset = index * @sizeOf(T);
    const size = @sizeOf(T);

    gl.BindBuffer(gl.TEXTURE_BUFFER, tbo.buffer_index);
    defer gl.BindBuffer(gl.TEXTURE_BUFFER, 0);

    gl.BufferSubData(gl.TEXTURE_BUFFER, @intCast(offset), @intCast(size), @ptrCast(&value));
}

pub fn updateFieldTBO(tbo: *TextureBuffer, cells: std.ArrayList(u32), samplesID_per_vertex: SurfaceMesh.VertexData(i32), field_datatype: type, field: SurfaceMesh.VertexData(field_datatype)) void {
    for (cells.items) |cell_index| {

        // we only care about cells which have a sample snapped to
        const value_sample_snapped_to_cell = samplesID_per_vertex.value(.{ .index = cell_index });
        if (value_sample_snapped_to_cell == -1) continue;
        tbo.updateTextureBufferObject(@intCast(value_sample_snapped_to_cell), field_datatype, field.value(.{ .index = cell_index }));
    }
}

pub fn bindBufferToShader(t: *TextureBuffer, texture_unit: u32, srcBuffer: u32, internalFormat: u32) void {
    t.buffer_index = srcBuffer;
    gl.ActiveTexture(gl.TEXTURE0 + texture_unit);
    gl.BindTexture(gl.TEXTURE_BUFFER, t.texture_index);
    gl.TexBuffer(gl.TEXTURE_BUFFER, internalFormat, srcBuffer);
}

pub fn deinit(t: *TextureBuffer) void {
    if (t.own_buffer and t.buffer_index != 0) {
        gl.DeleteBuffers(1, (&t.buffer_index)[0..1]);
        t.buffer_index = 0;
    }

    if (t.texture_index != 0) {
        gl.DeleteTextures(1, (&t.texture_index)[0..1]);
        t.texture_index = 0;
    }
}
