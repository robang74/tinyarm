const std = @import("std");
const builtin = @import("builtin");
const config = @import("config.zig");
const devices = @import("devices.zig");
const memory = @import("memory.zig");
const profile = @import("profile.zig");
const virtq = @import("virtio_queue.zig");

const p9_qtdir: u8 = 0x80;
const p9_qtsymlink: u8 = 0x02;
const p9_s_ififo: u32 = 0x1000;
const p9_s_ifchr: u32 = 0x2000;
const p9_s_ifdir: u32 = 0x4000;
const p9_s_ifblk: u32 = 0x6000;
const p9_s_ifreg: u32 = 0x8000;
const p9_s_iflnk: u32 = 0xa000;
const p9_s_ifsock: u32 = 0xc000;

const p9_o_noaccess: u32 = 0x0000_0003;
const p9_o_rdonly: u32 = 0x0000_0000;
const p9_o_wronly: u32 = 0x0000_0001;
const p9_o_rdwr: u32 = 0x0000_0002;
const p9_o_excl: u32 = 0x0000_0080;
const p9_o_trunc: u32 = 0x0000_0200;
const p9_o_append: u32 = 0x0000_0400;
const p9_o_directory: u32 = 0x0001_0000;

const p9_setattr_mode: u32 = 0x0000_0001;
const p9_setattr_uid: u32 = 0x0000_0002;
const p9_setattr_gid: u32 = 0x0000_0004;
const p9_setattr_size: u32 = 0x0000_0008;
const p9_setattr_atime: u32 = 0x0000_0010;
const p9_setattr_mtime: u32 = 0x0000_0020;
const p9_setattr_atime_set: u32 = 0x0000_0080;
const p9_setattr_mtime_set: u32 = 0x0000_0100;
const p9_at_removedir: u32 = 0x200;

const p9_eperm: u32 = 1;
const p9_enoent: u32 = 2;
const p9_eio: u32 = 5;
const p9_eexist: u32 = 17;
const p9_enotdir: u32 = 20;
const p9_eisdir: u32 = 21;
const p9_einval: u32 = 22;
const p9_enospc: u32 = 28;
const p9_enotempty: u32 = 39;
const p9_eproto: u32 = 71;
const p9_enametoolong: u32 = 36;
const p9_eopnotsupp: u32 = 95;
const p9_estale: u32 = 116;

const dt_unknown: u8 = 0;
const dt_fifo: u8 = 1;
const dt_chr: u8 = 2;
const dt_dir: u8 = 4;
const dt_blk: u8 = 6;
const dt_reg: u8 = 8;
const dt_lnk: u8 = 10;
const dt_sock: u8 = 12;

const workspace_statfs_bsize: u64 = 4096;
const workspace_statfs_min_quota: u64 = 2 * 1024 * 1024 * 1024;
const workspace_meta_dir = ".tinyarm-9p-meta";
const workspace_mode_db_file = "workspace-mode-v1.txt";

pub const WorkspaceOptions = struct {
    quota_bytes: ?u64 = null,
    usage_bytes: ?u64 = null,
};

const WorkspaceModeEntry = struct {
    rel_path: []u8,
    mode: u32,
};

pub const Backend = struct {
    root_path: []const u8,
    info_path: ?[]const u8 = null,
    info_text: []const u8 = &.{},
    /// See initEmpty.
    empty: bool = false,
    /// See initAbsent.
    absent: bool = false,
    fids: std.ArrayList(Fid) = .empty,
    /// The last number given to Fid.gone.
    gone_count: u32 = 0,
    msize: u32 = 8192,
    is_workspace: bool = false,
    workspace_mode_db_enabled: bool = true,
    workspace_modes: std.ArrayList(WorkspaceModeEntry) = .empty,
    workspace_mode_db_path: ?[]u8 = null,
    workspace_mode_last_refresh_sec: ?i64 = null,
    /// Changes not yet in the mode file: it is written at most once a second
    /// (and at deinit), not on every create, chmod, rename and delete, each
    /// of which rewrote the whole file.
    workspace_mode_dirty: bool = false,
    workspace_mode_flushed_sec: i64 = 0,
    /// The mode file as last read or written: it is read again only when it
    /// changed since.
    workspace_mode_stamp: ?FileStamp = null,
    /// A request's bytes and its reply, reused from request to request.
    request_scratch: std.ArrayList(u8) = .empty,
    reply_scratch: std.ArrayList(u8) = .empty,
    workspace_has_statfs_quota: bool = false,
    workspace_statfs_quota_bytes: u64 = 0,
    workspace_statfs_usage_bytes: u64 = 0,
    /// Ownership and permissions shown to the guest (config `fsN`).
    share: config.Share = .{},
    /// Under the mapped and none models the workspace mode file is folded
    /// into the host files once, on the first request.
    share_mode_db_folded: bool = false,

    pub fn init(root_path: []const u8, info_path: ?[]const u8, info_text: []const u8) Backend {
        return .{
            .root_path = root_path,
            .info_path = info_path,
            .info_text = info_text,
        };
    }

    /// An empty, read-only directory that touches no host file: the host
    /// root share (wasi0) when no -mount asks for host paths. Guest init
    /// still mounts it; nothing under it exists and nothing can be made.
    pub fn initEmpty() Backend {
        var backend = init("", null, &.{});
        backend.empty = true;
        return backend;
    }

    /// No share: attach fails, so guest init leaves the mount out (the
    /// workspace share of a sandbox without a workspace directory).
    pub fn initAbsent() Backend {
        var backend = initEmpty();
        backend.absent = true;
        return backend;
    }

    pub fn initWorkspace(root_path: []const u8) Backend {
        var backend = init(root_path, null, &.{});
        backend.is_workspace = true;
        return backend;
    }

    pub fn configureWorkspace(self: *Backend, options: WorkspaceOptions) void {
        if (!self.is_workspace) return;
        self.workspace_has_statfs_quota = options.quota_bytes != null;
        self.workspace_statfs_quota_bytes = options.quota_bytes orelse 0;
        self.workspace_statfs_usage_bytes = options.usage_bytes orelse 0;
    }

    pub fn configureShare(self: *Backend, share: config.Share) void {
        self.share = share;
        self.share_mode_db_folded = false;
    }

    fn mapsOwnership(self: Backend) bool {
        return self.share.security_model != .attach;
    }

    fn recordsAttrs(self: Backend) bool {
        return self.share.security_model == .mapped;
    }

    /// The owner a file shows when nothing says otherwise.
    fn defaultOwner(self: Backend, attach_uid: u32) Owner {
        if (self.mapsOwnership()) return .{ .uid = self.share.uid, .gid = self.share.gid };
        return .{ .uid = attach_uid, .gid = attach_uid };
    }

    /// What the mapped model records for a file the guest wants with `mode`
    /// (and, when given, owned by `uid`:`gid`) whose host permissions are
    /// `host_bits`: only what differs from what the host file and the default
    /// owner already say.
    fn attrRecordFor(self: Backend, prev: AttrRecord, mode: ?u32, host_bits: u32, uid: ?u32, gid: ?u32) AttrRecord {
        var rec = prev;
        if (mode) |m| rec.mode = if ((m & 0o7777) == host_bits) null else m & 0o7777;
        if (uid) |u| rec.uid = if (u == self.share.uid) null else u;
        if (gid) |g| rec.gid = if (g == self.share.gid) null else g;
        return rec;
    }

    /// Mapped and none models: modes the workspace mode file kept (the attach
    /// model's way) go to the host files once, and the file is removed.
    fn foldModeDb(self: *Backend, allocator: std.mem.Allocator, io: std.Io) void {
        if (self.share_mode_db_folded) return;
        self.share_mode_db_folded = true;
        if (!self.is_workspace or !self.workspace_mode_db_enabled) {
            self.workspace_mode_db_enabled = false;
            return;
        }
        self.workspaceModeLoad(allocator, io, 0) catch {};
        for (self.workspace_modes.items) |entry| {
            const path = std.fs.path.join(allocator, &.{ self.root_path, entry.rel_path }) catch continue;
            defer allocator.free(path);
            const target: Target = .{ .place = self.place(io, path) catch continue };
            const stat = target.stat(io) catch continue;
            if (stat.kind == .sym_link) continue;
            const bits = hostBitsFor(entry.mode, stat.kind == .directory);
            target.setPermissions(io, bits) catch continue;
            if (self.recordsAttrs()) {
                const rec = self.attrRecordFor(target.readAttrs() orelse .{}, entry.mode, bits, null, null);
                target.writeAttrs(rec);
            }
        }
        for (self.workspace_modes.items) |entry| allocator.free(entry.rel_path);
        self.workspace_modes.clearRetainingCapacity();
        if (self.workspace_mode_db_path) |db_path| {
            std.Io.Dir.cwd().deleteFile(io, hostPath(db_path)) catch {};
            if (std.fs.path.dirname(db_path)) |parent| std.Io.Dir.cwd().deleteDir(io, hostPath(parent)) catch {};
        }
        self.workspace_mode_db_enabled = false;
    }

    /// Mapped model: a file the guest just made, as `uid`:`gid` with `mode`.
    /// Host permissions keep the host user's access; the rest is recorded.
    fn adoptCreated(self: *Backend, io: std.Io, created: Target, mode: u32, is_dir: bool, uid: u32, gid: u32) void {
        if (!self.mapsOwnership()) return;
        const bits = hostBitsFor(mode, is_dir);
        // Exact bits: creation went through the host's umask.
        created.setPermissions(io, bits) catch {};
        if (!self.recordsAttrs()) return;
        const rec = self.attrRecordFor(.{}, mode, bits, uid, gid);
        if (!rec.isEmpty()) created.writeAttrs(rec);
    }

    pub fn deinit(self: *Backend, allocator: std.mem.Allocator, io: std.Io) void {
        for (self.fids.items) |*fid| {
            fid.closeHostFile(io);
            allocator.free(fid.path);
        }
        self.fids.deinit(allocator);
        if (self.workspace_mode_dirty) self.workspaceModeFlush(io) catch {};
        for (self.workspace_modes.items) |entry| allocator.free(entry.rel_path);
        self.workspace_modes.deinit(allocator);
        if (self.workspace_mode_db_path) |path| allocator.free(path);
        self.request_scratch.deinit(allocator);
        self.reply_scratch.deinit(allocator);
    }

    /// Snapshot support: the negotiated msize and the fid table. Paths are
    /// host paths relative to the working directory, so a snapshot restores
    /// from the same directory layout it was taken in.
    pub fn writeSnapshot(self: *const Backend, io: std.Io, w: *std.Io.Writer) !void {
        try w.writeInt(u32, @intCast(self.root_path.len), .little);
        try w.writeAll(self.root_path);
        try w.writeInt(u32, self.msize, .little);
        try w.writeInt(u32, @intCast(self.fids.items.len), .little);
        if (self.fids.items.len != 0) try w.writeInt(u64, self.inodeAt(io, self.root_path) orelse 0, .little);
        for (self.fids.items) |fid| {
            try w.writeInt(u32, fid.fid, .little);
            try w.writeInt(u32, fid.uid, .little);
            const flags: u8 = @as(u8, @intFromBool(fid.opened)) |
                @as(u8, @intFromBool(fid.is_dir)) << 1 |
                @as(u8, @intFromBool(fid.readable)) << 2 |
                @as(u8, @intFromBool(fid.writable)) << 3 |
                @as(u8, @intFromBool(fid.append)) << 4 |
                @as(u8, @intFromBool(fid.gone != 0)) << 5;
            try w.writeByte(flags);
            try w.writeInt(u64, fid.inode, .little);
            const now: FileStamp = if (fid.host_file) |file| (if (file.stat(io)) |stat| .from(stat) else |_| .{}) else .{};
            try w.writeInt(u64, now.size, .little);
            try w.writeInt(i96, now.mtime, .little);
            try w.writeInt(u32, @intCast(fid.path.len), .little);
            try w.writeAll(fid.path);
        }
    }

    /// Replaces the fid table with one from writeSnapshot. Files that were
    /// open are reopened by path with the same access. One that is not there
    /// any more, or is another file now (the host deleted, moved or replaced it
    /// while the machine was saved), must not keep the machine from resuming:
    /// its fid stays without a host file, and what is asked of it fails.
    /// Before machine format 6 a table did not say which files those were
    /// (`has_inodes`).
    pub fn readSnapshot(self: *Backend, allocator: std.mem.Allocator, io: std.Io, r: *std.Io.Reader, has_inodes: bool) !void {
        for (self.fids.items) |*fid| {
            fid.closeHostFile(io);
            allocator.free(fid.path);
        }
        self.fids.clearRetainingCapacity();
        // The guest mounted this root; a different one (say, a workspace
        // directory that is now missing) would leave its fids dangling.
        const root_path = try r.take(try r.takeInt(u32, .little));
        if (!std.mem.eql(u8, root_path, self.root_path)) return error.SnapshotNinePRootMismatch;
        self.msize = try r.takeInt(u32, .little);
        const count = try r.takeInt(u32, .little);
        // In a copy of the share (the embedder copied the saved machine with its
        // folder, or it is on another device now) every file has a new number.
        const is_copy = count != 0 and has_inodes and
            try r.takeInt(u64, .little) != (self.inodeAt(io, self.root_path) orelse 0);
        for (0..count) |_| {
            const fid_number = try r.takeInt(u32, .little);
            const uid = try r.takeInt(u32, .little);
            const flags = try r.takeByte();
            const inode = if (has_inodes) try r.takeInt(u64, .little) else 0;
            const stamp: FileStamp = if (has_inodes) .{
                .size = try r.takeInt(u64, .little),
                .mtime = try r.takeInt(i96, .little),
            } else .{};
            const path = try allocator.dupe(u8, try r.take(try r.takeInt(u32, .little)));
            errdefer allocator.free(path);
            var fid: Fid = .{
                .fid = fid_number,
                .path = path,
                .uid = uid,
                .opened = flags & 1 != 0,
                .is_dir = flags & 2 != 0,
                .readable = flags & 4 != 0,
                .writable = flags & 8 != 0,
                .append = flags & 16 != 0,
                .inode = inode,
                .gone = if (flags & 32 != 0) gone_before else 0,
            };
            if (fid.opened and !fid.is_dir and fid.gone == 0 and !self.isInfoPath(path)) {
                const was: Was = if (!has_inodes) .unknown else if (is_copy) .{ .copy_of = stamp } else .itself;
                self.reopen(io, &fid, was) catch {};
            }
            errdefer fid.closeHostFile(io);
            try self.fids.append(allocator, fid);
        }
    }

    /// How to know a file again that a fid had open in the saved machine.
    const Was = union(enum) {
        /// By its inode number.
        itself,
        /// By its number, or as a copy: this size and time of the last change.
        copy_of: FileStamp,
        /// Not at all (the guest may have renamed it and made another of that
        /// name): what is there now is opened to read, but a fid that could
        /// write stays without a file, not to damage another.
        unknown,
    };

    /// Opens the file that `fid` had open, if its path still leads to it.
    fn reopen(self: Backend, io: std.Io, fid: *Fid, was: Was) !void {
        // A browser's page numbers its files anew: there the path has to do.
        const by_path = builtin.target.os.tag == .wasi;
        if (!by_path and was == .unknown and fid.writable) return error.FileNotFound;
        const at = try self.place(io, fid.path);
        const file = try std.Io.Dir.cwd().openFile(io, at.path, .{
            .mode = if (fid.readable and fid.writable) .read_write else if (fid.writable) .write_only else .read_only,
            .allow_directory = false,
            .follow_symlinks = false,
        });
        errdefer file.close(io);
        const stat = try file.stat(io);
        if (!by_path) switch (was) {
            .itself => if (stat.inode != fid.inode) return error.FileNotFound,
            .copy_of => |stamp| if (stat.inode != fid.inode and !FileStamp.from(stat).eql(stamp)) return error.FileNotFound,
            .unknown => {},
        };
        fid.inode = stat.inode;
        fid.host_file = file;
    }

    fn findIndex(self: Backend, fid: u32) ?usize {
        for (self.fids.items, 0..) |entry, index| {
            if (entry.fid == fid) return index;
        }
        return null;
    }

    fn find(self: *Backend, fid: u32) ?*Fid {
        const index = self.findIndex(fid) orelse return null;
        return &self.fids.items[index];
    }

    fn setFid(self: *Backend, allocator: std.mem.Allocator, io: std.Io, fid: u32, path: []const u8, uid: u32) !void {
        const owned_path = try allocator.dupe(u8, path);
        errdefer allocator.free(owned_path);

        if (self.findIndex(fid)) |index| {
            self.fids.items[index].closeHostFile(io);
            allocator.free(self.fids.items[index].path);
            self.fids.items[index] = .{
                .fid = fid,
                .path = owned_path,
                .uid = uid,
            };
            return;
        }
        try self.fids.append(allocator, .{
            .fid = fid,
            .path = owned_path,
            .uid = uid,
        });
    }

    fn deleteFid(self: *Backend, allocator: std.mem.Allocator, io: std.Io, fid: u32) void {
        const index = self.findIndex(fid) orelse return;
        self.fids.items[index].closeHostFile(io);
        allocator.free(self.fids.items[index].path);
        _ = self.fids.swapRemove(index);
    }

    /// The fid of a directory, or of a file that is to be opened: not of one
    /// that the guest deleted, as there may be another of its name by now.
    fn findNamed(self: *Backend, fid: u32) !*Fid {
        const found = self.find(fid) orelse return P9Error.Proto;
        return if (found.gone == 0) found else P9Error.NoEnt;
    }

    /// The guest deleted what is at `path`, or renamed something else to it. An
    /// open file goes on; a path would lead to whatever gets that name next.
    fn fidsGone(self: *Backend, path: []const u8) void {
        self.gone_count = if (self.gone_count >= gone_before - 1) 1 else self.gone_count + 1;
        for (self.fids.items) |*fid| {
            if (fid.gone == 0 and pathEqualsOrBelow(fid.path, path)) fid.gone = self.gone_count;
        }
    }

    /// The guest renamed `from` to `to`: a fid is a file, so those of it and of
    /// what is below it have new paths.
    fn fidsMoved(self: *Backend, allocator: std.mem.Allocator, from: []const u8, to: []const u8) !void {
        for (self.fids.items) |*fid| {
            if (fid.gone != 0 or !pathEqualsOrBelow(fid.path, from)) continue;
            const path = try std.mem.concat(allocator, u8, &.{ to, fid.path[from.len..] });
            allocator.free(fid.path);
            fid.path = path;
        }
    }

    /// Fids that know the file at `path` by another path.
    const Aliases = struct {
        path: []const u8,
        inode: u64 = 0,
        fids: std.ArrayList(u32) = .empty,
    };

    /// To be asked before what is at `path` is deleted or renamed. On some hosts
    /// a name can be spelled in more than one way: composed or decomposed letters
    /// on Apple's, on a Mac and on Windows also upper or lower case. The guest
    /// takes those for different names, so a fid may have another than `path`.
    fn aliasesOf(self: *const Backend, allocator: std.mem.Allocator, io: std.Io, path: []const u8) !Aliases {
        var aliases: Aliases = .{ .path = path };
        errdefer aliases.fids.deinit(allocator);
        if (builtin.target.os.tag == .wasi) return aliases;
        for (self.fids.items) |fid| {
            const other = aliasIn(fid.path, path) orelse continue;
            if (fid.gone != 0) continue;
            if (aliases.fids.items.len == 0) aliases.inode = self.inodeAt(io, path) orelse break;
            if (self.inodeAt(io, other) == aliases.inode) try aliases.fids.append(allocator, fid.fid);
        }
        return aliases;
    }

    /// Afterwards: a fid whose path does not lead to the file any more had the
    /// same name as `aliases.path`, and gets that. One whose path still does has
    /// another of the file's names (a hard link), which nothing happened to.
    fn aliasesEnd(self: *Backend, allocator: std.mem.Allocator, io: std.Io, aliases: Aliases) !void {
        for (aliases.fids.items) |number| {
            const fid = self.find(number) orelse continue;
            const other = aliasIn(fid.path, aliases.path) orelse continue;
            if (self.inodeAt(io, other) == aliases.inode) continue;
            const path = try std.mem.concat(allocator, u8, &.{ aliases.path, fid.path[other.len..] });
            allocator.free(fid.path);
            fid.path = path;
        }
    }

    fn inodeAt(self: Backend, io: std.Io, path: []const u8) ?u64 {
        if (self.isInfoRoot(path)) return null;
        const at = self.place(io, path) catch return null;
        return (at.stat(io) catch return null).inode;
    }

    /// What a request about `fid` is about: its open file, or what is at its
    /// path. If the guest deleted that, a fid that has it open knows it still.
    fn targetOf(self: Backend, io: std.Io, fid: *const Fid) P9Error!Target {
        if (fid.host_file) |file| return .{ .file = file };
        if (fid.opened and !fid.is_dir) return P9Error.Stale;
        if (fid.gone != 0) {
            for (self.fids.items) |other| {
                if (other.gone != fid.gone or !std.mem.eql(u8, other.path, fid.path)) continue;
                if (other.host_file) |file| return .{ .file = file };
            }
            return P9Error.NoEnt;
        }
        return .{ .place = try self.place(io, fid.path) };
    }

    /// `path` on the host, if it leads there through folders only: a symlink
    /// that the guest put where a folder was must not lead out of the share.
    /// Requests are served one at a time, so it cannot put one there meanwhile.
    fn place(self: Backend, io: std.Io, path: []const u8) P9Error!Place {
        const at: Place = .{ .path = hostPath(path), .is_root = self.follows(path) };
        // On WASI the runtime keeps the guest in the folders it was given.
        if (at.is_root or builtin.target.os.tag == .wasi) return at;
        var pos = path.len - self.workspaceRelPath(path).len;
        while (std.mem.indexOfScalarPos(u8, path, pos, '/')) |end| : (pos = end + 1) {
            const stat = statHost(io, path[0..end]) catch |err| return mapFileError(err);
            if (stat.kind != .directory) return P9Error.NotDir;
        }
        return at;
    }

    fn isInfoPath(self: Backend, path: []const u8) bool {
        return if (self.info_path) |info_path| std.mem.eql(u8, path, info_path) else false;
    }

    fn isInfoRoot(self: Backend, path: []const u8) bool {
        return (self.info_path != null or self.empty) and std.mem.eql(u8, path, self.root_path);
    }

    fn rootQid(self: Backend, io: std.Io) Qid {
        if (self.isInfoRoot(self.root_path)) return .{ .type = p9_qtdir, .path = 2 };
        const at = self.place(io, self.root_path) catch return .{ .type = p9_qtdir, .path = 0 };
        const stat = at.stat(io) catch return .{ .type = p9_qtdir, .path = 0 };
        return qidFromStat(stat);
    }

    /// The share's root may be a symlink the host put there (the directory it
    /// shares is somewhere else); it is followed. A symlink inside the share is
    /// the guest's to resolve, and is never followed here.
    fn follows(self: Backend, path: []const u8) bool {
        return std.mem.eql(u8, path, self.root_path);
    }

    fn workspaceRelPath(self: Backend, path: []const u8) []const u8 {
        if (self.root_path.len == 0) return trimLeadingSlash(path);
        if (std.mem.eql(u8, self.root_path, "/")) return trimLeadingSlash(path);
        if (std.mem.startsWith(u8, path, self.root_path)) {
            var rel = path[self.root_path.len..];
            if (rel.len > 0 and rel[0] == '/') rel = rel[1..];
            return rel;
        }
        return trimLeadingSlash(path);
    }

    fn workspaceModeFind(self: Backend, rel_path: []const u8) ?usize {
        for (self.workspace_modes.items, 0..) |entry, index| {
            if (std.mem.eql(u8, entry.rel_path, rel_path)) return index;
        }
        return null;
    }

    fn workspaceModeSetNoFlush(self: *Backend, allocator: std.mem.Allocator, rel_path: []const u8, mode: u32) !void {
        if (!self.is_workspace or !self.workspace_mode_db_enabled or rel_path.len == 0) return;
        if (self.workspaceModeFind(rel_path)) |index| {
            self.workspace_modes.items[index].mode = mode & 0o777;
            return;
        }
        const owned_path = try allocator.dupe(u8, rel_path);
        errdefer allocator.free(owned_path);
        try self.workspace_modes.append(allocator, .{
            .rel_path = owned_path,
            .mode = mode & 0o777,
        });
    }

    fn workspaceModeRemoveAt(self: *Backend, allocator: std.mem.Allocator, index: usize) void {
        allocator.free(self.workspace_modes.items[index].rel_path);
        _ = self.workspace_modes.swapRemove(index);
    }

    fn workspaceModeRemovePrefixNoFlush(self: *Backend, allocator: std.mem.Allocator, rel_path: []const u8) void {
        if (!self.is_workspace or !self.workspace_mode_db_enabled or rel_path.len == 0) return;
        var index: usize = 0;
        while (index < self.workspace_modes.items.len) {
            const entry_path = self.workspace_modes.items[index].rel_path;
            if (pathEqualsOrBelow(entry_path, rel_path)) {
                self.workspaceModeRemoveAt(allocator, index);
                continue;
            }
            index += 1;
        }
    }

    fn workspaceModeRenamePrefixNoFlush(
        self: *Backend,
        allocator: std.mem.Allocator,
        from_rel: []const u8,
        to_rel: []const u8,
    ) !void {
        if (!self.is_workspace or !self.workspace_mode_db_enabled or from_rel.len == 0) return;
        if (std.mem.eql(u8, from_rel, to_rel)) return;

        self.workspaceModeRemovePrefixNoFlush(allocator, to_rel);
        for (self.workspace_modes.items) |*entry| {
            if (!pathEqualsOrBelow(entry.rel_path, from_rel)) continue;
            const suffix = entry.rel_path[from_rel.len..];
            const next = try std.mem.concat(allocator, u8, &.{ to_rel, suffix });
            allocator.free(entry.rel_path);
            entry.rel_path = next;
        }
        self.workspaceModeDedupe(allocator);
    }

    fn workspaceModeDedupe(self: *Backend, allocator: std.mem.Allocator) void {
        var i: usize = 0;
        while (i < self.workspace_modes.items.len) : (i += 1) {
            var j = i + 1;
            while (j < self.workspace_modes.items.len) {
                if (std.mem.eql(u8, self.workspace_modes.items[i].rel_path, self.workspace_modes.items[j].rel_path)) {
                    self.workspace_modes.items[i].mode = self.workspace_modes.items[j].mode;
                    self.workspaceModeRemoveAt(allocator, j);
                    continue;
                }
                j += 1;
            }
        }
    }

    fn workspaceModeGet(self: Backend, rel_path: []const u8) ?u32 {
        if (!self.is_workspace or !self.workspace_mode_db_enabled or rel_path.len == 0) return null;
        const index = self.workspaceModeFind(rel_path) orelse return null;
        return self.workspace_modes.items[index].mode;
    }

    fn workspaceModeSet(self: *Backend, allocator: std.mem.Allocator, io: std.Io, path: []const u8, mode: u32) !void {
        if (!self.is_workspace or !self.workspace_mode_db_enabled) return;
        try self.workspaceModePrepareDbPath(allocator);
        try self.workspaceModeSetNoFlush(allocator, self.workspaceRelPath(path), mode);
        _ = io;
        self.workspace_mode_dirty = true;
    }

    fn workspaceModeRemovePrefix(self: *Backend, allocator: std.mem.Allocator, io: std.Io, path: []const u8) void {
        if (!self.is_workspace or !self.workspace_mode_db_enabled) return;
        self.workspaceModeRemovePrefixNoFlush(allocator, self.workspaceRelPath(path));
        _ = io;
        self.workspace_mode_dirty = true;
    }

    fn workspaceModeRenamePrefix(self: *Backend, allocator: std.mem.Allocator, io: std.Io, from_path: []const u8, to_path: []const u8) !void {
        if (!self.is_workspace or !self.workspace_mode_db_enabled) return;
        try self.workspaceModeRenamePrefixNoFlush(allocator, self.workspaceRelPath(from_path), self.workspaceRelPath(to_path));
        _ = io;
        self.workspace_mode_dirty = true;
    }

    fn refreshWorkspaceModes(self: *Backend, allocator: std.mem.Allocator, io: std.Io) !void {
        if (!self.is_workspace or !self.workspace_mode_db_enabled) return;
        const now_sec = std.Io.Timestamp.now(io, .real).toSeconds();
        // Unwritten changes are the newest: write them, once a second.
        if (self.workspace_mode_dirty) {
            if (self.workspace_mode_flushed_sec != now_sec) self.workspaceModeFlush(io) catch {};
            return;
        }
        if (self.workspace_mode_last_refresh_sec) |last| {
            if (last == now_sec) return;
        }
        // Read the file again only when someone else changed it.
        try self.workspaceModePrepareDbPath(allocator);
        if (self.workspace_mode_stamp) |stamp| {
            if (FileStamp.of(io, self.workspace_mode_db_path.?)) |now| {
                if (now.eql(stamp)) {
                    self.workspace_mode_last_refresh_sec = now_sec;
                    return;
                }
            }
        }
        try self.workspaceModeLoad(allocator, io, now_sec);
    }

    fn workspaceModePrepareDbPath(self: *Backend, allocator: std.mem.Allocator) !void {
        if (self.workspace_mode_db_path != null) return;
        self.workspace_mode_db_path = if (self.root_path.len == 0 or std.mem.eql(u8, self.root_path, "/"))
            try std.fs.path.join(allocator, &.{ workspace_meta_dir, workspace_mode_db_file })
        else
            try std.fs.path.join(allocator, &.{ self.root_path, workspace_meta_dir, workspace_mode_db_file });
    }

    fn workspaceModeLoad(self: *Backend, allocator: std.mem.Allocator, io: std.Io, refresh_sec: i64) !void {
        try self.workspaceModePrepareDbPath(allocator);
        const db_path = self.workspace_mode_db_path orelse return;
        var file = std.Io.Dir.cwd().openFile(io, hostPath(db_path), .{
            .mode = .read_only,
            .allow_directory = false,
        }) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => {
                self.workspace_mode_last_refresh_sec = refresh_sec;
                return;
            },
            else => return,
        };
        defer file.close(io);

        var read_buffer: [64 * 1024]u8 = undefined;
        var file_reader = file.readerStreaming(io, &read_buffer);
        var loaded = initWorkspace(self.root_path);
        defer loaded.deinit(allocator, io);

        while (true) {
            const raw_line = file_reader.interface.takeDelimiter('\n') catch {
                self.workspace_mode_last_refresh_sec = refresh_sec;
                return;
            };
            const line_data = raw_line orelse break;
            const line = std.mem.trim(u8, line_data, " \t\r");
            if (line.len == 0 or line[0] == '#') continue;
            const sep_index = std.mem.indexOfAny(u8, line, " \t") orelse continue;
            const mode_text = line[0..sep_index];
            const rel_path = std.mem.trim(u8, line[sep_index + 1 ..], " \t");
            if (rel_path.len == 0 or isHiddenMetaPath(rel_path)) continue;
            const mode = std.fmt.parseUnsigned(u32, mode_text, 8) catch continue;
            try loaded.workspaceModeSetNoFlush(allocator, rel_path, mode & 0o777);
        }

        for (self.workspace_modes.items) |entry| allocator.free(entry.rel_path);
        self.workspace_modes.deinit(allocator);
        self.workspace_modes = loaded.workspace_modes;
        loaded.workspace_modes = .empty;
        self.workspace_mode_last_refresh_sec = refresh_sec;
        self.workspace_mode_stamp = FileStamp.of(io, db_path);
    }

    fn workspaceModeFlush(self: *Backend, io: std.Io) !void {
        const db_path = self.workspace_mode_db_path orelse return;
        if (std.fs.path.dirname(db_path)) |parent| {
            try std.Io.Dir.cwd().createDirPath(io, hostPath(parent));
        }
        var file = try std.Io.Dir.cwd().createFile(io, hostPath(db_path), .{
            .read = false,
            .truncate = true,
        });
        defer file.close(io);
        var buffer: [4096]u8 = undefined;
        var writer = file.writerStreaming(io, &buffer);
        for (self.workspace_modes.items) |entry| {
            try writer.interface.print("{o:0>3} {s}\n", .{ entry.mode & 0o777, entry.rel_path });
        }
        try writer.interface.flush();
        const now_sec = std.Io.Timestamp.now(io, .real).toSeconds();
        self.workspace_mode_last_refresh_sec = now_sec;
        self.workspace_mode_flushed_sec = now_sec;
        self.workspace_mode_dirty = false;
        self.workspace_mode_stamp = FileStamp.of(io, db_path);
    }
};

