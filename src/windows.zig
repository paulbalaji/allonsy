const std = @import("std");
const win = std.os.windows;
const api = @cImport({
    @cDefine("WIN32_LEAN_AND_MEAN", "1");
    @cInclude("windows.h");
    @cInclude("shellapi.h");
});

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
