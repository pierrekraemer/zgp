const std = @import("std");
const assert = std.debug.assert;

const typeId = @import("types.zig").typeId;

const vec = @import("../geometry/vec.zig");
pub const invalid_index = std.math.maxInt(u32);

pub const DataGen = struct {
    name: []const u8,
    container: *DataContainer, // pointer to the DataContainer that owns this Data(T)
    type_id: *const anyopaque, // typeId of T in the Data(T)
    vtable: *const VTable,

    const VTable = struct {
        deinit: *const fn (data_gen: *DataGen) void,
        ensureSize: *const fn (data_gen: *DataGen, size: usize) anyerror!void,
        clearRetainingCapacity: *const fn (data_gen: *DataGen) void,
        clone: *const fn (data_gen: *const DataGen, name: []const u8, container: *DataContainer) anyerror!*DataGen,
    };

    pub fn deinit(data_gen: *DataGen) void {
        data_gen.vtable.deinit(data_gen);
    }
    pub fn ensureSize(data_gen: *DataGen, size: usize) !void {
        try data_gen.vtable.ensureSize(data_gen, size);
    }
    pub fn clearRetainingCapacity(data_gen: *DataGen) void {
        data_gen.vtable.clearRetainingCapacity(data_gen);
    }
    pub fn clone(data_gen: *const DataGen, name: []const u8, container: *DataContainer) !*DataGen {
        return try data_gen.vtable.clone(data_gen, name, container);
    }
};