/// A file's size and modification time: whether it changed.
const FileStamp = struct {
    size: u64 = 0,
    mtime: i96 = 0,

    fn of(io: std.Io, path: []const u8) ?FileStamp {
        return from(std.Io.Dir.cwd().statFile(io, hostPath(path), .{}) catch return null);
    }

    fn from(stat: std.Io.File.Stat) FileStamp {
        return .{ .size = stat.size, .mtime = stat.mtime.nanoseconds };
    }

    fn eql(a: FileStamp, b: FileStamp) bool {
        return a.size == b.size and a.mtime == b.mtime;
    }
};

const Fid = struct {
    fid: u32,
    path: []u8,
    uid: u32,
    host_file: ?std.Io.File = null,
    opened: bool = false,
    is_dir: bool = false,
    readable: bool = false,
    writable: bool = false,
    append: bool = false,
    /// The number of the file that was opened, to know it again after a resume.
    inode: u64 = 0,
    /// Not 0: the guest deleted this file, or renamed another over it. The fids
    /// of the same file have the same number (and path).
    gone: u32 = 0,

    fn closeHostFile(self: *Fid, io: std.Io) void {
        if (self.host_file) |file| file.close(io);
        self.host_file = null;
    }
};

/// Fid.gone of a file that was deleted before the machine was saved.
const gone_before = std.math.maxInt(u32);

/// A path on the host that Backend.place allowed. What is there is not followed
/// either if it is a symlink, except for the share's root.
const Place = struct {
    path: []const u8,
    is_root: bool = false,

    fn stat(self: Place, io: std.Io) !std.Io.File.Stat {
        return std.Io.Dir.cwd().statFile(io, self.path, .{ .follow_symlinks = self.is_root });
    }
};

/// The file on the host that a request is about.
const Target = union(enum) {
    file: std.Io.File,
    place: Place,

    fn stat(self: Target, io: std.Io) !std.Io.File.Stat {
        return switch (self) {
            .file => |file| file.stat(io),
            .place => |at| at.stat(io),
        };
    }

    /// Callers never pass symlinks.
    fn setPermissions(self: Target, io: std.Io, bits: u32) !void {
        if (builtin.target.os.tag == .wasi) return;
        switch (self) {
            .file => |file| try file.setPermissions(io, permissionsFromMode(bits)),
            // By name (fchmodat): Linux takes no fchmod on an O_PATH descriptor.
            .place => |at| try std.Io.Dir.cwd().setFilePermissions(io, at.path, permissionsFromMode(bits), .{}),
        }
    }

    fn readAttrs(self: Target) ?AttrRecord {
        if (!xattr.supported) return null;
        var buf: [AttrRecord.size]u8 = undefined;
        const len = switch (self) {
            .file => |file| xattr.fget(file.handle, AttrRecord.xattr_name, &buf),
            .place => |at| len: {
                const c_path = std.posix.toPosixPath(at.path) catch return null;
                break :len xattr.get(&c_path, AttrRecord.xattr_name, &buf, at.is_root);
            },
        } orelse return null;
        return AttrRecord.decode(buf[0..len]);
    }

    /// Best effort: a host that keeps no extended attributes (or none on this
    /// kind of file) shows the host permissions and the default owner instead.
    fn writeAttrs(self: Target, rec: AttrRecord) void {
        if (!xattr.supported) return;
        const bytes = rec.encode();
        switch (self) {
            .file => |file| if (rec.isEmpty())
                xattr.fremove(file.handle, AttrRecord.xattr_name)
            else {
                _ = xattr.fset(file.handle, AttrRecord.xattr_name, &bytes);
            },
            .place => |at| {
                const c_path = std.posix.toPosixPath(at.path) catch return;
                if (rec.isEmpty())
                    xattr.remove(&c_path, AttrRecord.xattr_name, at.is_root)
                else {
                    _ = xattr.set(&c_path, AttrRecord.xattr_name, &bytes, at.is_root);
                }
            },
        }
    }
};

const Qid = struct {
    type: u8,
    version: u32 = 0,
    path: u64,
};

const P9Stat = struct {
    qid: Qid,
    mode: u32,
    uid: u32 = 0,
    gid: u32 = 0,
    nlink: u64 = 1,
    rdev: u64 = 0,
    size: u64 = 0,
    blksize: u64 = 4096,
    blocks: u64 = 1,
    atime_sec: u64 = 0,
    atime_nsec: u64 = 0,
    mtime_sec: u64 = 0,
    mtime_nsec: u64 = 0,
    ctime_sec: u64 = 0,
    ctime_nsec: u64 = 0,
};

