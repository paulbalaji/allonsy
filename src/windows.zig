const std = @import("std");
const win = std.os.windows;
const api = @cImport({
    @cDefine("WIN32_LEAN_AND_MEAN", "1");
    @cInclude("windows.h");
    @cInclude("shellapi.h");
});

pub fn longLocalPath(allocator: std.mem.Allocator, path: []const u8) ?[]u8 {
    if (path.len < 3 or !std.ascii.isAlphabetic(path[0]) or path[1] != ':' or
        !std.fs.path.isSep(path[2]) or std.mem.indexOfScalar(u8, path, 0) != null) return null;
    const normalized = std.fs.path.resolveWindows(allocator, &.{path}) catch return null;
    defer allocator.free(normalized);
    const prefixed = std.fmt.allocPrint(allocator, "\\\\?\\{s}", .{normalized}) catch return null;
    defer allocator.free(prefixed);
    const wide = std.unicode.wtf8ToWtf16LeAllocZ(allocator, prefixed) catch return null;
    defer allocator.free(wide);
    var buffer: [win.PATH_MAX_WIDE]u16 = undefined;
    const len = api.GetLongPathNameW(wide.ptr, &buffer, buffer.len);
    if (len == 0 or len >= buffer.len) return null;
    const long = buffer[0..len];
    const extended = std.unicode.utf8ToUtf16LeStringLiteral("\\\\?\\");
    const plain = if (std.mem.startsWith(u16, long, extended)) long[extended.len..] else long;
    return std.unicode.wtf16LeToWtf8Alloc(allocator, plain) catch null;
}

pub const RegistryPathScope = enum { machine, user };

pub fn registryPath(allocator: std.mem.Allocator, scope: RegistryPathScope) !?[]u8 {
    const root_id = if (scope == .machine) win.HKEY_LOCAL_MACHINE else win.HKEY_CURRENT_USER;
    // Predefined HKEY values are signed Win32 LONG constants cast to pointers.
    const signed_id: i32 = @bitCast(@as(u32, @truncate(@intFromPtr(root_id))));
    const root: win.HKEY = @ptrFromInt(@as(usize, @bitCast(@as(isize, signed_id))));
    const key: [*:0]const u16 = if (scope == .machine)
        std.unicode.utf8ToUtf16LeStringLiteral("SYSTEM\\CurrentControlSet\\Control\\Session Manager\\Environment")
    else
        std.unicode.utf8ToUtf16LeStringLiteral("Environment");
    var buffer: [32_768]u16 = undefined;
    var bytes: win.DWORD = @sizeOf(@TypeOf(buffer));
    var value_type: win.DWORD = 0;
    // RegGetValueW expands REG_EXPAND_SZ using the current process environment.
    const registry = win.advapi32;
    const status = registry.RegGetValueW(
        root,
        key,
        std.unicode.utf8ToUtf16LeStringLiteral("Path"),
        registry.RRF.RT_ANY,
        &value_type,
        &buffer,
        &bytes,
    );
    if (status != 0 or (value_type != api.REG_SZ and value_type != api.REG_EXPAND_SZ) or
        bytes > @sizeOf(@TypeOf(buffer)) or bytes % @sizeOf(u16) != 0) return null;
    return decodeRegistryPath(allocator, buffer[0 .. bytes / @sizeOf(u16)]);
}

fn decodeRegistryPath(allocator: std.mem.Allocator, words: []const u16) !?[]u8 {
    const end = std.mem.indexOfScalar(u16, words, 0) orelse return null;
    if (end == 0 or end != words.len - 1) return null;
    return try std.unicode.wtf16LeToWtf8Alloc(allocator, words[0..end]);
}

test "Windows registry PATH decoding preserves path separators and Unicode" {
    const allocator = std.testing.allocator;
    const value = "C:\\Program Files\\WinGet;C:\\Users\\Zoë\\tools";
    const wide = std.unicode.utf8ToUtf16LeStringLiteral(value);
    const decoded = (try decodeRegistryPath(allocator, wide[0 .. wide.len + 1])) orelse return error.InvalidTestPath;
    defer allocator.free(decoded);
    try std.testing.expectEqualStrings(value, decoded);
    try std.testing.expect(try decodeRegistryPath(allocator, wide) == null);
    try std.testing.expect(try decodeRegistryPath(allocator, &.{ 'a', 0, 'b', 0 }) == null);
}