pub fn Data(comptime T: type) type {
    return struct {
        const Self = @This();

        data_gen: DataGen,
        storage: std.ArrayList(T),

        pub fn init(self: *Self, name: []const u8, container: *DataContainer) void {
            self.data_gen = .{
                .name = name,
                .container = container,
                .type_id = typeId(T),
                .vtable = &.{
                    .deinit = deinit,
                    .ensureSize = ensureSize,
                    .clearRetainingCapacity = clearRetainingCapacity,
                    .clone = clone,
                },
            };
            self.storage = .empty;
        }

        /// Part of the DataGen interface.
        pub fn deinit(data_gen: *DataGen) void {
            const self: *Data(T) = @alignCast(@fieldParentPtr("data_gen", data_gen));
            self.storage.deinit(self.data_gen.container.allocator);
            self.data_gen.container.allocator.destroy(self); // created in DataContainer.addData
        }

        /// Part of the DataGen interface.
        pub fn ensureSize(data_gen: *DataGen, size: usize) !void {
            const self: *Data(T) = @alignCast(@fieldParentPtr("data_gen", data_gen));
            if (self.storage.items.len >= size) {
                return;
            }
            try self.storage.ensureTotalCapacity(self.data_gen.container.allocator, size);
            _ = self.storage.addManyAsSliceAssumeCapacity(size -| self.storage.items.len);
        }

        /// Part of the DataGen interface.
        pub fn clearRetainingCapacity(data_gen: *DataGen) void {
            const self: *Data(T) = @alignCast(@fieldParentPtr("data_gen", data_gen));
            self.storage.clearRetainingCapacity();
        }

        /// Part of the DataGen interface.
        pub fn clone(data_gen: *const DataGen, name: []const u8, container: *DataContainer) !*DataGen {
            const self: *const Data(T) = @alignCast(@fieldParentPtr("data_gen", data_gen));
            const cloned_data = try container.allocator.create(Data(T));
            cloned_data.init(name, container);
            cloned_data.storage = try self.storage.clone(container.allocator);
            return &cloned_data.data_gen;
        }

        fn ValuePtrType(comptime SelfType: type) type {
            if (@typeInfo(SelfType).pointer.attrs.@"const") {
                return *const T;
            } else {
                return *T;
            }
        }
        pub fn valuePtr(self: anytype, index: u32) ValuePtrType(@TypeOf(self)) {
            return &self.storage.items[index];
        }
        pub fn value(self: *const Self, index: u32) T {
            return self.storage.items[index];
        }

        pub fn fill(self: *Self, val: T) void {
            for (self.storage.items) |*element| {
                element.* = val;
            }
        }
        pub fn fillInactive(self: *Self, val: T) void {
            for (self.storage.items, 0..) |*element, index| {
                if (!self.data_gen.container.isActiveIndexAssumeSize(@intCast(index))) {
                    element.* = val;
                }
            }
        }

        pub fn copyFrom(self: *Self, other: *const Self) void {
            assert(self.data_gen.container == other.data_gen.container);
            assert(self.storage.items.len == other.storage.items.len);
            if (self == other) return;
            @memcpy(self.storage.items, other.storage.items);
        }

        pub fn swap(self: *Self, other: *Self) void {
            assert(self.data_gen.container == other.data_gen.container);
            assert(self.storage.items.len == other.storage.items.len);
            if (self == other) return;
            std.mem.swap(std.ArrayList(T), &self.storage, &other.storage);
        }

        pub const Iterator = BaseIterator(*Self, *T);
        pub const ConstIterator = BaseIterator(*const Self, *const T);
        fn BaseIterator(comptime SelfPtr: type, comptime ElementPtr: type) type {
            const Element = struct {
                value_ptr: ElementPtr,
                idx: u32,
            };
            return struct {
                data: SelfPtr,
                index: u32,
                pub fn next(it: *@This()) ?Element {
                    if (it.index == it.data.data_gen.container.lastIndex()) {
                        return null;
                    }
                    defer it.index = it.data.data_gen.container.nextIndex(it.index);
                    return .{ .value_ptr = &it.data.storage.items[it.index], .idx = it.index };
                }
                pub fn reset(it: *@This()) void {
                    it.index = it.data.data_gen.container.firstIndex();
                }
            };
        }
        pub fn iterator(self: *Self) Iterator {
            return .{
                .data = self,
                .index = self.data_gen.container.firstIndex(),
            };
        }
        pub fn constIterator(self: *const Self) ConstIterator {
            return .{
                .data = self,
                .index = self.data_gen.container.firstIndex(),
            };
        }

        pub const ValueIterator = BaseValueIterator(*Self, *T);
        pub const ConstValueIterator = BaseValueIterator(*const Self, *const T);
        fn BaseValueIterator(comptime SelfPtr: type, comptime ElementPtr: type) type {
            return struct {
                data: SelfPtr,
                index: u32,
                pub fn next(it: *@This()) ?ElementPtr {
                    if (it.index == it.data.data_gen.container.lastIndex()) {
                        return null;
                    }
                    defer it.index = it.data.data_gen.container.nextIndex(it.index);
                    return &it.data.storage.items[it.index];
                }
                pub fn reset(it: *@This()) void {
                    it.index = it.data.data_gen.container.firstIndex();
                }
            };
        }
        pub fn valueIterator(self: *Self) ValueIterator {
            return .{
                .data = self,
                .index = self.data_gen.container.firstIndex(),
            };
        }
        pub fn constValueIterator(self: *const Self) ConstValueIterator {
            return .{
                .data = self,
                .index = self.data_gen.container.firstIndex(),
            };
        }

        pub fn minValue(
            self: *Self,
            context: anytype,
            comptime compareFn: fn (ctx: @TypeOf(context), a: T, b: T) std.math.Order,
        ) T {
            assert(self.data_gen.container.nbElements() > 0);
            var best = self.value(self.data_gen.container.firstIndex());
            var it = self.constIterator();
            while (it.next()) |element| {
                if (compareFn(context, element.*, best) == .lt) {
                    best = element.*;
                }
            }
            return best;
        }
        pub fn maxValue(
            self: *Self,
            context: anytype,
            comptime compareFn: fn (ctx: @TypeOf(context), a: T, b: T) std.math.Order,
        ) T {
            assert(self.data_gen.container.nbElements() > 0);
            var best = self.value(self.data_gen.container.firstIndex());
            var it = self.constIterator();
            while (it.next()) |element| {
                if (compareFn(context, element.*, best) == .gt) {
                    best = element.*;
                }
            }
            return best;
        }
        pub fn minMaxValues(
            self: *Self,
            context: anytype,
            comptime compareFn: fn (ctx: @TypeOf(context), a: T, b: T) std.math.Order,
        ) struct { T, T } {
            assert(self.data_gen.container.nbElements() > 0);
            var min = self.value(self.data_gen.container.firstIndex());
            var max = min;
            var it = self.constIterator();
            while (it.next()) |element| {
                if (compareFn(context, element.value_ptr.*, min) == .lt) {
                    min = element.value_ptr.*;
                }
                if (compareFn(context, element.value_ptr.*, max) == .gt) {
                    max = element.value_ptr.*;
                }
            }
            return .{ min, max };
        }
        pub fn finiteMinMaxValues(
            self: *const Self,
            context: anytype,
            comptime compareFn: fn (ctx: @TypeOf(context), a: T, b: T) std.math.Order,
        ) ?struct { T, T } {
            const t_info = @typeInfo(T);
            switch (t_info) {
                .float, .int => {},
                .array => {
                    const s_info = @typeInfo(vec.ScalarTypeOf(T));
                    if (s_info != .float and s_info != .int) {
                        @compileError("finiteMinMaxValues only supports float, int, or array of float/int types");
                    }
                },
                else => @compileError("finiteMinMaxValues only supports float, int, or array of float/int types"),
            }
            var min: T = undefined;
            var max: T = undefined;
            var found = false;
            var it = self.constIterator();
            while (it.next()) |element| {
                const v = element.value_ptr.*;
                const is_finite = switch (t_info) {
                    .float => std.math.isFinite(v),
                    .int => true,
                    .array => switch (@typeInfo(vec.ScalarTypeOf(T))) {
                        .float => vec.isFinite(v),
                        .int => true,
                        else => unreachable,
                    },
                    else => unreachable,
                };
                if (!is_finite) continue;
                if (!found) {
                    min = v;
                    max = v;
                    found = true;
                } else {
                    if (compareFn(context, v, min) == .lt) {
                        min = v;
                    }
                    if (compareFn(context, v, max) == .gt) {
                        max = v;
                    }
                }
            }
            return if (found) .{ min, max } else null;
        }
        pub fn meanValue(self: *const Self) T {
            const t_info = @typeInfo(T);
            var sum: T = switch (t_info) {
                .float, .int => 0,
                .array => blk: {
                    const s_info = @typeInfo(vec.ScalarTypeOf(T));
                    if (s_info != .float and s_info != .int) {
                        @compileError("meanValue only supports float, int, or array of float/int types");
                    }
                    break :blk vec.zero(T);
                },
                else => @compileError("meanValue only supports float, int, or array of float/int types"),
            };
            const nb_elements: usize = self.data_gen.container.nbElements();
            if (nb_elements == 0) {
                return sum; // return zero if no elements
            }
            var it = self.constIterator();
            while (it.next()) |elem| {
                switch (t_info) {
                    .float, .int => sum += elem.value_ptr.*,
                    .array => sum = vec.add(sum, elem.value_ptr.*),
                    else => unreachable,
                }
            }
            return switch (t_info) {
                .float => sum / @as(T, @floatFromInt(nb_elements)),
                .int => sum / @as(T, @intCast(nb_elements)),
                .array => vec.divScalar(sum, @floatFromInt(nb_elements)),
                else => unreachable,
            };
        }
    };
}