const P9Error = error{
    NoEnt,
    Io,
    Proto,
    NotDir,
    IsDir,
    Perm,
    Exist,
    Invalid,
    NoSpace,
    NotEmpty,
    Unsupported,
    NameTooLong,
    Stale,
};

pub fn service(
    allocator: std.mem.Allocator,
    io: std.Io,
    backend: *Backend,
    mem: *memory.MachineMemory,
    bus: *devices.DeviceBus,
    dev: *devices.VirtioDevice,
    queue: *devices.VirtioDevice.Queue,
    desc_index: u16,
    stats: virtq.ChainStats,
    profile_counters: ?*profile.Counters,
) !void {
    if (stats.read_size < 7) {
        try sendError(mem, bus, dev, queue, desc_index, 0, p9_eproto);
        return;
    }

    try backend.request_scratch.resize(allocator, stats.read_size);
    const request = backend.request_scratch.items;
    try virtq.copyFromChain(mem, queue, desc_index, 0, request);

    const declared_size = std.mem.readInt(u32, request[0..4], .little);
    if (declared_size < 7 or declared_size > request.len) {
        try sendError(mem, bus, dev, queue, desc_index, 0, p9_eproto);
        return;
    }

    const id = request[4];
    const tag = std.mem.readInt(u16, request[5..7], .little);
    var reader = P9Reader{ .data = request[7..declared_size] };
    const payload = &backend.reply_scratch;
    payload.clearRetainingCapacity();

    const result = handleRequest(allocator, io, backend, &reader, payload, id, profile_counters);
    if (result) |_| {
        try sendReply(mem, bus, dev, queue, desc_index, id +% 1, tag, payload.items);
    } else |err| {
        try sendError(mem, bus, dev, queue, desc_index, tag, p9Errno(err));
    }
}

pub fn handleRequest(
    allocator: std.mem.Allocator,
    io: std.Io,
    backend: *Backend,
    reader: *P9Reader,
    out: *std.ArrayList(u8),
    id: u8,
    profile_counters: ?*profile.Counters,
) !void {
    if (backend.mapsOwnership()) backend.foldModeDb(allocator, io) else try backend.refreshWorkspaceModes(allocator, io);
    // An empty share answers only what reads its (synthetic) root: statfs,
    // lopen, getattr, readdir, version, attach, walk and clunk.
    if (backend.absent and id != 100) return P9Error.NoEnt;
    if (backend.empty and switch (id) {
        8, 12, 24, 40, 100, 104, 110, 120 => false,
        else => true,
    }) return P9Error.Perm;
    switch (id) {
        8 => {
            _ = try reader.readU32();
            try appendStatFs(allocator, io, backend.*, out);
        },
        12 => {
            const fid = try reader.readU32();
            const flags = try reader.readU32();
            const file = try backend.findNamed(fid);
            const st = try statPath(io, backend.*, file.path, file.uid);
            if ((flags & p9_o_directory) != 0 and (st.qid.type & p9_qtdir) == 0) return P9Error.NotDir;
            if (backend.isInfoPath(file.path) and accessMode(flags) != p9_o_rdonly) return P9Error.Perm;
            file.closeHostFile(io);
            if ((st.qid.type & p9_qtdir) == 0 and !backend.isInfoPath(file.path)) {
                const at = try backend.place(io, file.path);
                var host_file = std.Io.Dir.cwd().openFile(io, at.path, openOptionsFromP9(flags)) catch |err| return mapFileError(err);
                var keep_host_file = false;
                defer if (!keep_host_file) host_file.close(io);
                if ((flags & p9_o_trunc) != 0 and accessMode(flags) != p9_o_rdonly) {
                    host_file.setLength(io, 0) catch |err| return mapFileError(err);
                }
                file.host_file = host_file;
                keep_host_file = true;
            }
            file.opened = true;
            file.is_dir = (st.qid.type & p9_qtdir) != 0;
            file.readable = accessMode(flags) != p9_o_wronly;
            file.writable = accessMode(flags) == p9_o_wronly or accessMode(flags) == p9_o_rdwr;
            file.append = (flags & p9_o_append) != 0;
            file.inode = st.qid.path;
            try appendQid(allocator, out, st.qid);
            try appendU32(allocator, out, backend.msize - 24);
        },
        14 => {
            const fid = try reader.readU32();
            const name = try reader.readString();
            const flags = try reader.readU32();
            const mode = try reader.readU32();
            const gid = try reader.readU32();
            const file = try backend.findNamed(fid);
            const uid = file.uid;
            const path = try childPath(allocator, backend.*, file.path, name);
            defer allocator.free(path);
            if (isHiddenMetaPath(path)) return P9Error.Perm;
            if (backend.isInfoPath(path)) return P9Error.Perm;
            const at = try backend.place(io, path);
            const existed = if (at.stat(io)) |_| true else |_| false;
            if (existed and (flags & p9_o_excl) != 0) return P9Error.Exist;
            const read = accessMode(flags) == p9_o_rdonly or accessMode(flags) == p9_o_rdwr;
            // Either way a symlink of that name is not followed.
            var created = (if (existed) std.Io.Dir.cwd().openFile(io, at.path, .{
                .mode = if (read) .read_write else .write_only,
                .allow_directory = false,
                .follow_symlinks = false,
            }) else std.Io.Dir.cwd().createFile(io, at.path, .{
                .read = read,
                .exclusive = true,
                .permissions = permissionsFromMode(if (backend.mapsOwnership()) hostBitsFor(mode, false) else mode),
            })) catch |err| return mapFileError(err);
            var keep_created = false;
            defer if (!keep_created) created.close(io);
            if (existed and (flags & p9_o_trunc) != 0) created.setLength(io, 0) catch |err| return mapFileError(err);
            if (!existed) {
                try backend.workspaceModeSet(allocator, io, path, mode);
                backend.adoptCreated(io, .{ .file = created }, mode, false, uid, gid);
            }
            const st = try statPath(io, backend.*, path, uid);
            try backend.setFid(allocator, io, fid, path, uid);
            const updated = backend.find(fid).?;
            updated.host_file = created;
            keep_created = true;
            updated.opened = true;
            updated.is_dir = false;
            updated.readable = accessMode(flags) != p9_o_wronly;
            updated.writable = true;
            updated.append = (flags & p9_o_append) != 0;
            updated.inode = st.qid.path;
            try appendQid(allocator, out, st.qid);
            try appendU32(allocator, out, backend.msize - 24);
        },
        16 => {
            const fid = try reader.readU32();
            const name = try reader.readString();
            const target = try reader.readString();
            const gid = try reader.readU32();
            const file = try backend.findNamed(fid);
            const path = try childPath(allocator, backend.*, file.path, name);
            defer allocator.free(path);
            if (isHiddenMetaPath(path)) return P9Error.Perm;
            const at = try backend.place(io, path);
            std.Io.Dir.cwd().symLink(io, target, at.path, .{}) catch |err| return mapFileError(err);
            // Owner only (symlink modes mean nothing); some hosts keep no
            // attributes on symlinks, and then the default owner shows.
            if (backend.recordsAttrs()) {
                const rec = backend.attrRecordFor(.{}, null, 0, file.uid, gid);
                if (!rec.isEmpty()) (Target{ .place = at }).writeAttrs(rec);
            }
            const st = try statPath(io, backend.*, path, file.uid);
            try appendQid(allocator, out, st.qid);
        },
        22 => {
            const fid = try reader.readU32();
            const file = try backend.findNamed(fid);
            if (isHiddenMetaPath(file.path)) return P9Error.NoEnt;
            if (backend.isInfoPath(file.path)) return P9Error.Invalid;
            const at = try backend.place(io, file.path);
            var target_buf: [1024]u8 = undefined;
            const len = std.Io.Dir.cwd().readLink(io, at.path, &target_buf) catch |err| return mapFileError(err);
            try appendString(allocator, out, target_buf[0..len]);
        },
        24 => {
            const fid = try reader.readU32();
            const mask = try reader.readU64();
            const file = backend.find(fid) orelse return P9Error.Proto;
            const st = try statFid(io, backend.*, file);
            try appendGetAttr(allocator, out, mask, st);
        },
        26 => {
            const fid = try reader.readU32();
            const mask = try reader.readU32();
            const mode = try reader.readU32();
            const new_uid = try reader.readU32();
            const new_gid = try reader.readU32();
            const size = try reader.readU64();
            const atime_sec = try reader.readU64();
            const atime_nsec = try reader.readU64();
            const mtime_sec = try reader.readU64();
            const mtime_nsec = try reader.readU64();
            const file = backend.find(fid) orelse return P9Error.Proto;
            if (backend.isInfoPath(file.path)) return P9Error.Perm;
            const target = try backend.targetOf(io, file);
            const stat = target.stat(io) catch |err| return mapFileError(err);
            const is_link = stat.kind == .sym_link;
            if ((mask & p9_setattr_size) != 0) {
                if (file.host_file != null and file.writable) {
                    file.host_file.?.setLength(io, size) catch |err| return mapFileError(err);
                } else {
                    if (file.gone != 0) return P9Error.NoEnt;
                    const at = try backend.place(io, file.path);
                    var host_file = std.Io.Dir.cwd().openFile(io, at.path, .{
                        .mode = .read_write,
                        .allow_directory = false,
                        .follow_symlinks = false,
                    }) catch |err| return mapFileError(err);
                    defer host_file.close(io);
                    host_file.setLength(io, size) catch |err| return mapFileError(err);
                }
            }
            if (backend.mapsOwnership() and (mask & (p9_setattr_mode | p9_setattr_uid | p9_setattr_gid)) != 0) {
                const want_mode: ?u32 = if ((mask & p9_setattr_mode) != 0 and !is_link) mode else null;
                const bits = if (want_mode) |m| hostBitsFor(m, stat.kind == .directory) else hostPermissionBits(stat.permissions);
                if (want_mode != null) target.setPermissions(io, bits) catch |err| return mapFileError(err);
                if (backend.recordsAttrs()) {
                    const prev = target.readAttrs() orelse AttrRecord{};
                    const rec = backend.attrRecordFor(
                        prev,
                        want_mode,
                        bits,
                        if ((mask & p9_setattr_uid) != 0) new_uid else null,
                        if ((mask & p9_setattr_gid) != 0) new_gid else null,
                    );
                    if (!std.meta.eql(rec, prev)) target.writeAttrs(rec);
                }
                // The none model takes chown and keeps the configured owner.
            } else if ((mask & p9_setattr_mode) != 0) {
                if (backend.is_workspace and backend.workspace_mode_db_enabled) {
                    if (file.gone == 0) try backend.workspaceModeSet(allocator, io, file.path, mode);
                } else if (!is_link) {
                    target.setPermissions(io, mode) catch |err| return mapFileError(err);
                }
            }
            // Last: what is above changes the times too.
            if ((mask & (p9_setattr_atime | p9_setattr_mtime)) != 0 and builtin.target.os.tag != .wasi) {
                const atime = timestampToSet(mask, p9_setattr_atime, p9_setattr_atime_set, atime_sec, atime_nsec);
                const mtime = timestampToSet(mask, p9_setattr_mtime, p9_setattr_mtime_set, mtime_sec, mtime_nsec);
                switch (target) {
                    .file => |host_file| host_file.setTimestamps(io, .{ .access_timestamp = atime, .modify_timestamp = mtime }) catch |err| return mapFileError(err),
                    .place => |at| std.Io.Dir.cwd().setTimestamps(io, at.path, .{
                        .follow_symlinks = at.is_root,
                        .access_timestamp = atime,
                        .modify_timestamp = mtime,
                    }) catch |err| return mapFileError(err),
                }
            }
        },
        30 => return P9Error.Unsupported,
        40 => {
            const fid = try reader.readU32();
            const offset = try reader.readU64();
            const count = try reader.readU32();
            const file = try backend.findNamed(fid);
            if (!file.opened or !file.is_dir) return P9Error.Proto;
            const count_pos = out.items.len;
            try appendU32(allocator, out, 0);
            const before = out.items.len;
            try readDirectory(allocator, io, backend.*, file.path, offset, count, out);
            const written: u32 = @intCast(out.items.len - before);
            std.mem.writeInt(u32, out.items[count_pos..][0..4], written, .little);
        },
        50 => {
            _ = try reader.readU32();
        },
        52, 54 => return P9Error.Unsupported,
        72 => {
            const fid = try reader.readU32();
            const name = try reader.readString();
            const mode = try reader.readU32();
            const gid = try reader.readU32();
            const file = try backend.findNamed(fid);
            const path = try childPath(allocator, backend.*, file.path, name);
            defer allocator.free(path);
            if (isHiddenMetaPath(path)) return P9Error.Perm;
            const at = try backend.place(io, path);
            const host_mode = if (backend.mapsOwnership()) hostBitsFor(mode, true) else mode;
            std.Io.Dir.cwd().createDir(io, at.path, permissionsFromMode(host_mode)) catch |err| return mapFileError(err);
            try backend.workspaceModeSet(allocator, io, path, mode);
            backend.adoptCreated(io, .{ .place = at }, mode, true, file.uid, gid);
            const st = try statPath(io, backend.*, path, file.uid);
            try appendQid(allocator, out, st.qid);
        },
        74 => {
            const fid = try reader.readU32();
            const name = try reader.readString();
            const new_fid = try reader.readU32();
            const new_name = try reader.readString();
            const file = try backend.findNamed(fid);
            const new_file = try backend.findNamed(new_fid);
            const old_path = try childPath(allocator, backend.*, file.path, name);
            defer allocator.free(old_path);
            const new_path = try childPath(allocator, backend.*, new_file.path, new_name);
            defer allocator.free(new_path);
            if (isHiddenMetaPath(old_path) or isHiddenMetaPath(new_path)) return P9Error.Perm;
            if (std.mem.eql(u8, old_path, new_path)) return;
            const from = try backend.place(io, old_path);
            const to = try backend.place(io, new_path);
            var moved = try backend.aliasesOf(allocator, io, old_path);
            defer moved.fids.deinit(allocator);
            var replaced = try backend.aliasesOf(allocator, io, new_path);
            defer replaced.fids.deinit(allocator);
            // One file by two names: hard links, or `mv readme README` on a host
            // that takes these for one name. Nothing is replaced then.
            const inode = backend.inodeAt(io, old_path);
            const is_same = inode != null and inode == backend.inodeAt(io, new_path);
            std.Io.Dir.cwd().rename(from.path, std.Io.Dir.cwd(), to.path, io) catch |err| return mapFileError(err);
            try backend.aliasesEnd(allocator, io, moved);
            try backend.aliasesEnd(allocator, io, replaced);
            if (!is_same) backend.fidsGone(new_path);
            try backend.fidsMoved(allocator, old_path, new_path);
            try backend.workspaceModeRenamePrefix(allocator, io, old_path, new_path);
        },
        76 => {
            const fid = try reader.readU32();
            const name = try reader.readString();
            const flags = try reader.readU32();
            const file = try backend.findNamed(fid);
            const path = try childPath(allocator, backend.*, file.path, name);
            defer allocator.free(path);
            if (isHiddenMetaPath(path)) return P9Error.Perm;
            const at = try backend.place(io, path);
            var aliases = try backend.aliasesOf(allocator, io, path);
            defer aliases.fids.deinit(allocator);
            if ((flags & p9_at_removedir) != 0) {
                std.Io.Dir.cwd().deleteDir(io, at.path) catch |err| return mapFileError(err);
            } else {
                std.Io.Dir.cwd().deleteFile(io, at.path) catch |err| return mapFileError(err);
            }
            try backend.aliasesEnd(allocator, io, aliases);
            backend.fidsGone(path);
            backend.workspaceModeRemovePrefix(allocator, io, path);
        },
        100 => {
            const msize = try reader.readU32();
            _ = try reader.readString();
            backend.msize = @max(msize, 8192);
            try appendU32(allocator, out, backend.msize);
            try appendString(allocator, out, "9P2000.L");
        },
        104 => {
            const fid = try reader.readU32();
            _ = try reader.readU32();
            _ = try reader.readString();
            _ = try reader.readString();
            const raw_uid = try reader.readU32();
            const uid = if (raw_uid == std.math.maxInt(u32)) 0 else raw_uid;
            try backend.setFid(allocator, io, fid, backend.root_path, uid);
            try appendQid(allocator, out, backend.rootQid(io));
        },
        108 => {
            _ = try reader.readU16();
        },
        110 => {
            const fid = try reader.readU32();
            const newfid = try reader.readU32();
            const nwname = try reader.readU16();
            const file = backend.find(fid) orelse return P9Error.Proto;
            const uid = file.uid;
            const gone = file.gone;

            // Paths in two stack buffers by turns, the qids in an array: only
            // the new fid's path is allocated.
            if (nwname > max_walk_names) return P9Error.Proto;
            var path_bufs: [2][std.fs.max_path_bytes]u8 = undefined;
            var current_path: []const u8 = file.path;
            var qids: [max_walk_names]Qid = undefined;
            var walked: usize = 0;
            while (walked < nwname) : (walked += 1) {
                const name = try reader.readString();
                const next_path = try walkPathInto(&path_bufs[walked % 2], backend.*, current_path, name);
                if (gone != 0) break;
                const st = statPath(io, backend.*, next_path, uid) catch break;
                qids[walked] = st.qid;
                current_path = next_path;
            }

            try backend.setFid(allocator, io, newfid, current_path, uid);
            backend.find(newfid).?.gone = gone;
            try appendU16(allocator, out, @intCast(walked));
            for (qids[0..walked]) |qid| try appendQid(allocator, out, qid);
        },
        116 => {
            const fid = try reader.readU32();
            const offset = try reader.readU64();
            const count = try reader.readU32();
            const file = backend.find(fid) orelse return P9Error.Proto;
            if (!file.opened) return P9Error.Proto;
            if (!file.readable) return P9Error.Perm;
            const count_pos = out.items.len;
            try appendU32(allocator, out, 0);
            const before = out.items.len;
            try readFile(allocator, io, backend.*, file, offset, count, out);
            const written: u32 = @intCast(out.items.len - before);
            if (profile_counters) |counters| {
                counters.virtio_9p_read_reqs +|= 1;
                counters.virtio_9p_read_request_bytes +|= count;
                counters.virtio_9p_read_reply_bytes +|= written;
                counters.virtio_9p_read_max_request = @max(counters.virtio_9p_read_max_request, count);
                counters.virtio_9p_read_max_reply = @max(counters.virtio_9p_read_max_reply, written);
            }
            std.mem.writeInt(u32, out.items[count_pos..][0..4], written, .little);
        },
        118 => {
            const fid = try reader.readU32();
            const offset = try reader.readU64();
            const count = try reader.readU32();
            const data = try reader.readBytes(count);
            const file = backend.find(fid) orelse return P9Error.Proto;
            if (!file.opened or !file.writable) return P9Error.Perm;
            const written = try writeFile(io, backend.*, file, offset, data);
            if (profile_counters) |counters| {
                counters.virtio_9p_write_reqs +|= 1;
                counters.virtio_9p_write_request_bytes +|= count;
                counters.virtio_9p_write_reply_bytes +|= written;
                counters.virtio_9p_write_max_request = @max(counters.virtio_9p_write_max_request, count);
                counters.virtio_9p_write_max_reply = @max(counters.virtio_9p_write_max_reply, written);
            }
            try appendU32(allocator, out, written);
        },
        120 => {
            const fid = try reader.readU32();
            backend.deleteFid(allocator, io, fid);
        },
        else => return P9Error.Proto,
    }
}