pub fn isolateStandardPipes() !void {
    for ([_]win.DWORD{ win.STD_INPUT_HANDLE, win.STD_OUTPUT_HANDLE, win.STD_ERROR_HANDLE }) |stream| {
        const handle = win.GetStdHandle(stream) catch |err| switch (err) {
            error.NoStandardHandleAttached => continue,
            else => return err,
        };
        if (api.GetFileType(handle) == api.FILE_TYPE_PIPE) {
            try win.SetHandleInformation(handle, win.HANDLE_FLAG_INHERIT, 0);
        }
    }
}

pub const ProcessJob = struct {
    handle: win.HANDLE,

    pub fn init(allocator: std.mem.Allocator, key: []const u8) !ProcessJob {
        const storage = try std.ascii.allocLowerString(allocator, key);
        defer allocator.free(storage);
        var digest: [std.crypto.hash.Blake3.digest_length]u8 = undefined;
        std.crypto.hash.Blake3.hash(storage, &digest, .{});
        const name = try std.fmt.allocPrint(allocator, "Local\\Allonsy-{s}", .{std.fmt.bytesToHex(digest, .lower)});
        defer allocator.free(name);
        const wide = try std.unicode.utf8ToUtf16LeAllocZ(allocator, name);
        defer allocator.free(wide);
        const handle = api.CreateJobObjectW(null, wide) orelse return error.CreateProcessJobFailed;
        errdefer win.CloseHandle(handle);
        const job: ProcessJob = .{ .handle = handle };
        var limits = std.mem.zeroes(api.JOBOBJECT_EXTENDED_LIMIT_INFORMATION);
        limits.BasicLimitInformation.LimitFlags = api.JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
        if (api.SetInformationJobObject(handle, api.JobObjectExtendedLimitInformation, &limits, @sizeOf(@TypeOf(limits))) == 0)
            return error.ConfigureProcessJobFailed;
        // Another worker may have just died. The file lock is held here, so any
        // processes still in the named job belong to that previous worker.
        if (try job.processCount() != 0) try job.terminate();
        return job;
    }

    pub fn close(self: ProcessJob) void {
        win.CloseHandle(self.handle);
    }

    pub fn attachAndStart(self: ProcessJob, child: std.process.Child) !void {
        if (api.AssignProcessToJobObject(self.handle, child.id) == 0) return error.AssignProcessJobFailed;
        if (api.ResumeThread(child.thread_handle) == std.math.maxInt(u32)) return error.ResumeProcessFailed;
    }

    pub fn terminate(self: ProcessJob) !void {
        if (try self.processCount() == 0) return;
        if (api.TerminateJobObject(self.handle, 1) == 0) return error.TerminateProcessJobFailed;
        for (0..500) |_| {
            if (try self.processCount() == 0) return;
            std.Thread.sleep(10 * std.time.ns_per_ms);
        }
        return error.ProcessJobTimedOut;
    }

    fn processCount(self: ProcessJob) !u32 {
        var accounting: api.JOBOBJECT_BASIC_ACCOUNTING_INFORMATION = undefined;
        if (api.QueryInformationJobObject(self.handle, api.JobObjectBasicAccountingInformation, &accounting, @sizeOf(@TypeOf(accounting)), null) == 0)
            return error.QueryProcessJobFailed;
        return accounting.ActiveProcesses;
    }

    pub fn exited(child: std.process.Child) !bool {
        win.WaitForSingleObject(child.id, 0) catch |err| switch (err) {
            error.WaitTimeOut => return false,
            else => return err,
        };
        return true;
    }
};

pub fn openPath(allocator: std.mem.Allocator, path: []const u8, reveal: bool) !u8 {
    const value = if (reveal) try std.fmt.allocPrint(allocator, "/select,\"{s}\"", .{path}) else path;
    const wide = try std.unicode.utf8ToUtf16LeAllocZ(allocator, value);
    const opened = if (reveal)
        api.ShellExecuteW(null, null, std.unicode.utf8ToUtf16LeStringLiteral("explorer.exe"), wide, null, api.SW_SHOWNORMAL)
    else
        api.ShellExecuteW(null, null, wide, null, null, api.SW_SHOWNORMAL);
    return if (@intFromPtr(opened) > 32) 0 else 1;
}
