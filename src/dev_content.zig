// dev_content.zig — dev mode dynamic content serving
// Serves markdown files directly without pre-compiling to .zig

const std = @import("std");
const mer = @import("mer");

const log = std.log.scoped(.dev_content);

// Use PthreadMutex like the rest of merjs (Zig 0.16 compatible)
const PthreadMutex = struct {
    inner: std.c.pthread_mutex_t = std.c.PTHREAD_MUTEX_INITIALIZER,
    pub fn lock(m: *PthreadMutex) void {
        _ = std.c.pthread_mutex_lock(&m.inner);
    }
    pub fn unlock(m: *PthreadMutex) void {
        _ = std.c.pthread_mutex_unlock(&m.inner);
    }
};

pub const DevContentServer = struct {
    allocator: std.mem.Allocator,
    content_dir: []const u8,
    cache: std.StringHashMap([]const u8),
    mutex: PthreadMutex,
    
    pub fn init(allocator: std.mem.Allocator, content_dir: []const u8) DevContentServer {
        return .{
            .allocator = allocator,
            .content_dir = content_dir,
            .cache = std.StringHashMap([]const u8).init(allocator),
            .mutex = .{},
        };
    }
    
    pub fn deinit(self: *DevContentServer) void {
        var it = self.cache.iterator();
        while (it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            self.allocator.free(entry.value_ptr.*);
        }
        self.cache.deinit();
    }
    
    /// Try to serve a markdown file as HTML. Returns null if file doesn't exist.
    pub fn tryServe(self: *DevContentServer, alloc: std.mem.Allocator, path: []const u8, io: std.Io) ?mer.Response {
        // Map URL path to markdown file path
        const md_path = self.mapPath(path) orelse return null;
        defer self.allocator.free(md_path);
        
        // Read markdown file
        const content = self.readFile(md_path, io) orelse return null;
        defer self.allocator.free(content);
        
        // Simple markdown to HTML conversion (basic)
        const html = self.markdownToHtml(alloc, content) catch return null;
        
        return mer.Response.init(.ok, .html, html);
    }
    
    fn mapPath(self: *DevContentServer, url_path: []const u8) ?[]u8 {
        // Remove leading slash and add .md extension
        const rel_path = if (url_path.len > 0 and url_path[0] == '/') 
            url_path[1..] 
        else 
            url_path;
        
        if (rel_path.len == 0) {
            // Root path -> index.md
            return std.fs.path.join(self.allocator, &.{ self.content_dir, "index.md" }) catch return null;
        } else {
            // Create filename with .md extension: content/rel_path.md
            const with_ext = std.fmt.allocPrint(self.allocator, "{s}.md", .{rel_path}) catch return null;
            defer self.allocator.free(with_ext);
            return std.fs.path.join(self.allocator, &.{ self.content_dir, with_ext }) catch return null;
        }
    }
    
    fn readFile(self: *DevContentServer, path: []const u8, io: std.Io) ?[]u8 {
        return std.Io.Dir.cwd().readFileAlloc(io, path, self.allocator, .unlimited) catch null;
    }
    
    fn markdownToHtml(self: *DevContentServer, alloc: std.mem.Allocator, md: []const u8) ![]u8 {
        _ = self;
        // Very basic markdown to HTML - just wrap in pre for now
        // TODO: Use a proper markdown parser
        return std.fmt.allocPrint(alloc, 
            \\<!DOCTYPE html>
            \\<html><head><title>Dev Mode</title></head><body>
            \\<pre>{s}</pre>
            \\</body></html>
        , .{md});
    }
};