fn sendReply(
    mem: *memory.MachineMemory,
    bus: *devices.DeviceBus,
    dev: *devices.VirtioDevice,
    queue: *devices.VirtioDevice.Queue,
    desc_index: u16,
    id: u8,
    tag: u16,
    payload: []const u8,
) !void {
    const reply_len = payload.len + 7;
    // The header, then the payload, straight into the guest's buffer.
    var header: [7]u8 = undefined;
    std.mem.writeInt(u32, header[0..4], @intCast(reply_len), .little);
    header[4] = id;
    std.mem.writeInt(u16, header[5..7], tag, .little);
    try virtq.copyToChain(mem, queue, desc_index, 0, &header);
    try virtq.copyToChain(mem, queue, desc_index, 7, payload);
    try virtq.consume(mem, queue, desc_index, @intCast(reply_len));
    bus.raiseVirtioUsedBufferInterrupt(dev);
}

fn sendError(
    mem: *memory.MachineMemory,
    bus: *devices.DeviceBus,
    dev: *devices.VirtioDevice,
    queue: *devices.VirtioDevice.Queue,
    desc_index: u16,
    tag: u16,
    errno: u32,
) !void {
    var reply: [11]u8 = undefined;
    std.mem.writeInt(u32, reply[0..4], reply.len, .little);
    reply[4] = 7;
    std.mem.writeInt(u16, reply[5..7], tag, .little);
    std.mem.writeInt(u32, reply[7..11], errno, .little);
    try virtq.copyToChain(mem, queue, desc_index, 0, &reply);
    try virtq.consume(mem, queue, desc_index, reply.len);
    bus.raiseVirtioUsedBufferInterrupt(dev);
}

fn p9Errno(err: anyerror) u32 {
    return switch (err) {
        P9Error.NoEnt => p9_enoent,
        P9Error.NotDir => p9_enotdir,
        P9Error.IsDir => p9_eisdir,
        P9Error.Perm => p9_eperm,
        P9Error.Exist => p9_eexist,
        P9Error.Invalid => p9_einval,
        P9Error.NoSpace => p9_enospc,
        P9Error.NotEmpty => p9_enotempty,
        P9Error.Unsupported => p9_eopnotsupp,
        P9Error.Proto => p9_eproto,
        P9Error.NameTooLong => p9_enametoolong,
        P9Error.Stale => p9_estale,
        else => p9_eio,
    };
}

fn appendStatFs(allocator: std.mem.Allocator, io: std.Io, backend: Backend, out: *std.ArrayList(u8)) !void {
    if (backend.is_workspace) {
        const st = try workspaceStatFs(allocator, io, backend);
        try appendU32(allocator, out, 0);
        try appendU32(allocator, out, @intCast(st.bsize));
        try appendU64(allocator, out, st.blocks);
        try appendU64(allocator, out, st.bfree);
        try appendU64(allocator, out, st.bfree);
        try appendU64(allocator, out, st.blocks);
        try appendU64(allocator, out, st.bfree);
        try appendU64(allocator, out, 0);
        try appendU32(allocator, out, 255);
        return;
    }

    try appendU32(allocator, out, 0);
    try appendU32(allocator, out, 4096);
    try appendU64(allocator, out, 1024 * 1024);
    try appendU64(allocator, out, 1024 * 1024);
    try appendU64(allocator, out, 1024 * 1024);
    try appendU64(allocator, out, 1024 * 1024);
    try appendU64(allocator, out, 1024 * 1024);
    try appendU64(allocator, out, 0);
    try appendU32(allocator, out, 255);
}

const StatFs = struct {
    bsize: u64,
    blocks: u64,
    bfree: u64,
};

fn workspaceStatFs(allocator: std.mem.Allocator, io: std.Io, backend: Backend) !StatFs {
    var usage = backend.workspace_statfs_usage_bytes;
    if (backend.root_path.len != 0) {
        usage = try estimateTreeUsageBytes(allocator, io, backend.root_path, true);
    }

    var quota: u64 = if (backend.workspace_has_statfs_quota) backend.workspace_statfs_quota_bytes else 0;
    if (quota > 0 and quota < workspace_statfs_min_quota) quota = workspace_statfs_min_quota;
    if (quota == 0) {
        quota = if (usage >= workspace_statfs_min_quota)
            usage *| 2
        else
            workspace_statfs_min_quota;
    }
    if (usage > quota) usage = quota;

    const blocks = @divCeil(quota, workspace_statfs_bsize);
    const used_blocks = @min(@divCeil(usage, workspace_statfs_bsize), blocks);
    return .{
        .bsize = workspace_statfs_bsize,
        .blocks = blocks,
        .bfree = blocks - used_blocks,
    };
}

/// What a fid shows: its open file, or what is at its path.
fn statFid(io: std.Io, backend: Backend, fid: *const Fid) !P9Stat {
    const by_path = !fid.opened or fid.is_dir or backend.isInfoPath(fid.path);
    if (by_path and fid.gone == 0) return statPath(io, backend, fid.path, fid.uid);
    const target = try backend.targetOf(io, fid);
    return statTarget(io, backend, target, if (fid.gone == 0) fid.path else null, fid.uid);
}

fn statPath(io: std.Io, backend: Backend, path: []const u8, attach_uid: u32) !P9Stat {
    if (isHiddenMetaPath(path)) return P9Error.NoEnt;
    const owner = backend.defaultOwner(attach_uid);
    if (backend.isInfoRoot(path)) {
        return .{
            .qid = .{ .type = p9_qtdir, .path = 2 },
            .mode = p9_s_ifdir | 0o777,
            .uid = owner.uid,
            .gid = owner.gid,
            .nlink = 1,
            .size = 0,
            .blocks = 1,
        };
    }

    if (backend.empty) return P9Error.NoEnt;

    if (backend.isInfoPath(path)) {
        const size = backend.info_text.len;
        return .{
            .qid = .{ .type = 0, .path = 1 },
            .mode = p9_s_ifreg | 0o777,
            .uid = owner.uid,
            .gid = owner.gid,
            .size = size,
            .blocks = (size + 511) / 512,
        };
    }

    const at = backend.place(io, path) catch return P9Error.NoEnt;
    return statTarget(io, backend, .{ .place = at }, path, attach_uid) catch |err| {
        if (!at.is_root) return err;
        return .{
            .qid = .{ .type = p9_qtdir, .path = 2 },
            .mode = p9_s_ifdir | 0o777,
            .uid = owner.uid,
            .gid = owner.gid,
            .nlink = 1,
            .size = 0,
            .blocks = 1,
        };
    };
}

/// `path` is null for a file that has none any more.
fn statTarget(io: std.Io, backend: Backend, target: Target, path: ?[]const u8, attach_uid: u32) !P9Stat {
    const owner = backend.defaultOwner(attach_uid);
    var st = p9StatFromHost(target.stat(io) catch return P9Error.NoEnt, owner.uid);
    st.gid = owner.gid;
    if (path) |p| if (backend.workspaceModeGet(backend.workspaceRelPath(p))) |saved_mode| {
        st.mode = (st.mode & ~@as(u32, 0o777)) | (saved_mode & 0o777);
    };
    if (backend.recordsAttrs()) if (target.readAttrs()) |rec| {
        if (rec.mode) |mode| st.mode = (st.mode & ~@as(u32, 0o7777)) | (mode & 0o7777);
        if (rec.uid) |uid| st.uid = uid;
        if (rec.gid) |gid| st.gid = gid;
    };
    return st;
}

fn statHost(io: std.Io, path: []const u8) !std.Io.File.Stat {
    return std.Io.Dir.cwd().statFile(io, hostPath(path), .{ .follow_symlinks = false });
}

fn p9StatFromHost(stat: std.Io.File.Stat, uid: u32) P9Stat {
    const size = stat.size;
    const atime = stat.atime orelse std.Io.Timestamp.zero;
    const mode = modeFromKind(stat.kind) | hostPermissionBits(stat.permissions);
    const block_size = if (stat.block_size == 0) 4096 else stat.block_size;
    return .{
        .qid = qidFromStat(stat),
        .mode = mode,
        .uid = uid,
        .gid = uid,
        .nlink = stat.nlink,
        .size = size,
        .blksize = block_size,
        .blocks = (size + 511) / 512,
        .atime_sec = timestampSec(atime),
        .atime_nsec = timestampNsec(atime),
        .mtime_sec = timestampSec(stat.mtime),
        .mtime_nsec = timestampNsec(stat.mtime),
        .ctime_sec = timestampSec(stat.ctime),
        .ctime_nsec = timestampNsec(stat.ctime),
    };
}

fn qidFromStat(stat: std.Io.File.Stat) Qid {
    return .{
        .type = qidTypeFromKind(stat.kind),
        .path = stat.inode,
    };
}

fn qidTypeFromKind(kind: std.Io.File.Kind) u8 {
    return switch (kind) {
        .directory => p9_qtdir,
        .sym_link => p9_qtsymlink,
        else => 0,
    };
}

fn modeFromKind(kind: std.Io.File.Kind) u32 {
    return switch (kind) {
        .block_device => p9_s_ifblk,
        .character_device => p9_s_ifchr,
        .directory => p9_s_ifdir,
        .named_pipe => p9_s_ififo,
        .sym_link => p9_s_iflnk,
        .unix_domain_socket => p9_s_ifsock,
        else => p9_s_ifreg,
    };
}

fn dirTypeFromKind(kind: std.Io.File.Kind) u8 {
    return switch (kind) {
        .block_device => dt_blk,
        .character_device => dt_chr,
        .directory => dt_dir,
        .named_pipe => dt_fifo,
        .sym_link => dt_lnk,
        .file => dt_reg,
        .unix_domain_socket => dt_sock,
        else => dt_unknown,
    };
}

fn timestampSec(ts: std.Io.Timestamp) u64 {
    if (ts.nanoseconds <= 0) return 0;
    return @intCast(@divTrunc(ts.nanoseconds, std.time.ns_per_s));
}

fn timestampNsec(ts: std.Io.Timestamp) u64 {
    if (ts.nanoseconds <= 0) return 0;
    return @intCast(@mod(ts.nanoseconds, std.time.ns_per_s));
}

/// A time of Tsetattr: `bit` asks for it, and `set_bit` for the time given
/// instead of the host's now.
fn timestampToSet(mask: u32, bit: u32, set_bit: u32, sec: u64, nsec: u64) std.Io.File.SetTimestamp {
    if ((mask & bit) == 0) return .unchanged;
    if ((mask & set_bit) == 0) return .now;
    // Seconds before 1970 come as a negative number's bits.
    const seconds: i64 = @bitCast(sec);
    return .{ .new = .{ .nanoseconds = @as(i96, seconds) * std.time.ns_per_s + @min(nsec, std.time.ns_per_s - 1) } };
}

/// Names in one walk at most (9P's MAXWELEM).
const max_walk_names = 16;

/// walkPath into `buf`.
fn walkPathInto(buf: []u8, backend: Backend, base: []const u8, name: []const u8) ![]const u8 {
    if (name.len == 0 or std.mem.eql(u8, name, ".")) return copyPath(buf, base);
    if (std.mem.indexOfScalar(u8, name, '/') != null) return P9Error.Proto;
    if (std.mem.eql(u8, name, "..")) {
        if (std.mem.eql(u8, base, backend.root_path) or std.mem.eql(u8, base, "/")) return copyPath(buf, base);
        return copyPath(buf, std.fs.path.dirname(base) orelse backend.root_path);
    }
    if (base.len == 0) return copyPath(buf, name);
    const sep: []const u8 = if (base[base.len - 1] == '/') "" else "/";
    return std.fmt.bufPrint(buf, "{s}{s}{s}", .{ base, sep, name }) catch P9Error.NameTooLong;
}

fn copyPath(buf: []u8, path: []const u8) ![]const u8 {
    if (path.len > buf.len) return P9Error.NameTooLong;
    @memcpy(buf[0..path.len], path);
    return buf[0..path.len];
}

fn walkPath(allocator: std.mem.Allocator, backend: Backend, base: []const u8, name: []const u8) ![]u8 {
    if (name.len == 0 or std.mem.eql(u8, name, ".")) return allocator.dupe(u8, base);
    if (std.mem.indexOfScalar(u8, name, '/') != null) return P9Error.Proto;
    if (std.mem.eql(u8, name, "..")) {
        if (std.mem.eql(u8, base, backend.root_path) or std.mem.eql(u8, base, "/")) {
            return allocator.dupe(u8, base);
        }
        return allocator.dupe(u8, std.fs.path.dirname(base) orelse backend.root_path);
    }
    if (std.mem.eql(u8, base, "/")) {
        return std.fs.path.join(allocator, &.{ "/", name });
    }
    return std.fs.path.join(allocator, &.{ base, name });
}

fn childPath(allocator: std.mem.Allocator, backend: Backend, base: []const u8, name: []const u8) ![]u8 {
    if (name.len == 0 or std.mem.indexOfScalar(u8, name, '/') != null or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) {
        return P9Error.Proto;
    }
    return walkPath(allocator, backend, base, name);
}

fn accessMode(flags: u32) u32 {
    return flags & p9_o_noaccess;
}

fn openOptionsFromP9(flags: u32) std.Io.Dir.OpenFileOptions {
    const mode: std.Io.Dir.OpenFileOptions.Mode = switch (accessMode(flags)) {
        p9_o_wronly => .write_only,
        p9_o_rdwr => .read_write,
        else => .read_only,
    };
    // The guest resolves its symlinks itself.
    return .{ .mode = mode, .allow_directory = false, .follow_symlinks = false };
}

fn permissionsFromMode(mode: u32) std.Io.File.Permissions {
    if (builtin.target.os.tag == .wasi) {
        return .default_file;
    }
    return std.Io.File.Permissions.fromMode(@intCast(mode & 0o777));
}

fn hostPermissionBits(permissions: std.Io.File.Permissions) u32 {
    if (builtin.target.os.tag == .wasi) {
        return 0o777;
    }
    return @intCast(permissions.toMode() & 0o777);
}

fn hostPath(path: []const u8) []const u8 {
    if (builtin.target.os.tag != .wasi) return path;
    if (path.len == 0) return path;
    if (path[0] != '/') return path;
    const relative = path[1..];
    return if (relative.len == 0) "." else relative;
}

fn trimLeadingSlash(path: []const u8) []const u8 {
    var start: usize = 0;
    while (start < path.len and path[start] == '/') : (start += 1) {}
    return path[start..];
}

fn pathEqualsOrBelow(path: []const u8, prefix: []const u8) bool {
    if (std.mem.eql(u8, path, prefix)) return true;
    return std.mem.startsWith(u8, path, prefix) and path.len > prefix.len and path[prefix.len] == '/';
}

/// The start of `path` that some host may take for `of`, though it is spelled
/// in another way.
fn aliasIn(path: []const u8, of: []const u8) ?[]const u8 {
    var theirs = std.mem.splitScalar(u8, path, '/');
    var ours = std.mem.splitScalar(u8, of, '/');
    while (ours.next()) |name| if (!mayBeSameName(theirs.next() orelse return null, name)) return null;
    const start = if (theirs.index) |next| path[0 .. next - 1] else path;
    return if (std.mem.eql(u8, start, of)) null else start;
}

fn mayBeSameName(a: []const u8, b: []const u8) bool {
    if (std.ascii.eqlIgnoreCase(a, b)) return true;
    for ([_][]const u8{ a, b }) |name| {
        for (name) |byte| if (!std.ascii.isAscii(byte)) return true;
    }
    return false;
}

fn isHiddenMetaPath(path: []const u8) bool {
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, workspace_meta_dir)) return true;
    }
    return false;
}

fn estimateTreeUsageBytes(allocator: std.mem.Allocator, io: std.Io, path: []const u8, follow: bool) !u64 {
    var dir = std.Io.Dir.cwd().openDir(io, hostPath(path), .{
        .access_sub_paths = false,
        .iterate = true,
        .follow_symlinks = follow,
    }) catch return 0;
    defer dir.close(io);

    var total: u64 = 0;
    var iter = dir.iterate();
    while (iter.next(io) catch null) |entry| {
        if (std.mem.eql(u8, entry.name, ".") or std.mem.eql(u8, entry.name, "..")) continue;
        const child_path = if (std.mem.eql(u8, path, "/"))
            try std.fs.path.join(allocator, &.{ "/", entry.name })
        else
            try std.fs.path.join(allocator, &.{ path, entry.name });
        defer allocator.free(child_path);

        const stat = statHost(io, child_path) catch continue;
        if (stat.kind == .directory) {
            total +|= try estimateTreeUsageBytes(allocator, io, child_path, false);
        } else if (stat.size > 0) {
            total +|= stat.size;
        }
    }
    return total;
}

fn mapFileError(err: anyerror) P9Error {
    return switch (err) {
        error.FileNotFound => P9Error.NoEnt,
        error.NotDir => P9Error.NotDir,
        error.IsDir => P9Error.IsDir,
        error.AccessDenied,
        error.PermissionDenied,
        error.ReadOnlyFileSystem,
        => P9Error.Perm,
        error.PathAlreadyExists => P9Error.Exist,
        error.NoSpaceLeft => P9Error.NoSpace,
        error.DirNotEmpty => P9Error.NotEmpty,
        error.NameTooLong,
        error.BadPathName,
        => P9Error.Invalid,
        else => P9Error.Io,
    };
}