pub const DataContainer = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    datas: std.StringHashMapUnmanaged(*DataGen),
    markers: std.ArrayList(*Data(bool)),
    available_markers: std.ArrayList(*Data(bool)),
    // size is the maximum index that has been allocated so far
    // to get the number of current active elements, use nbElements()
    size: u32,
    // the is_active data is used to mark indices as active or inactive
    // active indices are currently used and processed by iterators
    // inactive indices are skipped by iterators, and will be used upon calls to getIndex
    is_active: *Data(bool),
    // the nb_refs data is used by the refIndex/unrefIndex API
    // each time an index is activated and returned by getIndex, its nb_refs is set to 0
    // each time an active index is refed, its nb_refs is incremented
    // each time an active index is unreffed, if its nb_refs reaches 0, it becomes inactive and is added to the list of inactive indices
    nb_refs: *Data(u32),
    // the list of inactive indices is implemented as a linked list using the nb_refs data as a backing store (which is not used on inactive indices)
    // when an index is released, the first_inactive_index is set to this index
    // and its nb_refs is set to the previous first_inactive_index
    first_inactive_index: u32,
    // nb_inactive_indices is used to quickly check if there are any inactive indices and quickly compute nbElements
    nb_inactive_indices: u32,
    // mutex for acquiring and releasing markers
    mutex: std.Io.Mutex,

    pub fn init(dc: *DataContainer, allocator: std.mem.Allocator, io: std.Io) !void {
        dc.allocator = allocator;
        dc.io = io;
        dc.datas = .empty;
        dc.markers = try .initCapacity(allocator, 16);
        dc.available_markers = try .initCapacity(allocator, 16);
        dc.size = 0;
        dc.is_active = try dc.addData(bool, "__is_active");
        dc.nb_refs = try dc.addData(u32, "__nb_refs");
        dc.first_inactive_index = invalid_index;
        dc.nb_inactive_indices = 0;
        dc.mutex = .init;
    }

    pub fn initFrom(dst: *DataContainer, src: *const DataContainer, copy_data: bool, allocator: std.mem.Allocator) !void {
        dst.allocator = allocator;
        dst.io = src.io;
        dst.datas = .empty;
        dst.markers = try .initCapacity(dst.allocator, 16);
        dst.available_markers = try .initCapacity(dst.allocator, 16);
        dst.size = src.size;
        if (copy_data) {
            // if copy_data is true, all the Data(T) are cloned
            // which includes the internal is_active & nb_refs data, which are then recovered
            var src_it = src.datas.iterator();
            while (src_it.next()) |src_entry| {
                const dst_owned_name: [:0]const u8 = try dst.allocator.dupeSentinel(u8, src_entry.key_ptr.*, 0); // duplicate name to own the hashmap key
                errdefer dst.allocator.free(dst_owned_name);
                const dst_data_gen = try src_entry.value_ptr.*.clone(dst_owned_name, dst); // clone the src DataGen, which also clones the Data(T)
                errdefer dst_data_gen.deinit(); // DataGen deinit calls Data(T) deinit, which also destroys the Data(T)
                try dst.datas.put(dst.allocator, dst_owned_name, dst_data_gen);
            }
            dst.is_active = dst.getData(bool, "__is_active").?; // recover the is_active data from the cloned datas hashmap
            dst.nb_refs = dst.getData(u32, "__nb_refs").?; // recover the nb_refs data from the cloned datas hashmap
        } else {
            // else, only the structure of the DataContainer is copied
            // and the internal is_active & nb_refs data are created and copied from the src ones
            dst.is_active = try dst.addData(bool, "__is_active");
            dst.is_active.copyFrom(src.is_active);
            dst.nb_refs = try dst.addData(u32, "__nb_refs");
            dst.nb_refs.copyFrom(src.nb_refs);
        }
        dst.first_inactive_index = src.first_inactive_index;
        dst.nb_inactive_indices = src.nb_inactive_indices;
        dst.mutex = .init;
    }

    pub fn deinit(dc: *DataContainer) void {
        var it = dc.datas.iterator();
        while (it.next()) |entry| {
            const name: [:0]const u8 = @ptrCast(entry.key_ptr.*); // the name is a null-terminated string (dupeSentinel in addData)
            dc.allocator.free(name); // free the name
            entry.value_ptr.*.deinit(); // DataGen deinit calls Data(T) deinit, which also destroys the Data(T)
        }
        for (dc.markers.items) |marker| {
            marker.data_gen.deinit();
        }
        dc.datas.deinit(dc.allocator);
        dc.markers.deinit(dc.allocator);
        dc.available_markers.deinit(dc.allocator);
    }

    pub fn clearRetainingCapacity(dc: *DataContainer) void {
        var it = dc.datas.iterator();
        while (it.next()) |entry| {
            const data_gen = entry.value_ptr.*;
            data_gen.clearRetainingCapacity();
        }
        for (dc.markers.items) |marker| {
            marker.data_gen.clearRetainingCapacity();
        }
        dc.first_inactive_index = invalid_index;
        dc.nb_inactive_indices = 0;
        dc.size = 0;
    }

    pub fn addData(dc: *DataContainer, comptime T: type, name: []const u8) !*Data(T) {
        if (dc.datas.contains(name)) {
            return error.DataNameAlreadyExists;
        }

        const owned_name = try dc.allocator.dupeSentinel(u8, name, 0); // duplicate name to own the hashmap key
        errdefer dc.allocator.free(owned_name);

        const data = try dc.allocator.create(Data(T));
        data.init(owned_name, dc);
        errdefer data.data_gen.deinit(); // DataGen deinit calls Data(T) deinit, which also destroys the Data(T)

        try data.data_gen.ensureSize(dc.size);
        try dc.datas.put(dc.allocator, owned_name, &data.data_gen);
        return data;
    }

    pub fn getData(dc: *const DataContainer, comptime T: type, name: []const u8) ?*Data(T) {
        if (dc.datas.get(name)) |data_gen| {
            if (data_gen.type_id == comptime typeId(T)) {
                return @alignCast(@fieldParentPtr("data_gen", data_gen));
            }
            return null;
        } else {
            return null;
        }
    }

    // Returns a pointer to the data, along with a boolean indicating whether the data was newly created (true) or already existed (false).
    pub fn getOrAddData(dc: *DataContainer, comptime T: type, name: []const u8) !struct { *Data(T), bool } {
        if (dc.getData(T, name)) |data| {
            return .{ data, false };
        } else {
            return .{ try dc.addData(T, name), true };
        }
    }

    pub fn removeData(dc: *DataContainer, data_gen: *DataGen) void {
        assert(data_gen.container == dc);
        if (dc.datas.remove(data_gen.name)) {
            const name: [:0]const u8 = @ptrCast(data_gen.name); // the name is a null-terminated string (dupeSentinel in addData)
            dc.allocator.free(name); // free the name
            data_gen.deinit(); // DataGen deinit calls Data(T) deinit, which also destroys the Data(T)
        }
    }

    const DataGenIterator = struct {
        value_iterator: std.StringHashMapUnmanaged(*DataGen).ValueIterator,
        pub fn next(it: *@This()) ?*DataGen {
            if (it.value_iterator.next()) |value_ptr| {
                return value_ptr.*;
            }
            return null;
        }
    };

    pub fn dataIterator(dc: *const DataContainer) DataGenIterator {
        return .{
            .value_iterator = dc.datas.valueIterator(),
        };
    }

    fn DataIterator(comptime T: type) type {
        return struct {
            value_iterator: std.StringHashMapUnmanaged(*DataGen).ValueIterator,
            pub fn next(it: *@This()) ?*Data(T) {
                while (it.value_iterator.next()) |value_ptr| {
                    if (value_ptr.*.type_id == comptime typeId(T)) {
                        return @alignCast(@fieldParentPtr("data_gen", value_ptr.*));
                    }
                }
                return null;
            }
        };
    }

    pub fn typedDataIterator(dc: *const DataContainer, comptime T: type) DataIterator(T) {
        return .{
            .value_iterator = dc.datas.valueIterator(),
        };
    }

    pub const IndexIterator = struct {
        dc: *const DataContainer,
        index: u32,
        pub fn next(it: *IndexIterator) ?u32 {
            if (it.index == it.dc.lastIndex()) {
                return null;
            }
            defer it.index = it.dc.nextIndex(it.index);
            return it.index;
        }
        // nextSafe checks if the current index is still valid (in case it was invalidated during the iteration)
        // if it is not valid, it first moves to the next valid index, before calling next()
        pub fn nextSafe(it: *IndexIterator) ?u32 {
            if (!it.dc.isActiveIndex(it.index)) {
                it.index = it.dc.nextIndex(it.index);
            }
            return it.next();
        }
        pub fn reset(it: *IndexIterator) void {
            it.index = it.dc.firstIndex();
        }
    };

    pub fn indexIterator(dc: *const DataContainer) IndexIterator {
        return .{
            .dc = dc,
            .index = dc.firstIndex(),
        };
    }

    const max_parallel_workers = 32;
    const min_parallel_chunk_size: u32 = 64;
    const max_parallel_chunk_size: u32 = 512;

    /// Runs a per-index task in parallel over all active indices of a DataContainer
    /// using an atomic chunk cursor (with a dense fast-path when there are no inactive slots).
    /// The `task` must expose a `run(self: *Self / *const Self, index: u32) void` function.
    pub const ParallelIndexTaskRunner = struct {
        dc: *const DataContainer,
        nb_workers: usize,

        pub fn init(dc: *const DataContainer) !ParallelIndexTaskRunner {
            const cpu_count = try std.Thread.getCpuCount();
            return initWithWorkerCount(dc, @min(cpu_count, max_parallel_workers));
        }

        pub fn initWithWorkerCount(dc: *const DataContainer, nb_workers: usize) !ParallelIndexTaskRunner {
            if (nb_workers == 0 or nb_workers > max_parallel_workers) {
                return error.InvalidWorkerCount;
            }
            return .{
                .dc = dc,
                .nb_workers = nb_workers,
            };
        }

        fn workerFn(comptime Task: type) fn (*Task, *std.atomic.Value(u32), u32, u32, ?*const Data(bool)) void {
            return struct {
                fn f(
                    task: *Task,
                    next_index: *std.atomic.Value(u32),
                    size: u32,
                    chunk_size: u32,
                    is_active: ?*const Data(bool),
                ) void {
                    while (true) {
                        const start = next_index.fetchAdd(chunk_size, .monotonic);
                        if (start >= size) break;
                        const end = @min(start + chunk_size, size);
                        if (is_active) |active| {
                            for (start..end) |idx| {
                                const index: u32 = @intCast(idx);
                                if (active.value(index)) {
                                    task.run(index);
                                }
                            }
                        } else {
                            for (start..end) |idx| {
                                task.run(@intCast(idx));
                            }
                        }
                    }
                }
            }.f;
        }

        pub fn run(runner: *const ParallelIndexTaskRunner, task: anytype) !void {
            const nb_active = runner.dc.nbElements();
            if (nb_active == 0) return;

            const size = runner.dc.size;
            const io = runner.dc.io;
            const target_chunks: u32 = @intCast(runner.nb_workers * 8);
            const chunk_size = std.math.clamp(
                (nb_active + target_chunks - 1) / target_chunks,
                min_parallel_chunk_size,
                max_parallel_chunk_size,
            );
            const active_chunks = (nb_active + chunk_size - 1) / chunk_size;
            const effective_workers = @min(runner.nb_workers, @as(usize, active_chunks));

            const is_active: ?*const Data(bool) = if (runner.dc.nb_inactive_indices == 0) null else runner.dc.is_active;
            var next_index: std.atomic.Value(u32) = .init(0);
            var wg: std.Io.Group = .init;

            const Task = @TypeOf(task);
            const task_ptr: *Task = @constCast(&task);
            const worker = workerFn(Task);

            for (1..effective_workers) |_| {
                wg.async(io, worker, .{ task_ptr, &next_index, size, chunk_size, is_active });
            }
            // Calling thread participates as worker 0
            worker(task_ptr, &next_index, size, chunk_size, is_active);

            try wg.await(io);
        }
    };

    /// Runs a per-index task in parallel over all active indices of a DataContainer,
    /// providing each worker thread with its own persistent `Context` instance.
    /// `Context` must expose an `initialized: bool` field and a `deinit(self: *Context) void` function.
    /// The `task` must expose a `run(self: *Self / *const Self, ctx: *Context, index: u32) void` function.
    pub fn ParallelIndexTaskRunnerWithContext(comptime Context: type) type {
        return struct {
            dc: *const DataContainer,
            contexts: [max_parallel_workers]Context,
            nb_workers: usize,

            pub fn init(dc: *const DataContainer) !@This() {
                const cpu_count = try std.Thread.getCpuCount();
                return initWithWorkerCount(dc, @min(cpu_count, max_parallel_workers));
            }

            pub fn initWithWorkerCount(dc: *const DataContainer, nb_workers: usize) !@This() {
                if (nb_workers == 0 or nb_workers > max_parallel_workers) {
                    return error.InvalidWorkerCount;
                }
                var runner: @This() = .{
                    .dc = dc,
                    .contexts = undefined,
                    .nb_workers = nb_workers,
                };
                for (0..nb_workers) |worker| {
                    runner.contexts[worker].initialized = false;
                }
                return runner;
            }

            pub fn deinit(runner: *@This()) void {
                for (0..runner.nb_workers) |worker| {
                    if (runner.contexts[worker].initialized) {
                        runner.contexts[worker].deinit();
                    }
                }
            }

            fn workerFn(comptime Task: type) fn (*Task, *Context, *std.atomic.Value(u32), u32, u32, ?*const Data(bool)) void {
                return struct {
                    fn f(
                        task: *Task,
                        ctx: *Context,
                        next_index: *std.atomic.Value(u32),
                        size: u32,
                        chunk_size: u32,
                        is_active: ?*const Data(bool),
                    ) void {
                        while (true) {
                            const start = next_index.fetchAdd(chunk_size, .monotonic);
                            if (start >= size) break;
                            const end = @min(start + chunk_size, size);
                            if (is_active) |active| {
                                for (start..end) |idx| {
                                    const index: u32 = @intCast(idx);
                                    if (active.value(index)) {
                                        task.run(ctx, index);
                                    }
                                }
                            } else {
                                for (start..end) |idx| {
                                    task.run(ctx, @intCast(idx));
                                }
                            }
                        }
                    }
                }.f;
            }

            pub fn run(runner: *@This(), task: anytype) !void {
                const nb_active = runner.dc.nbElements();
                if (nb_active == 0) return;

                const size = runner.dc.size;
                const io = runner.dc.io;
                const target_chunks: u32 = @intCast(runner.nb_workers * 8);
                const chunk_size = std.math.clamp(
                    (nb_active + target_chunks - 1) / target_chunks,
                    min_parallel_chunk_size,
                    max_parallel_chunk_size,
                );
                const active_chunks = (nb_active + chunk_size - 1) / chunk_size;
                const effective_workers = @min(runner.nb_workers, @as(usize, active_chunks));

                const is_active: ?*const Data(bool) = if (runner.dc.nb_inactive_indices == 0) null else runner.dc.is_active;
                var next_index: std.atomic.Value(u32) = .init(0);
                var wg: std.Io.Group = .init;

                const Task = @TypeOf(task);
                const task_ptr: *Task = @constCast(&task);
                const worker = workerFn(Task);

                for (1..effective_workers) |worker_idx| {
                    wg.async(io, worker, .{ task_ptr, &runner.contexts[worker_idx], &next_index, size, chunk_size, is_active });
                }
                // Calling thread participates as worker 0
                worker(task_ptr, &runner.contexts[0], &next_index, size, chunk_size, is_active);

                try wg.await(io);
            }
        };
    }

    pub fn acquireMarker(dc: *DataContainer) !*Data(bool) {
        try dc.mutex.lock(dc.io);
        // no defer unlock here, because we want to unlock as soon as possible

        if (dc.available_markers.pop()) |marker| {
            dc.mutex.unlock(dc.io); // unlock mutex
            marker.fill(false); // reset the marker to false before reuse
            return marker;
        }

        // same as for addData, but the name is not used (the marker is not stored in the hashmap)
        const marker = try dc.allocator.create(Data(bool));
        try dc.markers.append(dc.allocator, marker);
        dc.mutex.unlock(dc.io); // unlock mutex

        marker.init("", dc);
        errdefer marker.data_gen.deinit(); // DataGen deinit calls Data(T) deinit, which also destroys the Data(T)

        try marker.data_gen.ensureSize(dc.size);
        marker.fill(false); // marker is filled with false before use
        return marker;
    }

    pub fn releaseMarker(dc: *DataContainer, marker: *Data(bool)) void {
        assert(marker.data_gen.container == dc); // check that this marker belongs to this container
        dc.mutex.lockUncancelable(dc.io);
        defer dc.mutex.unlock(dc.io);
        dc.available_markers.append(dc.allocator, marker) catch |err| {
            std.debug.print("Error releasing marker: {}\n", .{err});
        };
    }

    pub fn acquireIndex(dc: *DataContainer) !u32 {
        const index = if (dc.nb_inactive_indices > 0) blk: {
            const index = dc.first_inactive_index;
            assert(!dc.is_active.value(index));
            dc.first_inactive_index = dc.nb_refs.value(index);
            dc.nb_inactive_indices -= 1;
            for (dc.markers.items) |marker| {
                marker.valuePtr(index).* = false; // reset the markers at this index
            }
            break :blk index;
        } else blk: {
            const index = dc.size;
            dc.size += 1;
            for (dc.markers.items) |marker| {
                try marker.data_gen.ensureSize(dc.size);
                marker.valuePtr(index).* = false; // reset the markers at this index
            }
            var datas_it = dc.datas.iterator();
            while (datas_it.next()) |entry| {
                try entry.value_ptr.*.ensureSize(dc.size);
            }
            break :blk index;
        };
        dc.is_active.valuePtr(index).* = true; // index returned by newIndex is active
        dc.nb_refs.valuePtr(index).* = 0; // but has no reference yet
        return index;
    }

    pub fn releaseIndex(dc: *DataContainer, index: u32) void {
        assert(index < dc.size);
        assert(dc.is_active.value(index));
        dc.is_active.valuePtr(index).* = false;
        dc.nb_refs.valuePtr(index).* = dc.first_inactive_index;
        dc.first_inactive_index = index;
        dc.nb_inactive_indices += 1;
    }

    pub fn refIndex(dc: *DataContainer, index: u32) void {
        assert(index < dc.size);
        assert(dc.is_active.value(index));
        dc.nb_refs.valuePtr(index).* += 1;
    }

    pub fn unrefIndex(dc: *DataContainer, index: u32) void {
        assert(index < dc.size);
        assert(dc.is_active.value(index));
        assert(dc.nb_refs.value(index) > 0);
        dc.nb_refs.valuePtr(index).* -= 1;
        if (dc.nb_refs.value(index) == 0) {
            dc.releaseIndex(index);
        }
    }

    pub fn nbElements(dc: *const DataContainer) u32 {
        return dc.size - dc.nb_inactive_indices;
    }

    // pub fn density(dc: *const DataContainer) f32 {
    //     if (dc.size == 0) {
    //         return 0.0;
    //     }
    //     return 1.0 - (@as(f32, @floatFromInt(dc.nb_inactive_indices)) / @as(f32, @floatFromInt(dc.size)));
    // }

    pub fn firstIndex(dc: *const DataContainer) u32 {
        var index: u32 = 0;
        return while (index < dc.size) : (index += 1) {
            if (dc.isActiveIndexAssumeSize(index)) {
                break index;
            }
        } else dc.size;
    }

    pub fn nextIndex(dc: *const DataContainer, index: u32) u32 {
        var next: u32 = index + 1;
        return while (next < dc.size) : (next += 1) {
            if (dc.isActiveIndexAssumeSize(next)) {
                break next;
            }
        } else dc.size;
    }

    /// lastIndex actually returns one past the last valid index.
    pub fn lastIndex(dc: *const DataContainer) u32 {
        return dc.size;
    }

    pub fn isActiveIndex(dc: *const DataContainer, index: u32) bool {
        return index < dc.size and dc.is_active.value(index);
    }

    pub fn isActiveIndexAssumeSize(dc: *const DataContainer, index: u32) bool {
        return dc.is_active.value(index);
    }
};
