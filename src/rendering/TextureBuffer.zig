const TextureBuffer = @This();

const gl = @import("gl");

texture_index: c_uint = 0,

pub fn init() TextureBuffer {
    var t: TextureBuffer = .{};
    gl.GenTextures(1, (&t.texture_index)[0..1]);
    return t;
}

pub fn bindBufferToShader(t: *const TextureBuffer, texture_unit: u32, src_buffer: u32, internal_format: u32) void {
    gl.ActiveTexture(gl.TEXTURE0 + texture_unit);
    gl.BindTexture(gl.TEXTURE_BUFFER, t.texture_index);
    gl.TexBuffer(gl.TEXTURE_BUFFER, internal_format, src_buffer);
}

pub fn deinit(t: *TextureBuffer) void {
    if (t.texture_index != 0) {
        gl.DeleteTextures(1, (&t.texture_index)[0..1]);
        t.texture_index = 0;
    }
}