fn readFile(
    allocator: std.mem.Allocator,
    io: std.Io,
    backend: Backend,
    fid: *Fid,
    offset: u64,
    count: u32,
    out: *std.ArrayList(u8),
) !void {
    if (isHiddenMetaPath(fid.path)) return P9Error.NoEnt;
    if (fid.is_dir) return P9Error.IsDir;
    const max_count: usize = @intCast(@min(count, backend.msize));
    if (backend.isInfoPath(fid.path)) {
        const start: usize = @intCast(@min(offset, backend.info_text.len));
        const end = @min(start + max_count, backend.info_text.len);
        try out.appendSlice(allocator, backend.info_text[start..end]);
        return;
    }

    const start = out.items.len;
    try out.resize(allocator, start + max_count);
    // A file that the machine had open when it was saved, and that was gone at the resume.
    const file = fid.host_file orelse return P9Error.Stale;
    const read_count = file.readPositionalAll(io, out.items[start..], offset) catch return P9Error.Io;
    try out.resize(allocator, start + read_count);
}

fn writeFile(
    io: std.Io,
    backend: Backend,
    fid: *Fid,
    offset: u64,
    data: []const u8,
) !u32 {
    if (isHiddenMetaPath(fid.path)) return P9Error.NoEnt;
    if (fid.is_dir) return P9Error.IsDir;
    if (backend.isInfoPath(fid.path)) return P9Error.Perm;
    const file = fid.host_file orelse return P9Error.Stale;
    const write_offset = if (fid.append) file.length(io) catch return P9Error.Io else offset;
    file.writePositionalAll(io, data, write_offset) catch return P9Error.Io;
    return @intCast(data.len);
}

fn readDirectory(
    allocator: std.mem.Allocator,
    io: std.Io,
    backend: Backend,
    path: []const u8,
    offset: u64,
    count: u32,
    out: *std.ArrayList(u8),
) !void {
    if (isHiddenMetaPath(path)) return P9Error.NoEnt;
    if (backend.isInfoRoot(path)) {
        if (backend.info_path) |info_path| {
            if (offset == 0) {
                const before = out.items.len;
                try appendDirEntry(allocator, out, .{ .type = 0, .path = 1 }, 1, dt_reg, std.fs.path.basename(info_path));
                if (out.items.len - before > count or out.items.len > before + count) {
                    try out.resize(allocator, before);
                }
            }
        }
        return;
    }

    const at = backend.place(io, path) catch return P9Error.NotDir;
    var dir = std.Io.Dir.cwd().openDir(io, at.path, .{
        .access_sub_paths = false,
        .iterate = true,
        .follow_symlinks = at.is_root,
    }) catch {
        if (std.mem.eql(u8, path, backend.root_path)) return;
        return P9Error.NotDir;
    };
    defer dir.close(io);

    var iter = dir.iterate();
    var entry_index: u64 = 0;
    while (try iter.next(io)) |entry| {
        if (std.mem.eql(u8, entry.name, workspace_meta_dir)) continue;
        if (entry_index >= offset) {
            const before = out.items.len;
            try appendDirEntry(allocator, out, .{
                .type = qidTypeFromKind(entry.kind),
                .path = entry.inode,
            }, entry_index + 1, dirTypeFromKind(entry.kind), entry.name);
            if (out.items.len - before > count or out.items.len > before + count) {
                try out.resize(allocator, before);
                return;
            }
        }
        entry_index += 1;
    }

    if (backend.info_path) |info_path| {
        if (std.mem.eql(u8, path, backend.root_path) and entry_index >= offset) {
            const name = std.fs.path.basename(info_path);
            const before = out.items.len;
            try appendDirEntry(allocator, out, .{ .type = 0, .path = 1 }, entry_index + 1, dt_reg, name);
            if (out.items.len - before > count or out.items.len > before + count) {
                try out.resize(allocator, before);
            }
        }
    }
}

pub const P9Reader = struct {
    data: []const u8,
    pos: usize = 0,

    fn readU16(self: *P9Reader) !u16 {
        if (self.pos + 2 > self.data.len) return P9Error.Proto;
        const value = std.mem.readInt(u16, self.data[self.pos..][0..2], .little);
        self.pos += 2;
        return value;
    }

    fn readU32(self: *P9Reader) !u32 {
        if (self.pos + 4 > self.data.len) return P9Error.Proto;
        const value = std.mem.readInt(u32, self.data[self.pos..][0..4], .little);
        self.pos += 4;
        return value;
    }

    fn readU64(self: *P9Reader) !u64 {
        if (self.pos + 8 > self.data.len) return P9Error.Proto;
        const value = std.mem.readInt(u64, self.data[self.pos..][0..8], .little);
        self.pos += 8;
        return value;
    }

    fn readString(self: *P9Reader) ![]const u8 {
        const len = try self.readU16();
        if (self.pos + len > self.data.len) return P9Error.Proto;
        const value = self.data[self.pos..][0..len];
        self.pos += len;
        return value;
    }

    fn readBytes(self: *P9Reader, len: usize) ![]const u8 {
        if (self.pos + len > self.data.len) return P9Error.Proto;
        const value = self.data[self.pos..][0..len];
        self.pos += len;
        return value;
    }
};

fn appendU8(allocator: std.mem.Allocator, out: *std.ArrayList(u8), value: u8) !void {
    try out.append(allocator, value);
}

fn appendU16(allocator: std.mem.Allocator, out: *std.ArrayList(u8), value: u16) !void {
    var buf: [2]u8 = undefined;
    std.mem.writeInt(u16, &buf, value, .little);
    try out.appendSlice(allocator, &buf);
}

fn appendU32(allocator: std.mem.Allocator, out: *std.ArrayList(u8), value: u32) !void {
    var buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &buf, value, .little);
    try out.appendSlice(allocator, &buf);
}

fn appendU64(allocator: std.mem.Allocator, out: *std.ArrayList(u8), value: u64) !void {
    var buf: [8]u8 = undefined;
    std.mem.writeInt(u64, &buf, value, .little);
    try out.appendSlice(allocator, &buf);
}

fn appendString(allocator: std.mem.Allocator, out: *std.ArrayList(u8), value: []const u8) !void {
    try appendU16(allocator, out, @intCast(value.len));
    try out.appendSlice(allocator, value);
}

fn appendQid(allocator: std.mem.Allocator, out: *std.ArrayList(u8), qid: Qid) !void {
    try appendU8(allocator, out, qid.type);
    try appendU32(allocator, out, qid.version);
    try appendU64(allocator, out, qid.path);
}

fn appendGetAttr(allocator: std.mem.Allocator, out: *std.ArrayList(u8), mask: u64, st: P9Stat) !void {
    try appendU64(allocator, out, mask);
    try appendQid(allocator, out, st.qid);
    try appendU32(allocator, out, st.mode);
    try appendU32(allocator, out, st.uid);
    try appendU32(allocator, out, st.gid);
    try appendU64(allocator, out, st.nlink);
    try appendU64(allocator, out, st.rdev);
    try appendU64(allocator, out, st.size);
    try appendU64(allocator, out, st.blksize);
    try appendU64(allocator, out, st.blocks);
    try appendU64(allocator, out, st.atime_sec);
    try appendU64(allocator, out, st.atime_nsec);
    try appendU64(allocator, out, st.mtime_sec);
    try appendU64(allocator, out, st.mtime_nsec);
    try appendU64(allocator, out, st.ctime_sec);
    try appendU64(allocator, out, st.ctime_nsec);
    try appendU64(allocator, out, 0);
    try appendU64(allocator, out, 0);
    try appendU64(allocator, out, 0);
    try appendU64(allocator, out, 0);
}

fn appendDirEntry(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    qid: Qid,
    offset: u64,
    dir_type: u8,
    name: []const u8,
) !void {
    try appendQid(allocator, out, qid);
    try appendU64(allocator, out, offset);
    try appendU8(allocator, out, dir_type);
    try appendString(allocator, out, name);
}

const Owner = struct {
    uid: u32,
    gid: u32,
};

/// Host permissions for a guest mode under the mapped and none models: the
/// guest's bits, plus read and write (and search, for directories) for the
/// host user, so the host app can always read, change and delete what the
/// guest makes.
fn hostBitsFor(mode: u32, is_dir: bool) u32 {
    return (mode & 0o777) | @as(u32, if (is_dir) 0o700 else 0o600);
}

/// What the mapped model keeps about a file beyond its host permissions,
/// in the host file's `user.tinyarm.attr` extended attribute. Null fields
/// follow the host permissions and the share's default owner.
const AttrRecord = struct {
    mode: ?u32 = null,
    uid: ?u32 = null,
    gid: ?u32 = null,

    const xattr_name = "user.tinyarm.attr";
    const size = 16;
    const magic = "TA";
    const version: u8 = 1;

    fn isEmpty(self: AttrRecord) bool {
        return self.mode == null and self.uid == null and self.gid == null;
    }

    fn encode(self: AttrRecord) [size]u8 {
        var out: [size]u8 = @splat(0);
        out[0..2].* = magic.*;
        out[2] = version;
        out[3] = @as(u8, @intFromBool(self.mode != null)) |
            @as(u8, @intFromBool(self.uid != null)) << 1 |
            @as(u8, @intFromBool(self.gid != null)) << 2;
        std.mem.writeInt(u32, out[4..8], self.mode orelse 0, .little);
        std.mem.writeInt(u32, out[8..12], self.uid orelse 0, .little);
        std.mem.writeInt(u32, out[12..16], self.gid orelse 0, .little);
        return out;
    }

    fn decode(bytes: []const u8) ?AttrRecord {
        if (bytes.len != size or !std.mem.eql(u8, bytes[0..2], magic) or bytes[2] != version) return null;
        const flags = bytes[3];
        return .{
            .mode = if (flags & 1 != 0) std.mem.readInt(u32, bytes[4..8], .little) & 0o7777 else null,
            .uid = if (flags & 2 != 0) std.mem.readInt(u32, bytes[8..12], .little) else null,
            .gid = if (flags & 4 != 0) std.mem.readInt(u32, bytes[12..16], .little) else null,
        };
    }
};

const xattr = struct {
    const darwin = builtin.target.os.tag.isDarwin();
    const linux = builtin.target.os.tag == .linux;
    const supported = darwin or linux;
    const xattr_nofollow: c_int = 1;

    fn options(follow: bool) c_int {
        return if (follow) 0 else xattr_nofollow;
    }

    extern "c" fn getxattr(path: [*:0]const u8, name: [*:0]const u8, value: ?*anyopaque, size: usize, position: u32, options: c_int) isize;
    extern "c" fn setxattr(path: [*:0]const u8, name: [*:0]const u8, value: ?*const anyopaque, size: usize, position: u32, options: c_int) c_int;
    extern "c" fn removexattr(path: [*:0]const u8, name: [*:0]const u8, options: c_int) c_int;
    extern "c" fn fgetxattr(fd: c_int, name: [*:0]const u8, value: ?*anyopaque, size: usize, position: u32, options: c_int) isize;
    extern "c" fn fsetxattr(fd: c_int, name: [*:0]const u8, value: ?*const anyopaque, size: usize, position: u32, options: c_int) c_int;
    extern "c" fn fremovexattr(fd: c_int, name: [*:0]const u8, options: c_int) c_int;

    /// Bytes read, or null (no attribute, or none can be read here).
    fn get(path: [*:0]const u8, name: [*:0]const u8, buf: []u8, follow: bool) ?usize {
        if (darwin) {
            const rc = getxattr(path, name, buf.ptr, buf.len, 0, options(follow));
            return if (rc < 0) null else @intCast(rc);
        }
        if (linux) {
            const rc = if (follow) std.os.linux.getxattr(path, name, buf.ptr, buf.len) else std.os.linux.lgetxattr(path, name, buf.ptr, buf.len);
            return if (std.os.linux.errno(rc) != .SUCCESS) null else rc;
        }
        return null;
    }

    fn set(path: [*:0]const u8, name: [*:0]const u8, value: []const u8, follow: bool) bool {
        if (darwin) return setxattr(path, name, value.ptr, value.len, 0, options(follow)) == 0;
        if (linux) {
            const rc = if (follow) std.os.linux.setxattr(path, name, value.ptr, value.len, 0) else std.os.linux.lsetxattr(path, name, value.ptr, value.len, 0);
            return std.os.linux.errno(rc) == .SUCCESS;
        }
        return false;
    }

    fn remove(path: [*:0]const u8, name: [*:0]const u8, follow: bool) void {
        if (darwin) _ = removexattr(path, name, options(follow));
        if (linux) _ = if (follow) std.os.linux.removexattr(path, name) else std.os.linux.lremovexattr(path, name);
    }

    fn fget(fd: std.posix.fd_t, name: [*:0]const u8, buf: []u8) ?usize {
        if (darwin) {
            const rc = fgetxattr(fd, name, buf.ptr, buf.len, 0, 0);
            return if (rc < 0) null else @intCast(rc);
        }
        if (linux) {
            const rc = std.os.linux.fgetxattr(fd, name, buf.ptr, buf.len);
            return if (std.os.linux.errno(rc) != .SUCCESS) null else rc;
        }
        return null;
    }

    fn fset(fd: std.posix.fd_t, name: [*:0]const u8, value: []const u8) bool {
        if (darwin) return fsetxattr(fd, name, value.ptr, value.len, 0, 0) == 0;
        if (linux) return std.os.linux.errno(std.os.linux.fsetxattr(fd, name, value.ptr, value.len, 0)) == .SUCCESS;
        return false;
    }

    fn fremove(fd: std.posix.fd_t, name: [*:0]const u8) void {
        if (darwin) _ = fremovexattr(fd, name, 0);
        if (linux) _ = std.os.linux.fremovexattr(fd, name);
    }
};

/// Whether the host keeps extended attributes on files under `dir`.
fn hostKeepsAttrs(io: std.Io, dir: []const u8) bool {
    if (!xattr.supported) return false;
    const probe = std.fs.path.join(std.heap.page_allocator, &.{ dir, ".tinyarm-xattr-probe" }) catch return false;
    defer std.heap.page_allocator.free(probe);
    var file = std.Io.Dir.cwd().createFile(io, probe, .{}) catch return false;
    file.close(io);
    defer std.Io.Dir.cwd().deleteFile(io, probe) catch {};
    const target: Target = .{ .place = .{ .path = probe } };
    target.writeAttrs(.{ .uid = 1 });
    const rec = target.readAttrs() orelse return false;
    return rec.uid == 1;
}

test "9p backend serves synthetic info file" {
    const allocator = std.testing.allocator;
    var backend = Backend.init(".", "./info", "e: /bin/sh\n");
    defer backend.deinit(allocator, std.testing.io);

    try backend.setFid(allocator, std.testing.io, 1, ".", 0);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    var reader = P9Reader{ .data = &[_]u8{
        1,   0,   0,   0,
        2,   0,   0,   0,
        1,   0,   4,   0,
        'i', 'n', 'f', 'o',
    } };
    try handleRequest(allocator, std.testing.io, &backend, &reader, &out, 110, null);
    try std.testing.expectEqual(@as(u16, 1), std.mem.readInt(u16, out.items[0..2], .little));

    out.clearRetainingCapacity();
    var open_reader = P9Reader{ .data = &[_]u8{ 2, 0, 0, 0, 0, 0, 0, 0 } };
    try handleRequest(allocator, std.testing.io, &backend, &open_reader, &out, 12, null);

    out.clearRetainingCapacity();
    var read_reader = P9Reader{ .data = &[_]u8{
        2,  0, 0, 0,
        0,  0, 0, 0,
        0,  0, 0, 0,
        64, 0, 0, 0,
    } };
    try handleRequest(allocator, std.testing.io, &backend, &read_reader, &out, 116, null);
    const count = std.mem.readInt(u32, out.items[0..4], .little);
    try std.testing.expectEqual(@as(u32, 11), count);
    try std.testing.expectEqualStrings("e: /bin/sh\n", out.items[4..]);
}

test "an empty share shows nothing of the host and takes no writes" {
    const allocator = std.testing.allocator;
    var backend = Backend.initEmpty();
    defer backend.deinit(allocator, std.testing.io);
    var request: std.ArrayList(u8) = .empty;
    defer request.deinit(allocator);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    const send = struct {
        fn run(b: *Backend, req: *std.ArrayList(u8), o: *std.ArrayList(u8), id: u8) !void {
            o.clearRetainingCapacity();
            var reader = P9Reader{ .data = req.items };
            defer req.clearRetainingCapacity();
            try handleRequest(std.testing.allocator, std.testing.io, b, &reader, o, id, null);
        }
    }.run;

    // Attach: a directory.
    try appendU32(allocator, &request, 1);
    try appendU32(allocator, &request, std.math.maxInt(u32));
    try appendString(allocator, &request, "root");
    try appendString(allocator, &request, "");
    try appendU32(allocator, &request, 0);
    try send(&backend, &request, &out, 104);
    try std.testing.expect(out.items[0] & p9_qtdir != 0);

    // Walk to `src`, which the test's working directory has: nothing.
    try appendU32(allocator, &request, 1);
    try appendU32(allocator, &request, 2);
    try appendU16(allocator, &request, 1);
    try appendString(allocator, &request, "src");
    try send(&backend, &request, &out, 110);
    try std.testing.expectEqual(@as(u16, 0), std.mem.readInt(u16, out.items[0..2], .little));

    // Open and list the root: empty.
    try appendU32(allocator, &request, 1);
    try appendU32(allocator, &request, p9_o_directory);
    try send(&backend, &request, &out, 12);
    try appendU32(allocator, &request, 1);
    try appendU64(allocator, &request, 0);
    try appendU32(allocator, &request, 4096);
    try send(&backend, &request, &out, 40);
    try std.testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, out.items[0..4], .little));

    // mkdir and create: refused, and nothing appears on the host.
    try appendU32(allocator, &request, 1);
    try appendString(allocator, &request, "tinyarm-empty-share-test");
    try appendU32(allocator, &request, 0o755);
    try appendU32(allocator, &request, 0);
    try std.testing.expectError(P9Error.Perm, send(&backend, &request, &out, 72));
    try appendU32(allocator, &request, 1);
    try appendString(allocator, &request, "tinyarm-empty-share-test");
    try appendU32(allocator, &request, 0o1101);
    try appendU32(allocator, &request, 0o644);
    try appendU32(allocator, &request, 0);
    try std.testing.expectError(P9Error.Perm, send(&backend, &request, &out, 14));
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(std.testing.io, "tinyarm-empty-share-test", .{}));
}

