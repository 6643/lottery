const std = @import("std");
const fs = std.fs;
const mem = std.mem;
const posix = std.posix;
const time = std.time;

pub const LotterySystem = struct {
    map: []align(4096) u8,
    file: fs.File,

    const PAGE_SIZE: usize = 4096;
    const HEADER_SIZE: usize = 4096;

    const SEGMENT_USERS: u32 = 32768;
    const SEG_SHIFT: u5 = 15;
    const SEG_MASK: u32 = 0x7FFF;

    const SEG_META_SIZE: u32 = 4096;
    const SEG_WEIGHTS_SIZE: u32 = 16384;
    const SEG_LEVEL_SIZE: u32 = 4096;
    const SEG_TOTAL_SIZE: u32 = SEG_META_SIZE + SEG_WEIGHTS_SIZE + (15 * SEG_LEVEL_SIZE);

    const Header = struct {
        magic: [8]u8,
        total_users: u32,
        level_counts: [16]u64,
    };

    const SegMeta = struct {
        level_counts: [16]u16,
    };

    pub fn init(path: []const u8) !LotterySystem {
        const file = try fs.cwd().createFile(path, .{ .read = true, .truncate = false, .exclusive = false });
        errdefer file.close();

        var size = (try file.stat()).size;
        if (size < HEADER_SIZE) {
            try file.setEndPos(HEADER_SIZE);
            size = HEADER_SIZE;

            const temp_map = try posix.mmap(null, @intCast(size), posix.PROT.READ | posix.PROT.WRITE, .{ .TYPE = .SHARED }, file.handle, 0);
            defer posix.munmap(temp_map);

            const h = @as(*Header, @ptrCast(temp_map.ptr));
            @memcpy(&h.magic, "LOTTERY\x00");
            h.total_users = 0;
            for (&h.level_counts) |*c| c.* = 0;
        }

        const map = try posix.mmap(null, @intCast(size), posix.PROT.READ | posix.PROT.WRITE, .{ .TYPE = .SHARED }, file.handle, 0);
        return LotterySystem{ .map = map, .file = file };
    }

    pub fn deinit(self: *LotterySystem) void {
        posix.munmap(self.map);
        self.file.close();
    }

    fn getHeader(self: *const LotterySystem) *Header {
        return @as(*Header, @ptrCast(self.map.ptr));
    }

    fn getSegMeta(self: *const LotterySystem, seg_idx: u32) *SegMeta {
        const seg_start = HEADER_SIZE + @as(u64, seg_idx) * SEG_TOTAL_SIZE;
        return @as(*SegMeta, @ptrCast(@alignCast(&self.map[@intCast(seg_start)])));
    }

    pub fn ensureCapacity(self: *LotterySystem, target_id: u32) !void {
        const current_segments = (self.map.len - HEADER_SIZE) / SEG_TOTAL_SIZE;
        if (target_id < current_segments << SEG_SHIFT) return;

        const new_segments = (target_id + SEGMENT_USERS) >> SEG_SHIFT;
        const new_size = HEADER_SIZE + @as(u64, new_segments) * SEG_TOTAL_SIZE;
        const old_size = self.map.len;

        posix.munmap(self.map);
        try self.file.setEndPos(new_size);
        self.map = try posix.mmap(null, @intCast(new_size), posix.PROT.READ | posix.PROT.WRITE, .{ .TYPE = .SHARED }, self.file.handle, 0);
        @memset(self.map[old_size..new_size], 0);
    }

    pub fn setWeight(self: *LotterySystem, user_id: u32, weight: u4) !void {
        try self.ensureCapacity(user_id);
        const h = self.getHeader();
        if (user_id >= h.total_users) h.total_users = user_id + 1;

        const u_idx = user_id;
        const seg_idx = u_idx >> SEG_SHIFT;
        const local_u_idx = u_idx & SEG_MASK;

        const seg_start = HEADER_SIZE + @as(u64, seg_idx) * SEG_TOTAL_SIZE;
        const weights_start = seg_start + SEG_META_SIZE;
        const bitmaps_start = weights_start + SEG_WEIGHTS_SIZE;

        const sm = self.getSegMeta(seg_idx);
        const old_w = self.getWeight(user_id);

        if (old_w != weight) {
            var l: u8 = 1;
            while (l <= old_w) : (l += 1) {
                h.level_counts[l] -= 1;
                sm.level_counts[l] -= 1;
            }
            l = 1;
            while (l <= weight) : (l += 1) {
                h.level_counts[l] += 1;
                sm.level_counts[l] += 1;
            }
        }

        const d_idx = weights_start + (local_u_idx >> 1);
        if (local_u_idx & 1 == 1) {
            self.map[@intCast(d_idx)] = (self.map[@intCast(d_idx)] & 0x0F) | (@as(u8, weight) << 4);
        } else {
            self.map[@intCast(d_idx)] = (self.map[@intCast(d_idx)] & 0xF0) | (@as(u8, weight) & 0x0F);
        }

        const bit_mask = @as(u8, 1) << @intCast(local_u_idx & 7);
        const byte_offset = local_u_idx >> 3;

        var level: u8 = 1;
        while (level <= 15) : (level += 1) {
            const level_start = bitmaps_start + @as(u64, level - 1) * SEG_LEVEL_SIZE;
            const target_ptr = &self.map[@intCast(level_start + byte_offset)];
            if (level <= weight) {
                target_ptr.* |= bit_mask;
            } else {
                target_ptr.* &= ~bit_mask;
            }
        }
    }

    pub fn getWeight(self: LotterySystem, user_id: u32) u4 {
        const h = self.getHeader();
        if (user_id >= h.total_users) return 0;
        const u_idx = user_id;
        const seg_idx = u_idx >> SEG_SHIFT;
        const local_u_idx = u_idx & SEG_MASK;
        const seg_start = HEADER_SIZE + @as(u64, seg_idx) * SEG_TOTAL_SIZE;
        const weights_start = seg_start + SEG_META_SIZE;
        const d_idx = weights_start + (local_u_idx >> 1);
        const val = self.map[@intCast(d_idx)];
        return if (local_u_idx & 1 == 1) @intCast(val >> 4) else @intCast(val & 0x0F);
    }
};

pub fn main() !void {
    const path = "lottery.dat";
    fs.cwd().deleteFile(path) catch {};

    var ls = try LotterySystem.init(path);
    defer ls.deinit();

    std.debug.print("🏆 Dynamic Growth Demo\n", .{});

    var f = try fs.cwd().openFile(path, .{});
    std.debug.print("1. Initial size: {d} bytes\n", .{(try f.stat()).size});
    f.close();

    std.debug.print("2. Adding User ID 0 (triggers 1st segment)...\n", .{});
    try ls.setWeight(0, 1);
    f = try fs.cwd().openFile(path, .{});
    std.debug.print("   Size: {d} bytes (4K + 80K)\n", .{(try f.stat()).size});
    f.close();

    std.debug.print("3. [Skipped] Adding User ID 100,000,000...\n", .{});
    // try ls.setWeight(99_999_999, 1);

    std.debug.print("\n结论：现在请查看 ls -lh，文件应该是 84KB 左右，而不是 239MB。\n", .{});
}
