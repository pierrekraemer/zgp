const std = @import("std");
const c = @import("c");
const zgp_log = std.log.scoped(.zgp);

const zstbi = @import("zstbi");

pub const AnyImage = union(enum) {
    png: Image(u8),
    exr: Image(f32),

    pub fn initFromFile(filename: [:0]const u8, allocator: std.mem.Allocator) !AnyImage {
        const extension = std.fs.path.extension(filename);
        if (std.mem.eql(u8, extension, ".png")) {
            return loadPNG(filename, allocator);
        } else if (std.mem.eql(u8, extension, ".exr")) {
            return loadEXR(filename);
        }
        zgp_log.err("Error: file format not supported", .{});
        return FileOpenError.FormatNotSupported;
    }

    pub fn deinit(self: *AnyImage, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .png => |*image| image.deinit(allocator),
            .exr => |*image| image.deinit(allocator),
        }
    }
};

pub fn Image(comptime T: type) type {
    return struct {
        height: u32 = 0,
        width: u32 = 0,
        bytes_per_component: u32 = 0,
        data: ?[]T = null,

        pub fn deinit(self: *Image(T), allocator: std.mem.Allocator) void {
            if (self.data) |data| allocator.free(data);
        }
    };
}

const FileOpenError = error{
    FormatNotSupported,
};

fn loadEXR(filename: [:0]const u8) AnyImage {
    var img: Image(f32) = .{};
    c.loadExr(
        filename.ptr,
        @ptrCast(&img.width),
        @ptrCast(&img.height),
        @ptrCast(&img.data),
    );
    return .{ .exr = img };
}

fn loadPNG(filename: [:0]const u8, allocator: std.mem.Allocator) !AnyImage {
    var stb_image = try zstbi.Image.loadFromFile(filename, 3);
    defer stb_image.deinit();
    const img: Image(u8) = .{
        .height = stb_image.height,
        .width = stb_image.width,
        .bytes_per_component = stb_image.bytes_per_component,
        .data = try allocator.dupe(u8, stb_image.data),
    };
    return .{ .png = img };
}
