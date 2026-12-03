const std = @import("std");
const win = std.os.windows;
const api = @cImport({
    @cDefine("WIN32_LEAN_AND_MEAN", "1");
    @cInclude("windows.h");
    @cInclude("shellapi.h");
});

pub const ProcessJob = struct {
    handle: win.HANDLE,

    pub fn init() !ProcessJob {
        const handle = api.CreateJobObjectW(null, null) orelse return error.CreateProcessJobFailed;
        errdefer win.CloseHandle(handle);
        var limits = std.mem.zeroes(api.JOBOBJECT_EXTENDED_LIMIT_INFORMATION);
        limits.BasicLimitInformation.LimitFlags = api.JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
        if (api.SetInformationJobObject(handle, api.JobObjectExtendedLimitInformation, &limits, @sizeOf(@TypeOf(limits))) == 0)
            return error.ConfigureProcessJobFailed;
        return .{ .handle = handle };
    }

    pub fn close(self: ProcessJob) void {
        win.CloseHandle(self.handle);
    }

    pub fn attachAndStart(self: ProcessJob, child: std.process.Child) !void {
        if (api.AssignProcessToJobObject(self.handle, child.id) == 0) return error.AssignProcessJobFailed;
        if (api.ResumeThread(child.thread_handle) == std.math.maxInt(u32)) return error.ResumeProcessFailed;
    }

    pub fn terminate(self: ProcessJob) !void {
        if (api.TerminateJobObject(self.handle, 1) == 0) return error.TerminateProcessJobFailed;
        var accounting: api.JOBOBJECT_BASIC_ACCOUNTING_INFORMATION = undefined;
        for (0..500) |_| {
            if (api.QueryInformationJobObject(self.handle, api.JobObjectBasicAccountingInformation, &accounting, @sizeOf(@TypeOf(accounting)), null) == 0)
                return error.QueryProcessJobFailed;
            if (accounting.ActiveProcesses == 0) return;
            std.Thread.sleep(10 * std.time.ns_per_ms);
        }
        return error.ProcessJobTimedOut;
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