test "attach maps invalid numeric uname to root uid" {
    const allocator = std.testing.allocator;
    var backend = Backend.initWorkspace("");
    backend.workspace_mode_db_enabled = false;
    defer backend.deinit(allocator, std.testing.io);

    var request: std.ArrayList(u8) = .empty;
    defer request.deinit(allocator);
    try appendU32(allocator, &request, 7);
    try appendU32(allocator, &request, std.math.maxInt(u32));
    try appendString(allocator, &request, "root");
    try appendString(allocator, &request, "");
    try appendU32(allocator, &request, std.math.maxInt(u32));

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    var reader = P9Reader{ .data = request.items };
    try handleRequest(allocator, std.testing.io, &backend, &reader, &out, 104, null);

    const fid = backend.find(7) orelse return error.MissingFid;
    try std.testing.expectEqual(@as(u32, 0), fid.uid);
}

test "workspace statfs reports quota with two GiB floor" {
    const allocator = std.testing.allocator;
    var backend = Backend.initWorkspace("");
    backend.workspace_mode_db_enabled = false;
    defer backend.deinit(allocator, std.testing.io);
    backend.configureWorkspace(.{
        .quota_bytes = 1024,
        .usage_bytes = 4096,
    });

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    try appendStatFs(allocator, std.testing.io, backend, &out);

    const bsize = std.mem.readInt(u32, out.items[4..8], .little);
    const blocks = std.mem.readInt(u64, out.items[8..16], .little);
    const bfree = std.mem.readInt(u64, out.items[16..24], .little);
    try std.testing.expectEqual(@as(u32, workspace_statfs_bsize), bsize);
    try std.testing.expectEqual(@as(u64, workspace_statfs_min_quota / workspace_statfs_bsize), blocks);
    try std.testing.expectEqual(blocks - 1, bfree);
}

test "workspace chmod modes persist in hidden backend metadata" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root_path = try testWorkspaceRoot(allocator, &tmp);
    defer allocator.free(root_path);
    const file_path = try std.fs.path.join(allocator, &.{ root_path, "tool" });
    defer allocator.free(file_path);

    var host_file = try std.Io.Dir.cwd().createFile(std.testing.io, file_path, .{ .read = true });
    host_file.close(std.testing.io);

    var backend = Backend.initWorkspace(root_path);
    backend.workspace_mode_db_enabled = true;
    defer backend.deinit(allocator, std.testing.io);
    try backend.setFid(allocator, std.testing.io, 1, file_path, 1000);

    var request: std.ArrayList(u8) = .empty;
    defer request.deinit(allocator);
    try appendTestU32(allocator, &request, 1);
    try appendTestU32(allocator, &request, p9_setattr_mode);
    try appendTestU32(allocator, &request, 0o755);
    try appendTestU32(allocator, &request, 1000);
    try appendTestU32(allocator, &request, 1000);
    try appendTestU64(allocator, &request, 0);
    try appendTestU64(allocator, &request, 0);
    try appendTestU64(allocator, &request, 0);
    try appendTestU64(allocator, &request, 0);
    try appendTestU64(allocator, &request, 0);
    var reader = P9Reader{ .data = request.items };
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    try handleRequest(allocator, std.testing.io, &backend, &reader, &out, 26, null);

    const st = try statPath(std.testing.io, backend, file_path, 1000);
    try std.testing.expectEqual(@as(u32, 0o755), st.mode & 0o777);

    const meta_path = try std.fs.path.join(allocator, &.{ root_path, workspace_meta_dir });
    defer allocator.free(meta_path);
    try std.testing.expectError(P9Error.NoEnt, statPath(std.testing.io, backend, meta_path, 1000));
    var dir_out: std.ArrayList(u8) = .empty;
    defer dir_out.deinit(allocator);
    try readDirectory(allocator, std.testing.io, backend, root_path, 0, 4096, &dir_out);
    try std.testing.expect(std.mem.indexOf(u8, dir_out.items, workspace_meta_dir) == null);

    // Changes reach the file within a second (the next request) or at deinit.
    try std.testing.expect(backend.workspace_mode_dirty);
    try backend.workspaceModeFlush(std.testing.io);
    var reloaded = Backend.initWorkspace(root_path);
    reloaded.workspace_mode_db_enabled = true;
    defer reloaded.deinit(allocator, std.testing.io);
    try reloaded.refreshWorkspaceModes(allocator, std.testing.io);
    const reloaded_st = try statPath(std.testing.io, reloaded, file_path, 1000);
    try std.testing.expectEqual(@as(u32, 0o755), reloaded_st.mode & 0o777);
}

test "workspace mode metadata loads entries past one MiB" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root_path = try testWorkspaceRoot(allocator, &tmp);
    defer allocator.free(root_path);
    const file_path = try std.fs.path.join(allocator, &.{ root_path, "tool" });
    defer allocator.free(file_path);

    var host_file = try std.Io.Dir.cwd().createFile(std.testing.io, file_path, .{ .read = true });
    host_file.close(std.testing.io);

    const meta_dir = try std.fs.path.join(allocator, &.{ root_path, workspace_meta_dir });
    defer allocator.free(meta_dir);
    try std.Io.Dir.cwd().createDirPath(std.testing.io, meta_dir);
    const db_path = try std.fs.path.join(allocator, &.{ meta_dir, workspace_mode_db_file });
    defer allocator.free(db_path);

    var db_file = try std.Io.Dir.cwd().createFile(std.testing.io, db_path, .{ .read = false, .truncate = true });
    defer db_file.close(std.testing.io);
    var write_buffer: [4096]u8 = undefined;
    var writer = db_file.writerStreaming(std.testing.io, &write_buffer);
    var index: usize = 0;
    while (index < 12_000) : (index += 1) {
        try writer.interface.print(
            "644 filler-{d:0>5}/some-long-name-to-push-the-mode-db-past-the-old-one-mebibyte-loader-limit\n",
            .{index},
        );
    }
    try writer.interface.print("755 tool\n", .{});
    try writer.interface.flush();

    var backend = Backend.initWorkspace(root_path);
    backend.workspace_mode_db_enabled = true;
    defer backend.deinit(allocator, std.testing.io);
    try backend.refreshWorkspaceModes(allocator, std.testing.io);

    const st = try statPath(std.testing.io, backend, file_path, 1000);
    try std.testing.expectEqual(@as(u32, 0o755), st.mode & 0o777);
}

test "workspace mode metadata follows rename and unlink" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root_path = try testWorkspaceRoot(allocator, &tmp);
    defer allocator.free(root_path);
    const old_path = try std.fs.path.join(allocator, &.{ root_path, "old" });
    defer allocator.free(old_path);
    const new_path = try std.fs.path.join(allocator, &.{ root_path, "renamed" });
    defer allocator.free(new_path);

    var host_file = try std.Io.Dir.cwd().createFile(std.testing.io, old_path, .{ .read = true });
    host_file.close(std.testing.io);

    var backend = Backend.initWorkspace(root_path);
    backend.workspace_mode_db_enabled = true;
    defer backend.deinit(allocator, std.testing.io);
    try backend.setFid(allocator, std.testing.io, 1, root_path, 1000);
    try backend.setFid(allocator, std.testing.io, 2, root_path, 1000);
    try backend.workspaceModeSet(allocator, std.testing.io, old_path, 0o751);

    var rename_request: std.ArrayList(u8) = .empty;
    defer rename_request.deinit(allocator);
    try appendTestU32(allocator, &rename_request, 1);
    try appendTestString(allocator, &rename_request, "old");
    try appendTestU32(allocator, &rename_request, 2);
    try appendTestString(allocator, &rename_request, "renamed");
    var rename_reader = P9Reader{ .data = rename_request.items };
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    try handleRequest(allocator, std.testing.io, &backend, &rename_reader, &out, 74, null);

    const renamed_st = try statPath(std.testing.io, backend, new_path, 1000);
    try std.testing.expectEqual(@as(u32, 0o751), renamed_st.mode & 0o777);
    try std.testing.expect(backend.workspaceModeGet("old") == null);
    try std.testing.expectEqual(@as(u32, 0o751), backend.workspaceModeGet("renamed").?);

    var unlink_request: std.ArrayList(u8) = .empty;
    defer unlink_request.deinit(allocator);
    try appendTestU32(allocator, &unlink_request, 1);
    try appendTestString(allocator, &unlink_request, "renamed");
    try appendTestU32(allocator, &unlink_request, 0);
    var unlink_reader = P9Reader{ .data = unlink_request.items };
    out.clearRetainingCapacity();
    try handleRequest(allocator, std.testing.io, &backend, &unlink_reader, &out, 76, null);
    try std.testing.expect(backend.workspaceModeGet("renamed") == null);
}

fn testWorkspaceRoot(allocator: std.mem.Allocator, tmp: *std.testing.TmpDir) ![]u8 {
    const root_path = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", tmp.sub_path[0..], "workspace" });
    errdefer allocator.free(root_path);
    try std.Io.Dir.cwd().createDirPath(std.testing.io, root_path);
    return root_path;
}

fn appendTestU32(allocator: std.mem.Allocator, out: *std.ArrayList(u8), value: u32) !void {
    var buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &buf, value, .little);
    try out.appendSlice(allocator, &buf);
}

fn appendTestU64(allocator: std.mem.Allocator, out: *std.ArrayList(u8), value: u64) !void {
    var buf: [8]u8 = undefined;
    std.mem.writeInt(u64, &buf, value, .little);
    try out.appendSlice(allocator, &buf);
}

fn appendTestString(allocator: std.mem.Allocator, out: *std.ArrayList(u8), value: []const u8) !void {
    var len_buf: [2]u8 = undefined;
    std.mem.writeInt(u16, &len_buf, @intCast(value.len), .little);
    try out.appendSlice(allocator, &len_buf);
    try out.appendSlice(allocator, value);
}

const ShareTest = struct {
    allocator: std.mem.Allocator,
    tmp: std.testing.TmpDir,
    root_path: []u8,
    backend: Backend,
    out: std.ArrayList(u8) = .empty,
    attrs: bool,

    const user_fid: u32 = 1;
    const root_fid: u32 = 2;

    fn init(allocator: std.mem.Allocator, share: config.Share) !ShareTest {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        errdefer tmp.cleanup();
        const root_path = try testWorkspaceRoot(allocator, &tmp);
        var t: ShareTest = .{
            .allocator = allocator,
            .tmp = tmp,
            .root_path = root_path,
            .backend = Backend.initWorkspace(root_path),
            .attrs = hostKeepsAttrs(std.testing.io, root_path),
        };
        t.backend.configureShare(share);
        return t;
    }

    fn deinit(self: *ShareTest) void {
        self.out.deinit(self.allocator);
        self.backend.deinit(self.allocator, std.testing.io);
        self.allocator.free(self.root_path);
        self.tmp.cleanup();
    }

    fn request(self: *ShareTest, id: u8, bytes: []const u8) !void {
        self.out.clearRetainingCapacity();
        var reader = P9Reader{ .data = bytes };
        try handleRequest(self.allocator, std.testing.io, &self.backend, &reader, &self.out, id, null);
    }

    /// Tattach as `uid` (Linux's access=client attaches once per user).
    fn attach(self: *ShareTest, fid: u32, uid: u32) !void {
        var req: std.ArrayList(u8) = .empty;
        defer req.deinit(self.allocator);
        try appendTestU32(self.allocator, &req, fid);
        try appendTestU32(self.allocator, &req, std.math.maxInt(u32));
        try appendTestString(self.allocator, &req, "");
        try appendTestString(self.allocator, &req, "");
        try appendTestU32(self.allocator, &req, uid);
        try self.request(104, req.items);
    }

    /// Twalk from `fid` to `name` (empty: a clone of `fid`) as `newfid`.
    fn walk(self: *ShareTest, fid: u32, newfid: u32, name: []const u8) !void {
        var req: std.ArrayList(u8) = .empty;
        defer req.deinit(self.allocator);
        try appendTestU32(self.allocator, &req, fid);
        try appendTestU32(self.allocator, &req, newfid);
        if (name.len == 0) {
            try appendU16(self.allocator, &req, 0);
        } else {
            try appendU16(self.allocator, &req, 1);
            try appendTestString(self.allocator, &req, name);
        }
        try self.request(110, req.items);
        if (name.len != 0 and std.mem.readInt(u16, self.out.items[0..2], .little) != 1) return error.WalkFailed;
    }

    /// Tlcreate `name` in the directory `dir_fid` as the user that attached
    /// it; `dir_fid` becomes the new file (a clone is walked first).
    fn create(self: *ShareTest, dir_fid: u32, name: []const u8, mode: u32, gid: u32) !void {
        const fid = dir_fid + 100;
        try self.walk(dir_fid, fid, "");
        var req: std.ArrayList(u8) = .empty;
        defer req.deinit(self.allocator);
        try appendTestU32(self.allocator, &req, fid);
        try appendTestString(self.allocator, &req, name);
        try appendTestU32(self.allocator, &req, p9_o_rdwr);
        try appendTestU32(self.allocator, &req, mode);
        try appendTestU32(self.allocator, &req, gid);
        try self.request(14, req.items);
        try self.request(120, std.mem.asBytes(&std.mem.nativeToLittle(u32, fid)));
    }

    fn mkdir(self: *ShareTest, dir_fid: u32, name: []const u8, mode: u32, gid: u32) !void {
        var req: std.ArrayList(u8) = .empty;
        defer req.deinit(self.allocator);
        try appendTestU32(self.allocator, &req, dir_fid);
        try appendTestString(self.allocator, &req, name);
        try appendTestU32(self.allocator, &req, mode);
        try appendTestU32(self.allocator, &req, gid);
        try self.request(72, req.items);
    }

    fn open(self: *ShareTest, fid: u32, flags: u32) !void {
        var req: std.ArrayList(u8) = .empty;
        defer req.deinit(self.allocator);
        try appendTestU32(self.allocator, &req, fid);
        try appendTestU32(self.allocator, &req, flags);
        try self.request(12, req.items);
    }

    /// The first bytes of an open file, until the next request.
    fn read(self: *ShareTest, fid: u32) ![]const u8 {
        var req: std.ArrayList(u8) = .empty;
        defer req.deinit(self.allocator);
        try appendTestU32(self.allocator, &req, fid);
        try appendTestU64(self.allocator, &req, 0);
        try appendTestU32(self.allocator, &req, 100);
        try self.request(116, req.items);
        return self.out.items[4..];
    }

    fn write(self: *ShareTest, fid: u32, data: []const u8) !void {
        var req: std.ArrayList(u8) = .empty;
        defer req.deinit(self.allocator);
        try appendTestU32(self.allocator, &req, fid);
        try appendTestU64(self.allocator, &req, 0);
        try appendTestU32(self.allocator, &req, @intCast(data.len));
        try req.appendSlice(self.allocator, data);
        try self.request(118, req.items);
    }

    /// The entries of an open folder, until the next request.
    fn readdir(self: *ShareTest, fid: u32) ![]const u8 {
        var req: std.ArrayList(u8) = .empty;
        defer req.deinit(self.allocator);
        try appendTestU32(self.allocator, &req, fid);
        try appendTestU64(self.allocator, &req, 0);
        try appendTestU32(self.allocator, &req, 4096);
        try self.request(40, req.items);
        return self.out.items[4..];
    }

    fn rename(self: *ShareTest, dir_fid: u32, name: []const u8, new_name: []const u8) !void {
        var req: std.ArrayList(u8) = .empty;
        defer req.deinit(self.allocator);
        try appendTestU32(self.allocator, &req, dir_fid);
        try appendTestString(self.allocator, &req, name);
        try appendTestU32(self.allocator, &req, dir_fid);
        try appendTestString(self.allocator, &req, new_name);
        try self.request(74, req.items);
    }

    fn unlink(self: *ShareTest, dir_fid: u32, name: []const u8, flags: u32) !void {
        var req: std.ArrayList(u8) = .empty;
        defer req.deinit(self.allocator);
        try appendTestU32(self.allocator, &req, dir_fid);
        try appendTestString(self.allocator, &req, name);
        try appendTestU32(self.allocator, &req, flags);
        try self.request(76, req.items);
    }

    fn setTimes(self: *ShareTest, fid: u32, mask: u32, atime: i64, mtime: i64, mtime_nsec: u64) !void {
        var req: std.ArrayList(u8) = .empty;
        defer req.deinit(self.allocator);
        try appendTestU32(self.allocator, &req, fid);
        try appendTestU32(self.allocator, &req, mask);
        for (0..3) |_| try appendTestU32(self.allocator, &req, 0);
        for ([_]u64{ 0, @bitCast(atime), 0, @bitCast(mtime), mtime_nsec }) |v| try appendTestU64(self.allocator, &req, v);
        try self.request(26, req.items);
    }

    fn setattr(self: *ShareTest, fid: u32, mask: u32, mode: u32, uid: u32, gid: u32) !void {
        var req: std.ArrayList(u8) = .empty;
        defer req.deinit(self.allocator);
        try appendTestU32(self.allocator, &req, fid);
        try appendTestU32(self.allocator, &req, mask);
        try appendTestU32(self.allocator, &req, mode);
        try appendTestU32(self.allocator, &req, uid);
        try appendTestU32(self.allocator, &req, gid);
        for (0..5) |_| try appendTestU64(self.allocator, &req, 0);
        try self.request(26, req.items);
    }

    const Attr = struct { mode: u32, uid: u32, gid: u32 };

    /// Tgetattr through `fid` walked to `name` from the attached root `from`.
    fn getattr(self: *ShareTest, from: u32, name: []const u8) !Attr {
        const fid = from + 200;
        try self.walk(from, fid, name);
        var req: std.ArrayList(u8) = .empty;
        defer req.deinit(self.allocator);
        try appendTestU32(self.allocator, &req, fid);
        try appendTestU64(self.allocator, &req, 0x7ff);
        try self.request(24, req.items);
        // valid[8] qid[13] mode[4] uid[4] gid[4]
        const attr: Attr = .{
            .mode = std.mem.readInt(u32, self.out.items[21..25], .little),
            .uid = std.mem.readInt(u32, self.out.items[25..29], .little),
            .gid = std.mem.readInt(u32, self.out.items[29..33], .little),
        };
        try self.request(120, std.mem.asBytes(&std.mem.nativeToLittle(u32, fid)));
        return attr;
    }

    fn hostPath_(self: *ShareTest, name: []const u8) ![]u8 {
        return std.fs.path.join(self.allocator, &.{ self.root_path, name });
    }

    fn hostBits(self: *ShareTest, name: []const u8) !u32 {
        const path = try self.hostPath_(name);
        defer self.allocator.free(path);
        const stat = try statHost(std.testing.io, path);
        return hostPermissionBits(stat.permissions);
    }

    fn record(self: *ShareTest, name: []const u8) !?AttrRecord {
        const path = try self.hostPath_(name);
        defer self.allocator.free(path);
        return (Target{ .place = .{ .path = path } }).readAttrs();
    }
};

