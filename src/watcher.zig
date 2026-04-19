// watcher.zig — file-change detection + SSE hot-reload.
// Polls file mtimes every 300ms. Notifies SSE clients on any change.

const std = @import("std");
const runtime = @import("runtime");

const PthreadMutex = struct {
    inner: std.c.pthread_mutex_t = std.c.PTHREAD_MUTEX_INITIALIZER,
    pub fn lock(m: *PthreadMutex) void {
        _ = std.c.pthread_mutex_lock(&m.inner);
    }
    pub fn unlock(m: *PthreadMutex) void {
        _ = std.c.pthread_mutex_unlock(&m.inner);
    }
};
const log = std.log.scoped(.watcher);

pub const Client = struct {
    notified: std.atomic.Value(bool),

    pub fn init() Client {
        return .{ .notified = std.atomic.Value(bool).init(false) };
    }

    pub fn notify(self: *Client) void {
        self.notified.store(true, .release);
    }

    /// Spin-wait until notified (checks every 50ms).
    pub fn wait(self: *Client) void {
        while (!self.notified.load(.acquire)) {
            threadSleep(50 * std.time.ns_per_ms);
        }
    }
};

pub const Watcher = struct {
    allocator: std.mem.Allocator,
    watch_dir: []const u8,
    clients: std.ArrayList(*Client),
    mutex: PthreadMutex,
    mtimes: std.StringHashMap(std.Io.Timestamp),
    io: std.Io,
    /// Optional callback for route reloading
    on_change_fn: ?*const fn (ctx: *anyopaque) void = null,
    on_change_ctx: ?*anyopaque = null,

    pub fn init(allocator: std.mem.Allocator, watch_dir: []const u8) Watcher {
        return .{
            .allocator = allocator,
            .watch_dir = watch_dir,
            .clients = .empty,
            .mutex = .{},
            .mtimes = std.StringHashMap(std.Io.Timestamp).init(allocator),
            .io = runtime.io, // Use shared runtime.io instead of creating new Threaded
            .on_change_fn = null,
            .on_change_ctx = null,
        };
    }
    
    /// Set a callback to be called when files change (for route reloading)
    pub fn setOnChange(self: *Watcher, ctx: *anyopaque, callback: *const fn (ctx: *anyopaque) void) void {
        self.on_change_ctx = ctx;
        self.on_change_fn = callback;
    }

    pub fn deinit(self: *Watcher) void {
        self.clients.deinit(self.allocator);
        var it = self.mtimes.iterator();
        while (it.next()) |entry| self.allocator.free(entry.key_ptr.*);
        self.mtimes.deinit();
    }

    pub fn addClient(self: *Watcher, client: *Client) !void {
        self.mutex.lock();
        defer self.mutex.unlock();
        try self.clients.append(self.allocator, client);
    }

    fn broadcast(self: *Watcher) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.clients.items) |c| c.notify();
        self.clients.clearRetainingCapacity();
    }
    
    fn triggerReload(self: *Watcher) void {
        if (self.on_change_fn) |fn_ptr| {
            if (self.on_change_ctx) |ctx| {
                fn_ptr(ctx);
            }
        }
    }

    /// Poll loop — run in a background thread.
    pub fn run(self: *Watcher) void {
        while (true) {
            threadSleep(300 * std.time.ns_per_ms);
            if (self.pollOnce()) {
                log.info("change detected — reloading", .{});
                self.broadcast();
                self.triggerReload();
            }
        }
    }

    fn pollOnce(self: *Watcher) bool {
        var changed = false;
        var dir = std.Io.Dir.cwd().openDir(self.io, self.watch_dir, .{ .iterate = true }) catch |err| {
            log.err("pollOnce: cannot open '{s}' from current dir: {any}", .{ self.watch_dir, err });
            return false;
        };
        defer dir.close(self.io);

        var walker = dir.walk(self.allocator) catch |err| {
            log.err("pollOnce: walker failed: {any}", .{err});
            return false;
        };
        defer walker.deinit();

        while (true) {
            const entry = walker.next(self.io) catch |err| {
                log.err("pollOnce: walker.next failed: {any}", .{err});
                break;
            } orelse break;
            
            if (entry.kind != .file) continue;
            const stat = dir.statFile(self.io, entry.path, .{}) catch |err| {
                log.debug("pollOnce: statFile failed for {s}: {any}", .{ entry.path, err });
                continue;
            };
            const mtime = stat.mtime;

            const gop = self.mtimes.getOrPut(entry.path) catch |err| {
                log.err("pollOnce: getOrPut failed: {any}", .{err});
                continue;
            };
            
            if (gop.found_existing) {
                if (!std.meta.eql(mtime, gop.value_ptr.*)) {
                    log.info("file changed: {s}", .{entry.path});
                    gop.value_ptr.* = mtime;
                    changed = true;
                }
            } else {
                log.info("new file: {s}", .{entry.path});
                gop.key_ptr.* = self.allocator.dupe(u8, entry.path) catch continue;
                gop.value_ptr.* = mtime;
            }
        }
        return changed;
    }
};

/// Handle GET /_mer/events — blocks until a file changes, then sends SSE reload.
pub fn handleSse(
    watcher: *Watcher,
    alloc: std.mem.Allocator,
    std_req: *std.http.Server.Request,
) !void {
    var header_buf: [512]u8 = undefined;
    var bw = try std_req.respondStreaming(&header_buf, .{
        .respond_options = .{
            .status = .ok,
            .extra_headers = &.{
                .{ .name = "content-type", .value = "text/event-stream" },
                .{ .name = "cache-control", .value = "no-cache" },
                .{ .name = "connection", .value = "keep-alive" },
            },
        },
    });

    // Ping so the browser knows the stream is live.
    try bw.writer.writeAll(": connected\n\n");
    try bw.flush();

    const client = try alloc.create(Client);
    defer alloc.destroy(client);
    client.* = Client.init();
    try watcher.addClient(client);

    // Block until the watcher fires.
    client.wait();

    try bw.writer.writeAll("data: reload\n\n");
    try bw.end();
}

fn threadSleep(ns: u64) void {
    // Use Io.sleep with awake clock (monotonic, excludes system suspend time)
    _ = std.Io.sleep(runtime.io, .fromNanoseconds(ns), .awake) catch {};
}