test "attach model: the owner is whoever asks (default)" {
    var t = try ShareTest.init(std.testing.allocator, .{});
    defer t.deinit();
    try t.attach(ShareTest.user_fid, 1000);
    try t.attach(ShareTest.root_fid, 0);
    try t.create(ShareTest.user_fid, "f", 0o644, 1000);
    try std.testing.expectEqual(@as(u32, 1000), (try t.getattr(ShareTest.user_fid, "f")).uid);
    try std.testing.expectEqual(@as(u32, 0), (try t.getattr(ShareTest.root_fid, "f")).uid);
}

test "mapped model: every user sees the configured owner" {
    var t = try ShareTest.init(std.testing.allocator, .{ .security_model = .mapped, .uid = 1000, .gid = 1000 });
    defer t.deinit();
    try t.attach(ShareTest.user_fid, 1000);
    try t.attach(ShareTest.root_fid, 0);

    // The share's root and files the host made (the Files app, say).
    const host_file = try t.hostPath_("from-host.txt");
    defer t.allocator.free(host_file);
    var f = try std.Io.Dir.cwd().createFile(std.testing.io, host_file, .{});
    f.close(std.testing.io);
    for ([_]u32{ ShareTest.user_fid, ShareTest.root_fid }) |fid| {
        const root = try t.getattr(fid, "");
        try std.testing.expectEqual(@as(u32, 1000), root.uid);
        try std.testing.expectEqual(@as(u32, 1000), root.gid);
        try std.testing.expect(root.mode & p9_s_ifdir != 0);
        const host = try t.getattr(fid, "from-host.txt");
        try std.testing.expectEqual(@as(u32, 1000), host.uid);
        try std.testing.expectEqual(@as(u32, 1000), host.gid);
    }

    // Created by uid 1000: owned by 1000 for everyone, host file 0644, and
    // nothing recorded (it is what the defaults already say).
    try t.create(ShareTest.user_fid, "made-by-user", 0o644, 1000);
    try t.mkdir(ShareTest.user_fid, "dir", 0o755, 1000);
    for ([_]u32{ ShareTest.user_fid, ShareTest.root_fid }) |fid| {
        const file_attr = try t.getattr(fid, "made-by-user");
        try std.testing.expectEqual(ShareTest.Attr{ .mode = p9_s_ifreg | 0o644, .uid = 1000, .gid = 1000 }, file_attr);
        const dir_attr = try t.getattr(fid, "dir");
        try std.testing.expectEqual(ShareTest.Attr{ .mode = p9_s_ifdir | 0o755, .uid = 1000, .gid = 1000 }, dir_attr);
    }
    try std.testing.expectEqual(@as(u32, 0o644), try t.hostBits("made-by-user"));
    try std.testing.expectEqual(@as(?AttrRecord, null), try t.record("made-by-user"));

    // Modes that would lock the host app out stay on the host file with the
    // owner's bits; the guest still sees its own.
    try t.create(ShareTest.user_fid, "secret", 0o400, 1000);
    try t.mkdir(ShareTest.user_fid, "locked", 0o500, 1000);
    try std.testing.expectEqual(@as(u32, 0o600), try t.hostBits("secret"));
    try std.testing.expectEqual(@as(u32, 0o700), try t.hostBits("locked"));
    if (!t.attrs) return error.SkipZigTest;
    try std.testing.expectEqual(@as(u32, p9_s_ifreg | 0o400), (try t.getattr(ShareTest.user_fid, "secret")).mode);
    try std.testing.expectEqual(@as(u32, p9_s_ifdir | 0o500), (try t.getattr(ShareTest.root_fid, "locked")).mode);

    // Created by root: root's, for everyone.
    try t.create(ShareTest.root_fid, "made-by-root", 0o644, 0);
    for ([_]u32{ ShareTest.user_fid, ShareTest.root_fid }) |fid| {
        const attr = try t.getattr(fid, "made-by-root");
        try std.testing.expectEqual(ShareTest.Attr{ .mode = p9_s_ifreg | 0o644, .uid = 0, .gid = 0 }, attr);
    }
}

test "mapped model: chmod and chown persist" {
    var t = try ShareTest.init(std.testing.allocator, .{ .security_model = .mapped, .uid = 1000, .gid = 1000 });
    defer t.deinit();
    try t.attach(ShareTest.user_fid, 1000);
    try t.create(ShareTest.user_fid, "tool", 0o644, 1000);
    try t.walk(ShareTest.user_fid, 10, "tool");

    // chmod +x: on the host file, nothing recorded.
    try t.setattr(10, p9_setattr_mode, 0o755, 0, 0);
    try std.testing.expectEqual(@as(u32, 0o755), try t.hostBits("tool"));
    try std.testing.expectEqual(@as(u32, p9_s_ifreg | 0o755), (try t.getattr(ShareTest.user_fid, "tool")).mode);
    if (!t.attrs) return error.SkipZigTest;
    try std.testing.expectEqual(@as(?AttrRecord, null), try t.record("tool"));

    // chmod 0444 (git's objects): the host keeps write for its user.
    try t.setattr(10, p9_setattr_mode, 0o444, 0, 0);
    try std.testing.expectEqual(@as(u32, 0o644), try t.hostBits("tool"));
    try std.testing.expectEqual(@as(u32, p9_s_ifreg | 0o444), (try t.getattr(ShareTest.user_fid, "tool")).mode);
    // Setuid and sticky bits are the guest's alone.
    try t.setattr(10, p9_setattr_mode, 0o4755, 0, 0);
    try std.testing.expectEqual(@as(u32, p9_s_ifreg | 0o4755), (try t.getattr(ShareTest.user_fid, "tool")).mode);

    // chown root:wheel, then the group alone back.
    try t.setattr(10, p9_setattr_uid | p9_setattr_gid, 0, 0, 10);
    try std.testing.expectEqual(ShareTest.Attr{ .mode = p9_s_ifreg | 0o4755, .uid = 0, .gid = 10 }, try t.getattr(ShareTest.user_fid, "tool"));
    try t.setattr(10, p9_setattr_gid, 0, 0, 1000);
    try std.testing.expectEqual(ShareTest.Attr{ .mode = p9_s_ifreg | 0o4755, .uid = 0, .gid = 1000 }, try t.getattr(ShareTest.user_fid, "tool"));

    // Back to the defaults: the record goes away.
    try t.setattr(10, p9_setattr_mode | p9_setattr_uid, 0o755, 1000, 0);
    try std.testing.expectEqual(@as(?AttrRecord, null), try t.record("tool"));

    // A rename keeps what the file carries.
    try t.setattr(10, p9_setattr_uid, 0, 0, 0);
    var req: std.ArrayList(u8) = .empty;
    defer req.deinit(t.allocator);
    try appendTestU32(t.allocator, &req, ShareTest.user_fid);
    try appendTestString(t.allocator, &req, "tool");
    try appendTestU32(t.allocator, &req, ShareTest.user_fid);
    try appendTestString(t.allocator, &req, "renamed");
    try t.request(74, req.items);
    try std.testing.expectEqual(@as(u32, 0), (try t.getattr(ShareTest.user_fid, "renamed")).uid);
}

test "Tsetattr sets the times it is given" {
    const io = std.testing.io;
    var t = try ShareTest.init(std.testing.allocator, .{ .security_model = .mapped, .uid = 1000, .gid = 1000 });
    defer t.deinit();
    try t.attach(ShareTest.user_fid, 1000);
    try t.create(ShareTest.user_fid, "f", 0o644, 1000);
    try t.walk(ShareTest.user_fid, 10, "f");
    const path = try t.hostPath_("f");
    defer t.allocator.free(path);

    const both = p9_setattr_atime | p9_setattr_mtime;
    const given = p9_setattr_atime_set | p9_setattr_mtime_set;
    try t.setTimes(10, both | given, 1_000_000, 1_500_000_000, 250_000_000);
    var stat = try statHost(io, path);
    try std.testing.expectEqual(@as(i96, 1_500_000_000_250_000_000), stat.mtime.nanoseconds);
    try std.testing.expectEqual(@as(i96, 1_000_000_000_000_000), stat.atime.?.nanoseconds);

    // Only the modification time (touch -m), and one before 1970.
    try t.setTimes(10, p9_setattr_mtime | p9_setattr_mtime_set, 5, -10, 0);
    stat = try statHost(io, path);
    try std.testing.expectEqual(@as(i96, -10_000_000_000), stat.mtime.nanoseconds);
    try std.testing.expectEqual(@as(i96, 1_000_000_000_000_000), stat.atime.?.nanoseconds);

    // Without a time: the host's now (touch).
    const before = std.Io.Clock.real.now(io).nanoseconds - 2 * std.time.ns_per_s;
    try t.setTimes(10, both, 0, 0, 0);
    stat = try statHost(io, path);
    try std.testing.expect(stat.mtime.nanoseconds > before);
}

test "a share whose root is a symlink to the directory" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var t = try ShareTest.init(allocator, .{ .security_model = .mapped, .uid = 1000, .gid = 1000 });
    defer t.deinit();
    const link = try std.fmt.allocPrint(allocator, "{s}-link", .{t.root_path});
    defer allocator.free(link);
    std.Io.Dir.cwd().deleteFile(io, link) catch {};
    try std.Io.Dir.cwd().symLink(io, std.fs.path.basename(t.root_path), link, .{});
    defer std.Io.Dir.cwd().deleteFile(io, link) catch {};
    t.backend.root_path = link;

    try t.attach(ShareTest.user_fid, 1000);
    try std.testing.expectEqual(p9_qtdir, t.out.items[0]);
    // The directory's attributes, not the link's.
    const root = try t.getattr(ShareTest.user_fid, "");
    try std.testing.expectEqual(p9_s_ifdir, root.mode & 0o170000);
    try t.setattr(ShareTest.user_fid, p9_setattr_mode | p9_setattr_uid, 0o750, 0, 0);
    if (t.attrs) try std.testing.expectEqual(@as(?u32, 0), (try t.record("")).?.uid);
    try std.testing.expectEqual(p9_s_ifdir | 0o750, (try t.getattr(ShareTest.user_fid, "")).mode);

    try t.create(ShareTest.user_fid, "f", 0o644, 1000);
    try std.testing.expectEqual(@as(u32, 0o644), try t.hostBits("f"));
    var listed: std.ArrayList(u8) = .empty;
    defer listed.deinit(allocator);
    try readDirectory(allocator, io, t.backend, link, 0, 8192, &listed);
    try std.testing.expect(std.mem.indexOf(u8, listed.items, "f") != null);

    // A symlink inside is still the guest's to resolve.
    const inner = try std.fs.path.join(allocator, &.{ link, "inner" });
    defer allocator.free(inner);
    try std.Io.Dir.cwd().symLink(io, "f", inner, .{});
    try std.testing.expectEqual(p9_s_iflnk, (try t.getattr(ShareTest.user_fid, "inner")).mode & 0o170000);
}

test "a rename in the guest takes the fids along, a delete ends them" {
    var t = try ShareTest.init(std.testing.allocator, .{ .security_model = .mapped, .uid = 1000, .gid = 1000 });
    defer t.deinit();
    const root = ShareTest.user_fid;
    try t.attach(root, 1000);
    try t.mkdir(root, "a", 0o755, 1000);
    try t.walk(root, 10, "a");
    try t.create(10, "f", 0o640, 1000);
    try t.walk(10, 11, "f");

    // Another folder gets the name, with a file of the same name in it.
    try t.rename(root, "a", "b");
    try t.mkdir(root, "a", 0o755, 1000);
    try t.walk(root, 12, "a");
    try t.create(12, "f", 0o600, 1000);

    // The first folder's fids are still the first folder's.
    try std.testing.expectEqual(p9_s_ifreg | 0o640, (try t.getattr(11, "")).mode);
    try t.mkdir(10, "sub", 0o755, 1000);
    _ = try t.hostBits("b/sub");
    try t.unlink(10, "f", 0);
    try std.testing.expectError(error.FileNotFound, t.hostBits("b/f"));
    try std.testing.expectEqual(@as(u32, 0o600), try t.hostBits("a/f"));

    // The deleted file's fid does not lead to the next one of that name.
    try t.create(10, "f", 0o644, 1000);
    try std.testing.expectError(P9Error.NoEnt, t.getattr(11, ""));
    try std.testing.expectError(P9Error.NoEnt, t.setattr(11, p9_setattr_mode, 0o777, 0, 0));
    try std.testing.expectError(P9Error.NoEnt, t.open(11, p9_o_rdonly));
    try std.testing.expectEqual(@as(u32, 0o644), try t.hostBits("b/f"));

    // Nor does a deleted folder's.
    try t.walk(10, 13, "sub");
    try t.unlink(10, "sub", p9_at_removedir);
    try t.mkdir(10, "sub", 0o755, 1000);
    try std.testing.expectError(P9Error.NoEnt, t.mkdir(13, "x", 0o755, 1000));
    try std.testing.expectError(error.WalkFailed, t.walk(13, 14, ".."));
}

test "an open file is itself, whatever has its name" {
    const io = std.testing.io;
    var t = try ShareTest.init(std.testing.allocator, .{ .security_model = .mapped, .uid = 1000, .gid = 1000 });
    defer t.deinit();
    const root = ShareTest.user_fid;
    try t.attach(root, 1000);
    try t.create(root, "f", 0o640, 1000);
    try t.walk(root, 10, "f");
    try t.walk(root, 11, "f");
    try t.open(10, p9_o_rdwr);
    try t.write(10, "first");

    const mtime = p9_setattr_mtime | p9_setattr_mtime_set;
    try t.rename(root, "f", "g");
    try t.setTimes(10, mtime, 0, 1_000_000_000, 0);
    const g = try t.hostPath_("g");
    defer t.allocator.free(g);
    try std.testing.expectEqual(@as(i96, 1_000_000_000_000_000_000), (try statHost(io, g)).mtime.nanoseconds);

    // Another file over it (how editors save), then none: the open one goes
    // on, also when it is asked for with a fid that is not open itself.
    try t.create(root, "new", 0o600, 1000);
    try t.rename(root, "new", "g");
    for ([_]u32{ 10, 11 }) |fid| {
        try std.testing.expectEqual(p9_s_ifreg | 0o640, (try t.getattr(fid, "")).mode);
        try t.setTimes(fid, mtime, 0, 1_100_000_000, 0);
        try t.setattr(fid, p9_setattr_mode, 0o644, 0, 0);
        try t.setattr(fid, p9_setattr_mode, 0o640, 0, 0);
    }
    try std.testing.expect((try statHost(io, g)).mtime.nanoseconds > 1_200_000_000 * std.time.ns_per_s);
    try std.testing.expectEqual(@as(u32, 0o600), try t.hostBits("g"));
    try t.unlink(root, "g", 0);
    try t.setTimes(10, mtime, 0, 1_100_000_000, 0);
    try std.testing.expectEqualStrings("first", try t.read(10));
}

test "a fid knows its file by whatever spelling of the name the host takes" {
    const Names = struct { made: []const u8, other: []const u8 };
    for ([_]Names{
        .{ .made = "cafe\u{301}", .other = "caf\u{e9}" }, // decomposed (as Files stores it) and composed
        .{ .made = "Proj", .other = "proj" },
    }) |names| {
        var t = try ShareTest.init(std.testing.allocator, .{ .security_model = .mapped, .uid = 1000, .gid = 1000 });
        defer t.deinit();
        const root = ShareTest.user_fid;
        try t.attach(root, 1000);
        try t.mkdir(root, names.made, 0o755, 1000);
        // Is it one name here? On Linux these are two.
        t.walk(root, 10, names.other) catch continue;
        try t.create(10, "f", 0o640, 1000);
        try t.walk(10, 11, "f");

        // A folder renamed by one spelling, which the fids have the other of.
        try t.rename(root, names.made, "old");
        try t.mkdir(root, names.other, 0o755, 1000);
        try t.walk(root, 12, names.made);
        try t.create(12, "f", 0o600, 1000);
        try std.testing.expectEqual(p9_s_ifreg | 0o640, (try t.getattr(11, "")).mode);
        try t.unlink(10, "f", 0);
        try std.testing.expectError(error.FileNotFound, t.hostBits("old/f"));
        try std.testing.expectError(P9Error.NoEnt, t.getattr(11, ""));

        // Renamed to its own name in another spelling, it is what it was.
        try t.walk(root, 13, names.other);
        try t.rename(root, names.other, names.made);
        for ([_]u32{ 12, 13 }) |fid| try std.testing.expectEqual(p9_s_ifreg | 0o600, (try t.getattr(fid, "f")).mode);

        // Deleted, and a file replaced: the next one of the name is another.
        try t.unlink(12, "f", 0);
        try t.unlink(root, names.other, p9_at_removedir);
        try t.create(root, names.made, 0o644, 1000);
        for ([_]u32{ 12, 13 }) |fid| try std.testing.expectError(P9Error.NoEnt, t.getattr(fid, ""));
        try t.walk(root, 14, names.other);
        try t.walk(root, 15, names.other);
        try t.open(15, p9_o_rdwr);
        try t.write(15, "first");
        try t.create(root, "new", 0o600, 1000);
        try t.rename(root, "new", names.made);
        try std.testing.expectEqual(p9_s_ifreg | 0o644, (try t.getattr(14, "")).mode);
        try std.testing.expectEqualStrings("first", try t.read(15));
        try std.testing.expectError(P9Error.NoEnt, t.open(14, p9_o_rdonly));
        try std.testing.expectEqual(@as(u32, 0o600), try t.hostBits(names.other));
    }
}

test "names that are not one, though they could be, stay two" {
    const io = std.testing.io;
    var t = try ShareTest.init(std.testing.allocator, .{ .security_model = .mapped, .uid = 1000, .gid = 1000 });
    defer t.deinit();
    const root = ShareTest.user_fid;
    try t.attach(root, 1000);
    // Two names of one file.
    try t.create(root, "\u{e4}", 0o640, 1000);
    try t.tmp.dir.hardLink("workspace/\u{e4}", t.tmp.dir, "workspace/\u{f6}", io, .{});
    try t.walk(root, 10, "\u{e4}");
    try t.walk(root, 11, "\u{f6}");
    try t.unlink(root, "\u{e4}", 0);
    try std.testing.expectError(P9Error.NoEnt, t.getattr(10, ""));
    try std.testing.expectEqual(p9_s_ifreg | 0o640, (try t.getattr(11, "")).mode);
    // Of two hard links, renaming one to the other changes neither.
    try t.tmp.dir.hardLink("workspace/\u{f6}", t.tmp.dir, "workspace/a", io, .{});
    try t.walk(root, 12, "a");
    try t.rename(root, "\u{f6}", "a");
    for ([_]u32{ 11, 12 }) |fid| try std.testing.expectEqual(p9_s_ifreg | 0o640, (try t.getattr(fid, "")).mode);

    try std.testing.expectEqualStrings("/w/\u{e4}", aliasIn("/w/\u{e4}/f", "/w/a\u{308}").?);
    try std.testing.expectEqualStrings("/w/A/b", aliasIn("/w/A/b", "/w/a/B").?);
    for ([_][2][]const u8{ .{ "/w/a/f", "/w/a" }, .{ "/w/\u{e4}", "/w/\u{e4}/f" }, .{ "/w/ab", "/w/a" }, .{ "/w", "/x" } }) |pair| {
        try std.testing.expectEqual(null, aliasIn(pair[0], pair[1]));
    }
}

test "no symlink below the share's root is followed" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var t = try ShareTest.init(allocator, .{ .security_model = .mapped, .uid = 1000, .gid = 1000 });
    defer t.deinit();
    const root = ShareTest.user_fid;
    try t.attach(root, 1000);
    try t.tmp.dir.createDir(io, "outside", .default_dir);
    try t.tmp.dir.writeFile(io, .{ .sub_path = "outside/f", .data = "secret" });

    try t.mkdir(root, "d", 0o755, 1000);
    try t.walk(root, 10, "d");
    try t.create(10, "f", 0o644, 1000);
    try t.walk(10, 11, "f");
    try t.walk(root, 12, "d");
    try t.open(12, p9_o_rdonly);
    // A symlink where the paths of these fids lead through, and one at the end.
    try t.tmp.dir.deleteTree(io, "workspace/d");
    try t.tmp.dir.symLink(io, "../outside", "workspace/d", .{});
    try t.tmp.dir.symLink(io, "../outside/f", "workspace/l", .{});

    try std.testing.expect(std.meta.isError(t.open(11, p9_o_rdonly)));
    try std.testing.expect(std.meta.isError(t.getattr(11, "")));
    try std.testing.expect(std.meta.isError(t.setattr(11, p9_setattr_mode, 0o777, 0, 0)));
    try std.testing.expect(std.meta.isError(t.setTimes(11, p9_setattr_mtime, 0, 0, 0)));
    try std.testing.expect(std.meta.isError(t.walk(10, 13, "f")));
    try std.testing.expect(std.meta.isError(t.readdir(12)));
    try std.testing.expect(std.meta.isError(t.create(10, "new", 0o644, 1000)));
    try std.testing.expect(std.meta.isError(t.create(10, "f", 0o644, 1000)));
    try std.testing.expect(std.meta.isError(t.create(root, "l", 0o644, 1000)));
    try std.testing.expect(std.meta.isError(t.mkdir(10, "new", 0o755, 1000)));
    try std.testing.expect(std.meta.isError(t.rename(10, "f", "g")));
    try std.testing.expect(std.meta.isError(t.unlink(10, "f", 0)));

    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("secret", try t.tmp.dir.readFile(io, "outside/f", &buf));
    try std.testing.expectError(error.FileNotFound, t.tmp.dir.statFile(io, "outside/new", .{}));
}

test "after a resume an open file is the one it was, or none" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var t = try ShareTest.init(allocator, .{ .security_model = .mapped, .uid = 1000, .gid = 1000 });
    defer t.deinit();
    const root = ShareTest.user_fid;
    try t.attach(root, 1000);
    const names = [_][]const u8{ "replaced", "linked", "deleted", "moved" };
    for (names, 20..) |name, fid| {
        try t.create(root, name, 0o644, 1000);
        try t.walk(root, @intCast(fid), name);
        try t.open(@intCast(fid), p9_o_rdwr);
        try t.write(@intCast(fid), name);
    }
    try t.rename(root, "moved", "there");
    try t.unlink(root, "deleted", 0);
    var saved: std.Io.Writer.Allocating = .init(allocator);
    defer saved.deinit();
    try t.backend.writeSnapshot(std.testing.io, &saved.writer);

    // Other files get the names meanwhile.
    const dir = t.tmp.dir;
    try dir.writeFile(io, .{ .sub_path = "outside", .data = "other" });
    try dir.writeFile(io, .{ .sub_path = "new", .data = "other" });
    try dir.rename("new", dir, "workspace/replaced", io);
    try dir.deleteFile(io, "workspace/linked");
    try dir.symLink(io, "../outside", "workspace/linked", .{});
    try dir.writeFile(io, .{ .sub_path = "workspace/deleted", .data = "other" });
    try dir.writeFile(io, .{ .sub_path = "workspace/moved", .data = "other" });

    var reader: std.Io.Reader = .fixed(saved.written());
    try t.backend.readSnapshot(allocator, io, &reader, true);
    for (20..23) |fid| {
        try std.testing.expectError(P9Error.Stale, t.read(@intCast(fid)));
        try std.testing.expectError(P9Error.Stale, t.write(@intCast(fid), "x"));
    }
    try std.testing.expectEqualStrings("moved", try t.read(23));
    try t.write(23, "still");
    var buf: [16]u8 = undefined;
    for ([_][]const u8{ "outside", "workspace/replaced", "workspace/deleted", "workspace/moved" }) |path| {
        try std.testing.expectEqualStrings("other", try dir.readFile(io, path, &buf));
    }
    try std.testing.expectEqualStrings("still", try dir.readFile(io, "workspace/there", &buf));
}

test "a machine that was copied with its folder has the copies open" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var t = try ShareTest.init(allocator, .{ .security_model = .mapped, .uid = 1000, .gid = 1000 });
    defer t.deinit();
    const root = ShareTest.user_fid;
    try t.attach(root, 1000);
    const names = [_][]const u8{ "log", "touched", "grown", "gone" };
    for (names, 20..) |name, fid| {
        try t.create(root, name, 0o644, 1000);
        try t.walk(root, @intCast(fid), name);
        try t.open(@intCast(fid), if (fid == 20) p9_o_rdwr | p9_o_append else p9_o_rdonly);
        const path = try std.fs.path.join(allocator, &.{ "workspace", name });
        defer allocator.free(path);
        try t.tmp.dir.writeFile(io, .{ .sub_path = path, .data = name });
    }
    var saved: std.Io.Writer.Allocating = .init(allocator);
    defer saved.deinit();
    try t.backend.writeSnapshot(io, &saved.writer);

    // What clonefile(2) or `cp -Rp` of the folder gives, and what is no copy.
    const dir = t.tmp.dir;
    try dir.rename("workspace", dir, "original", io);
    try dir.createDir(io, "workspace", .default_dir);
    var from = try dir.openDir(io, "original", .{});
    defer from.close(io);
    var to = try dir.openDir(io, "workspace", .{});
    defer to.close(io);
    for (names[0..3]) |name| {
        try to.writeFile(io, .{ .sub_path = name, .data = if (std.mem.eql(u8, name, "grown")) "grown since" else name });
        const file = try to.openFile(io, name, .{ .mode = .write_only });
        defer file.close(io);
        const mtime = (try from.statFile(io, name, .{})).mtime;
        const later: std.Io.Timestamp = .{ .nanoseconds = mtime.nanoseconds + 1000 };
        const time: std.Io.Timestamp = if (std.mem.eql(u8, name, "touched")) later else mtime;
        try file.setTimestamps(io, .{ .access_timestamp = .{ .new = time }, .modify_timestamp = .{ .new = time } });
    }

    for (0..2) |_| {
        var reader: std.Io.Reader = .fixed(saved.written());
        try t.backend.readSnapshot(allocator, io, &reader, true);
        try std.testing.expectEqual(@as(usize, 0), reader.bufferedLen());
        try std.testing.expect(std.mem.startsWith(u8, try t.read(20), "log"));
        try t.write(20, "+");
        for (21..24) |fid| try std.testing.expectError(P9Error.Stale, t.read(@intCast(fid)));
        // Saved again, the copy is itself.
        saved.clearRetainingCapacity();
        try t.backend.writeSnapshot(io, &saved.writer);
    }
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("log++", try to.readFile(io, "log", &buf));
    try std.testing.expectEqualStrings("log", try from.readFile(io, "log", &buf));
}

/// Backend.writeSnapshot of machine format 4: no inode numbers.
fn writeFidsFormat4(backend: *const Backend, w: *std.Io.Writer) !void {
    try w.writeInt(u32, @intCast(backend.root_path.len), .little);
    try w.writeAll(backend.root_path);
    try w.writeInt(u32, backend.msize, .little);
    try w.writeInt(u32, @intCast(backend.fids.items.len), .little);
    for (backend.fids.items) |fid| {
        try w.writeInt(u32, fid.fid, .little);
        try w.writeInt(u32, fid.uid, .little);
        try w.writeByte(@as(u8, @intFromBool(fid.opened)) |
            @as(u8, @intFromBool(fid.is_dir)) << 1 |
            @as(u8, @intFromBool(fid.readable)) << 2 |
            @as(u8, @intFromBool(fid.writable)) << 3 |
            @as(u8, @intFromBool(fid.append)) << 4);
        try w.writeInt(u32, @intCast(fid.path.len), .little);
        try w.writeAll(fid.path);
    }
}

test "a fid table of machine format 4 loads, and nothing is written to a file that may be another" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var t = try ShareTest.init(allocator, .{ .security_model = .mapped, .uid = 1000, .gid = 1000 });
    defer t.deinit();
    const root = ShareTest.user_fid;
    try t.attach(root, 1000);
    try t.mkdir(root, "d", 0o755, 1000);
    try t.walk(root, 10, "d");
    try t.walk(root, 11, "d");
    try t.open(11, p9_o_rdonly);
    const Open = struct { name: []const u8, fid: u32, flags: u32 };
    const opened = [_]Open{
        .{ .name = "read", .fid = 20, .flags = p9_o_rdonly },
        .{ .name = "written", .fid = 21, .flags = p9_o_wronly },
        .{ .name = "both", .fid = 22, .flags = p9_o_rdwr | p9_o_append },
        .{ .name = "gone", .fid = 23, .flags = p9_o_rdonly },
    };
    for (opened) |file| {
        try t.create(10, file.name, 0o644, 1000);
        const path = try std.fs.path.join(allocator, &.{ "workspace/d", file.name });
        defer allocator.free(path);
        try t.tmp.dir.writeFile(io, .{ .sub_path = path, .data = file.name });
        try t.walk(10, file.fid, file.name);
        try t.open(file.fid, file.flags);
    }
    try t.walk(10, 24, "written");
    const count = t.backend.fids.items.len;
    var saved: std.Io.Writer.Allocating = .init(allocator);
    defer saved.deinit();
    try writeFidsFormat4(&t.backend, &saved.writer);
    try t.tmp.dir.deleteFile(io, "workspace/d/gone");

    var reader: std.Io.Reader = .fixed(saved.written());
    try t.backend.readSnapshot(allocator, io, &reader, false);
    try std.testing.expectEqual(@as(usize, 0), reader.bufferedLen());
    try std.testing.expectEqual(count, t.backend.fids.items.len);

    // Saved again (with inode numbers) and resumed, it is the same.
    for (0..2) |_| {
        // Folders, and fids that are not open, are found by their paths.
        try std.testing.expect(std.mem.indexOf(u8, try t.readdir(11), "written") != null);
        try std.testing.expectEqual(p9_s_ifreg | 0o644, (try t.getattr(24, "")).mode);
        try t.open(24, p9_o_rdwr);
        try t.write(24, "written");
        try std.testing.expectEqualStrings("read", try t.read(20));
        for ([_]u32{ 21, 22 }) |fid| {
            try std.testing.expectError(P9Error.Stale, t.write(fid, "x"));
            try std.testing.expectError(P9Error.Stale, t.setattr(fid, p9_setattr_size, 0, 0, 0));
        }
        try std.testing.expectError(P9Error.Stale, t.read(22));
        try std.testing.expectError(P9Error.Stale, t.read(23));
        try t.tmp.dir.writeFile(io, .{ .sub_path = "workspace/d/gone", .data = "another" });
        var buf: [16]u8 = undefined;
        try std.testing.expectEqualStrings("written", try t.tmp.dir.readFile(io, "workspace/d/written", &buf));
        try std.testing.expectEqualStrings("both", try t.tmp.dir.readFile(io, "workspace/d/both", &buf));

        saved.clearRetainingCapacity();
        try t.backend.writeSnapshot(std.testing.io, &saved.writer);
        reader = .fixed(saved.written());
        try t.backend.readSnapshot(allocator, io, &reader, true);
    }

    // One that is cut short is an error, wherever that is.
    saved.clearRetainingCapacity();
    try writeFidsFormat4(&t.backend, &saved.writer);
    for (0..saved.written().len) |len| {
        reader = .fixed(saved.written()[0..len]);
        try std.testing.expectError(error.EndOfStream, t.backend.readSnapshot(allocator, io, &reader, false));
    }
}

test "a snapshot resumes when an open file is gone, renamed or a directory now" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var t = try ShareTest.init(allocator, .{ .security_model = .mapped, .uid = 1000, .gid = 1000 });
    defer t.deinit();
    try t.attach(ShareTest.user_fid, 1000);
    const names = [_][]const u8{ "gone", "dir", "kept" };
    for (names, 0..) |name, i| {
        try t.create(ShareTest.user_fid, name, 0o644, 1000);
        const fid: u32 = 20 + @as(u32, @intCast(i));
        try t.walk(ShareTest.user_fid, fid, name);
        var req: std.ArrayList(u8) = .empty;
        defer req.deinit(allocator);
        try appendTestU32(allocator, &req, fid);
        try appendTestU32(allocator, &req, p9_o_rdwr);
        try t.request(12, req.items);
        const file = t.backend.find(fid).?;
        _ = try writeFile(io, t.backend, file, 0, name);
    }
    var saved: std.Io.Writer.Allocating = .init(allocator);
    defer saved.deinit();
    try t.backend.writeSnapshot(std.testing.io, &saved.writer);

    const gone = try t.hostPath_("gone");
    defer allocator.free(gone);
    const dir = try t.hostPath_("dir");
    defer allocator.free(dir);
    try std.Io.Dir.cwd().deleteFile(io, gone);
    try std.Io.Dir.cwd().deleteFile(io, dir);
    try std.Io.Dir.cwd().createDir(io, dir, .default_dir);

    var reader: std.Io.Reader = .fixed(saved.written());
    try t.backend.readSnapshot(allocator, io, &reader, true);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    try std.testing.expectError(P9Error.Stale, readFile(allocator, io, t.backend, t.backend.find(20).?, 0, 100, &out));
    try std.testing.expectError(P9Error.Stale, writeFile(io, t.backend, t.backend.find(20).?, 0, "x"));
    out.clearRetainingCapacity();
    try std.testing.expect(std.meta.isError(readFile(allocator, io, t.backend, t.backend.find(21).?, 0, 100, &out)));
    out.clearRetainingCapacity();
    try readFile(allocator, io, t.backend, t.backend.find(22).?, 0, 100, &out);
    try std.testing.expectEqualStrings("kept", out.items);
}

test "none model: the configured owner, always" {
    var t = try ShareTest.init(std.testing.allocator, .{ .security_model = .none, .uid = 1000, .gid = 1000 });
    defer t.deinit();
    try t.attach(ShareTest.user_fid, 1000);
    try t.attach(ShareTest.root_fid, 0);
    try t.create(ShareTest.root_fid, "f", 0o644, 0);
    try std.testing.expectEqual(ShareTest.Attr{ .mode = p9_s_ifreg | 0o644, .uid = 1000, .gid = 1000 }, try t.getattr(ShareTest.root_fid, "f"));
    try t.walk(ShareTest.root_fid, 10, "f");
    try t.setattr(10, p9_setattr_uid | p9_setattr_gid, 0, 0, 0);
    try std.testing.expectEqual(@as(u32, 1000), (try t.getattr(ShareTest.root_fid, "f")).uid);
    try t.setattr(10, p9_setattr_mode, 0o755, 0, 0);
    try std.testing.expectEqual(@as(u32, p9_s_ifreg | 0o755), (try t.getattr(ShareTest.user_fid, "f")).mode);
    // The host user's bits stay.
    try t.setattr(10, p9_setattr_mode, 0o444, 0, 0);
    try std.testing.expectEqual(@as(u32, p9_s_ifreg | 0o644), (try t.getattr(ShareTest.user_fid, "f")).mode);
    try std.testing.expectEqual(@as(?AttrRecord, null), try t.record("f"));
}

test "mapped model folds the attach model's mode file into the host files" {
    const allocator = std.testing.allocator;
    var t = try ShareTest.init(allocator, .{ .security_model = .mapped, .uid = 1000, .gid = 1000 });
    defer t.deinit();
    for ([_][]const u8{ "run.sh", "ro" }) |name| {
        const path = try t.hostPath_(name);
        defer allocator.free(path);
        var f = try std.Io.Dir.cwd().createFile(std.testing.io, path, .{});
        f.close(std.testing.io);
    }
    const meta_dir = try t.hostPath_(workspace_meta_dir);
    defer allocator.free(meta_dir);
    try std.Io.Dir.cwd().createDirPath(std.testing.io, meta_dir);
    const db_path = try std.fs.path.join(allocator, &.{ meta_dir, workspace_mode_db_file });
    defer allocator.free(db_path);
    var db = try std.Io.Dir.cwd().createFile(std.testing.io, db_path, .{});
    try db.writeStreamingAll(std.testing.io, "755 run.sh\n444 ro\n644 gone\n");
    db.close(std.testing.io);

    try t.attach(ShareTest.user_fid, 1000);
    try std.testing.expectEqual(@as(u32, 0o755), try t.hostBits("run.sh"));
    try std.testing.expectEqual(@as(u32, p9_s_ifreg | 0o755), (try t.getattr(ShareTest.user_fid, "run.sh")).mode);
    try std.testing.expectEqual(@as(u32, 0o644), try t.hostBits("ro"));
    try std.testing.expectError(error.FileNotFound, statHost(std.testing.io, meta_dir));
    if (!t.attrs) return error.SkipZigTest;
    try std.testing.expectEqual(@as(u32, p9_s_ifreg | 0o444), (try t.getattr(ShareTest.user_fid, "ro")).mode);
}

test "attr records round-trip" {
    const rec: AttrRecord = .{ .mode = 0o1777, .gid = 7 };
    try std.testing.expectEqual(rec, AttrRecord.decode(&rec.encode()).?);
    try std.testing.expectEqual(@as(?AttrRecord, null), AttrRecord.decode("TA\x02\x00"));
}
