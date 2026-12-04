const std = @import("std");
const download = @import("download.zig");

pub const usage =
    \\usage: allonsy [OPTIONS] SOURCE...
    \\       allonsy COMMAND [ARGS...]
    \\
;

const download_options_help =
    \\Download options
    \\  -o, --output-dir DIR      Destination directory (default: ~/Movies).
    \\  --profile NAME            Use a saved profile and override it with these options.
    \\  --format SELECTOR         Choose formats with a yt-dlp selector.
    \\  --container FORMAT        Merge or remux to mkv (default), mp4, webm, mov, avi, or flv.
    \\  --audio FORMAT            Extract audio (for example, best, mp3, or opus).
    \\  --playlist                Download every selected entry in a playlist.
    \\  --playlist-items ITEMS    Select playlist entries (for example, 1,3:5).
    \\  --subtitles LANGUAGES     Save subtitles for the given comma-separated languages.
    \\  --auto-subs               Also save automatically generated subtitles.
    \\  --thumbnail               Save the thumbnail alongside the media.
    \\  --info-json               Save the available video metadata as JSON.
    \\  --section START-END       Download a time range. Repeat for multiple clips.
    \\  --filename TEMPLATE       Customize the output filename, ending in .%(ext)s.
    \\  --cookies-file FILE       Use a Netscape cookie jar.
    \\  --cookies-from-browser BROWSER[:PROFILE]  Use cookies from a local browser.
    \\  --header 'NAME: VALUE'    Set a request header. Repeat to add headers.
    \\  --extractor-args ARGS     Pass yt-dlp extractor settings.
    \\  --postprocessor-args ARGS  Pass yt-dlp postprocessing settings.
    \\  --before-download FILE    Run a local executable before this job.
    \\  --after-download FILE     Run a local executable after this job succeeds.
    \\  --on-failure FILE         Run a local executable after a downloader failure.
    \\  --rate-limit RATE         Limit download speed (for example, 2M).
    \\
    \\Use --option=VALUE when a value begins with a dash.
    \\
;

const wordmark =
    \\ > >      ###  #     #      ###  #   #  #### #   #
    \\  > >    #   # #     #     #   # ##  # #      # #
    \\   > >   ##### #     #     #   # # # #  ###    #
    \\  > >    #   # #     #     #   # #  ##     #   #
    \\ > >     #   # ##### #####  ###  #   # ####    #
    \\
;

pub const help = wordmark ++ "\n" ++ usage ++
    \\
    \\Download the best available video and audio streams and losslessly mux them into MKV by default.
    \\SOURCE is a video URL or YouTube video ID. Pass -- before a source beginning with a dash.
    \\
    \\Commands
    \\  download [OPTIONS] SOURCE...  Download one or more sources.
    \\  formats SOURCE                List available formats.
    \\  playlist SOURCE               List playlist entries as JSON lines.
    \\  doctor                        Check download dependencies.
    \\  queue                         Manage queued downloads.
    \\  library                       Browse and manage downloaded files.
    \\  profile                       Manage saved download settings.
    \\  subscription                  Check sources for new downloads.
    \\  backup                        Save and restore profiles, subscriptions, and library.
    \\
    \\Run allonsy COMMAND --help for command usage.
    \\Pass -h or --help for help, or --version for the Allonsy version.
    \\
    \\
++ download_options_help;

pub const version = "Allonsy 3.4.0\n";

pub const DownloadRequest = struct {
    sources: []const []const u8,
    options: download.Options,
    profile: ?[]const u8,
    disable_audio_extraction: bool = false,
};

pub const QueueAction = union(enum) {
    add: DownloadRequest,
    list,
    run: ?u64,
    retry: u64,
    retry_failed,
    pause: u64,
    resume_job: u64,
    cancel: u64,
    remove: u64,
    log: u64,
};

pub const LibraryAction = union(enum) {
    list: ?[]const u8,
    export_json,
    metrics,
    metadata: u64,
    search_subtitles: []const u8,
    search_embedded_subtitles: struct { query: []const u8, language: []const u8, file_query: []const u8 },
    bookmarks: ?[]const u8,
    import_file: []const u8,
    favorite: struct { id: u64, enabled: bool },
    details: struct { id: u64, tags: ?[]const u8 = null, notes: ?[]const u8 = null },
    open: u64,
    reveal: u64,
    forget: u64,
    convert: struct { id: u64, output: []const u8 },
};

pub const ProfileAction = union(enum) {
    list,
    set: @import("state.zig").Profile,
    show: []const u8,
    remove: []const u8,
};

pub const SubscriptionAction = union(enum) {
    list,
    add: struct { name: []const u8, url: []const u8, every_hours: u32, profile: ?[]const u8 },
    run: ?[]const u8,
    reconcile: []const u8,
    remove: []const u8,
    active: struct { name: []const u8, enabled: bool },
};

pub const Action = union(enum) {
    help: []const u8,
    version,
    download: DownloadRequest,
    formats: []const u8,
    playlist: []const u8,
    doctor,
    queue: QueueAction,
    library: LibraryAction,
    profile: ProfileAction,
    subscription: SubscriptionAction,
    backup: BackupAction,
    invalid: []const u8,
};

pub const BackupAction = union(enum) {
    save: []const u8,
    save_portable: []const u8,
    restore: []const u8,
    restore_moved: struct { filename: []const u8, old_root: []const u8, new_root: []const u8 },
};

const Operation = enum {
    download,
    formats,
    playlist,
    doctor,
    queue_list,
    queue_add,
    queue_run,
    queue_retry,
    queue_retry_failed,
    queue_pause,
    queue_resume,
    queue_cancel,
    queue_remove,
    queue_log,
    library_list,
    library_export,
    library_metrics,
    library_metadata,
    library_search_subtitles,
    library_search_embedded_subtitles,
    library_bookmarks,
    library_import,
    library_favorite,
    library_tags,
    library_note,
    library_open,
    library_reveal,
    library_forget,
    library_convert,
    profile_list,
    profile_set,
    profile_show,
    profile_remove,
    subscription_list,
    subscription_add,
    subscription_run,
    subscription_reconcile,
    subscription_remove,
    subscription_active,
    backup_save,
    backup_save_portable,
    backup_restore,
    backup_restore_moved,
};

const Arity = enum {
    none,
    optional,
    one,
    two,
    three,
    one_to_three,
    one_or_more,

    fn accepts(arity: Arity, count: usize) bool {
        return switch (arity) {
            .none => count == 0,
            .optional => count <= 1,
            .one => count == 1,
            .two => count == 2,
            .three => count == 3,
            .one_to_three => count >= 1 and count <= 3,
            .one_or_more => count != 0,
        };
    }
};

const FlagScope = enum {
    none,
    download,
    profile,
    subscription,

    fn accepts(scope: FlagScope, flag: Flag) bool {
        return switch (scope) {
            .none => false,
            .download => flag != .every and flag != .match_host and flag != .match_url,
            .profile => flag != .profile and flag != .every,
            .subscription => flag == .profile or flag == .every,
        };
    }
};

const Command = struct {
    // The usage is also the command path used to report an operand error.
    usage: []const u8,
    operation: Operation,
    arity: Arity,
    flags: FlagScope = .none,

    fn matches(command: Command, argument: []const u8) bool {
        const name_end = std.mem.indexOfScalar(u8, command.usage, ' ') orelse command.usage.len;
        return std.mem.eql(u8, command.usage[0..name_end], argument);
    }
};

const download_command: Command = .{ .usage = "download [OPTIONS] SOURCE...", .operation = .download, .arity = .one_or_more, .flags = .download };
const top_commands = [_]Command{
    download_command,
    .{ .usage = "formats SOURCE", .operation = .formats, .arity = .one },
    .{ .usage = "playlist SOURCE", .operation = .playlist, .arity = .one },
    .{ .usage = "doctor", .operation = .doctor, .arity = .none },
};
const queue_commands = [_]Command{
    .{ .usage = "list", .operation = .queue_list, .arity = .none },
    .{ .usage = "add [OPTIONS] SOURCE...", .operation = .queue_add, .arity = .one_or_more, .flags = .download },
    .{ .usage = "run [ID]", .operation = .queue_run, .arity = .optional },
    .{ .usage = "retry ID", .operation = .queue_retry, .arity = .one },
    .{ .usage = "retry-failed", .operation = .queue_retry_failed, .arity = .none },
    .{ .usage = "pause ID", .operation = .queue_pause, .arity = .one },
    .{ .usage = "resume ID", .operation = .queue_resume, .arity = .one },
    .{ .usage = "cancel ID", .operation = .queue_cancel, .arity = .one },
    .{ .usage = "remove ID", .operation = .queue_remove, .arity = .one },
    .{ .usage = "log ID", .operation = .queue_log, .arity = .one },
};
const library_commands = [_]Command{
    .{ .usage = "list [QUERY]", .operation = .library_list, .arity = .optional },
    .{ .usage = "export", .operation = .library_export, .arity = .none },
    .{ .usage = "metrics", .operation = .library_metrics, .arity = .none },
    .{ .usage = "metadata ID", .operation = .library_metadata, .arity = .one },
    .{ .usage = "search-subtitles QUERY", .operation = .library_search_subtitles, .arity = .one },
    .{ .usage = "search-embedded-subtitles QUERY [LANGUAGE [FILE_QUERY]]", .operation = .library_search_embedded_subtitles, .arity = .one_to_three },
    .{ .usage = "bookmarks [QUERY]", .operation = .library_bookmarks, .arity = .optional },
    .{ .usage = "import FILE", .operation = .library_import, .arity = .one },
    .{ .usage = "favorite ID on|off", .operation = .library_favorite, .arity = .two },
    .{ .usage = "tags ID TAGS", .operation = .library_tags, .arity = .two },
    .{ .usage = "note ID TEXT", .operation = .library_note, .arity = .two },
    .{ .usage = "open ID", .operation = .library_open, .arity = .one },
    .{ .usage = "reveal ID", .operation = .library_reveal, .arity = .one },
    .{ .usage = "forget ID", .operation = .library_forget, .arity = .one },
    .{ .usage = "convert ID OUTPUT", .operation = .library_convert, .arity = .two },
};
const profile_commands = [_]Command{
    .{ .usage = "list", .operation = .profile_list, .arity = .none },
    .{ .usage = "set NAME [--match-host HOST | --match-url PATTERN] [OPTIONS]", .operation = .profile_set, .arity = .one, .flags = .profile },
    .{ .usage = "show NAME", .operation = .profile_show, .arity = .one },
    .{ .usage = "remove NAME", .operation = .profile_remove, .arity = .one },
};
const subscription_commands = [_]Command{
    .{ .usage = "list", .operation = .subscription_list, .arity = .none },
    .{ .usage = "add NAME URL [--every HOURS] [--profile NAME]", .operation = .subscription_add, .arity = .two, .flags = .subscription },
    .{ .usage = "run [NAME]", .operation = .subscription_run, .arity = .optional },
    .{ .usage = "reconcile NAME", .operation = .subscription_reconcile, .arity = .one },
    .{ .usage = "remove NAME", .operation = .subscription_remove, .arity = .one },
    .{ .usage = "active NAME on|off", .operation = .subscription_active, .arity = .two },
};
const backup_commands = [_]Command{
    .{ .usage = "save FILE", .operation = .backup_save, .arity = .one },
    .{ .usage = "save-portable FILE", .operation = .backup_save_portable, .arity = .one },
    .{ .usage = "restore FILE", .operation = .backup_restore, .arity = .one },
    .{ .usage = "restore-moved FILE OLD_ROOT NEW_ROOT", .operation = .backup_restore_moved, .arity = .three },
};

const Group = enum {
    queue,
    library,
    profile,
    subscription,
    backup,

    fn commands(group: Group) []const Command {
        return switch (group) {
            .queue => &queue_commands,
            .library => &library_commands,
            .profile => &profile_commands,
            .subscription => &subscription_commands,
            .backup => &backup_commands,
        };
    }

    fn helpText(comptime group: Group) []const u8 {
        var result: []const u8 = "usage: allonsy " ++ @tagName(group) ++ " [COMMAND]\n\n";
        for (group.commands()) |command| {
            result = result ++ "  " ++ command.usage ++ "\n";
        }
        return switch (group) {
            .queue => result ++ "\nUse run to start queued jobs. Retry moves a failed job back into the queue.\n\n" ++ download_options_help,
            .profile => result ++ "\nSee `allonsy download --help` for the available options.\n" ++
                "Set replaces the settings for NAME. Select a saved profile with --profile on download or queue add.\n",
            .subscription => result ++ "\nThe default interval is 24 hours. Run with no name to check due subscriptions, or pass a name to check it now.\n",
            .library => result ++ "\nGive OUTPUT a file extension for conversion. Forget removes the library record and keeps the file.\n",
            .backup => result ++ "\nSave-portable includes playback positions and bookmarks. Backups contain library records, not the media files.\n" ++
                "Restore adds missing entries and keeps existing entries with the same name or path.\n",
        };
    }
};

const Flag = enum {
    output_dir,
    profile,
    format,
    container,
    audio,
    playlist,
    playlist_items,
    subtitles,
    auto_subs,
    thumbnail,
    info_json,
    section,
    filename,
    cookies_file,
    cookies_browser,
    header,
    extractor_args,
    postprocessor_args,
    before_download,
    after_download,
    on_failure,
    rate_limit,
    match_host,
    match_url,
    every,

    fn requiresValue(flag: Flag) bool {
        return switch (flag) {
            .playlist, .auto_subs, .thumbnail, .info_json => false,
            else => true,
        };
    }
};

const flags = std.StaticStringMap(Flag).initComptime(.{
    .{ "-o", .output_dir },
    .{ "--output-dir", .output_dir },
    .{ "--profile", .profile },
    .{ "--format", .format },
    .{ "--container", .container },
    .{ "--audio", .audio },
    .{ "--playlist", .playlist },
    .{ "--playlist-items", .playlist_items },
    .{ "--subtitles", .subtitles },
    .{ "--auto-subs", .auto_subs },
    .{ "--thumbnail", .thumbnail },
    .{ "--info-json", .info_json },
    .{ "--section", .section },
    .{ "--filename", .filename },
    .{ "--cookies-file", .cookies_file },
    .{ "--cookies-from-browser", .cookies_browser },
    .{ "--header", .header },
    .{ "--extractor-args", .extractor_args },
    .{ "--postprocessor-args", .postprocessor_args },
    .{ "--before-download", .before_download },
    .{ "--after-download", .after_download },
    .{ "--on-failure", .on_failure },
    .{ "--match-host", .match_host },
    .{ "--match-url", .match_url },
    .{ "--rate-limit", .rate_limit },
    .{ "--every", .every },
});

pub fn parse(allocator: std.mem.Allocator, args: []const []const u8) !Action {
    if (args.len > 0) {
        for (top_commands) |command| {
            if (command.matches(args[0])) return parseCommand(allocator, command, null, args[1..]);
        }
        if (std.meta.stringToEnum(Group, args[0])) |group| {
            return parseGroup(allocator, group, args[1..]);
        }
    }
    return parseCommand(allocator, download_command, null, args);
}

fn parseGroup(allocator: std.mem.Allocator, group: Group, args: []const []const u8) !Action {
    const commands = group.commands();
    if (args.len == 0) return parseCommand(allocator, commands[0], group, args);
    if (isHelp(args[0])) return .{ .help = groupHelp(group) };
    if (std.mem.eql(u8, args[0], "--version")) return .version;
    for (commands) |command| {
        if (command.matches(args[0])) return parseCommand(allocator, command, group, args[1..]);
    }
    return .{ .invalid = try std.fmt.allocPrint(allocator, "unrecognized {s} command: {s}", .{ @tagName(group), args[0] }) };
}

fn groupHelp(group: Group) []const u8 {
    return switch (group) {
        inline else => |tag| comptime tag.helpText(),
    };
}

fn parseCommand(
    allocator: std.mem.Allocator,
    command: Command,
    group: ?Group,
    args: []const []const u8,
) !Action {
    var operands: std.ArrayList([]const u8) = .empty;
    defer operands.deinit(allocator);
    var options: download.Options = .{};
    var sections: std.ArrayList([]const u8) = .empty;
    var headers: std.ArrayList([]const u8) = .empty;
    var profile: ?[]const u8 = null;
    var match: ProfileMatch = .{};
    var every_hours: u32 = 24;
    var parse_options = true;

    var index: usize = 0;
    while (index < args.len) : (index += 1) {
        const argument = args[index];
        if (!parse_options or !isOption(argument)) {
            try operands.append(allocator, argument);
            continue;
        }
        if (std.mem.eql(u8, argument, "--")) {
            parse_options = false;
            continue;
        }
        if (isHelp(argument)) {
            if (group) |tag| return .{ .help = groupHelp(tag) };
            if (command.operation == .download) return .{ .help = help };
            return .{ .help = try std.fmt.allocPrint(allocator, "usage: allonsy {s}\n", .{command.usage}) };
        }
        if (std.mem.eql(u8, argument, "--version")) return .version;

        const option = splitOption(argument);
        const flag = flags.get(option.name) orelse return unknownOption(allocator, argument);
        if (!command.flags.accepts(flag)) return unknownOption(allocator, argument);
        if (!flag.requiresValue() and option.value != null) {
            return .{ .invalid = try std.fmt.allocPrint(allocator, "{s} does not accept a value", .{option.name}) };
        }
        var value = option.value orelse "";
        if (flag.requiresValue() and option.value == null) {
            index += 1;
            if (index == args.len or isOption(args[index])) return missingValue(allocator, option.name);
            value = args[index];
        }
        if (flag.requiresValue() and value.len == 0 and flag != .output_dir) return missingValue(allocator, option.name);

        switch (flag) {
            .output_dir => options.output_dir = value,
            .profile => profile = value,
            .format => options.format = value,
            .container => {
                const supported = [_][]const u8{ "mkv", "mp4", "webm", "mov", "avi", "flv" };
                for (supported) |container| {
                    if (std.mem.eql(u8, value, container)) break;
                } else return .{ .invalid = "--container requires mkv, mp4, webm, mov, avi, or flv" };
                options.container = value;
            },
            .audio => options.audio_format = value,
            .playlist => options.playlist = true,
            .playlist_items => options.playlist_items = value,
            .subtitles => options.subtitle_languages = value,
            .auto_subs => options.auto_subs = true,
            .thumbnail => options.thumbnail = true,
            .info_json => options.info_json = true,
            .section => try sections.append(allocator, if (value[0] == '*') value else try std.fmt.allocPrint(allocator, "*{s}", .{value})),
            .filename => options.filename = value,
            .cookies_file => options.cookies_file = value,
            .cookies_browser => options.cookies_browser = value,
            .header => try headers.append(allocator, value),
            .extractor_args => options.extractor_args = value,
            .postprocessor_args => options.postprocessor_args = value,
            .before_download => options.before_download = value,
            .after_download => options.after_download = value,
            .on_failure => options.on_failure = value,
            .match_host => match.host = value,
            .match_url => match.url = value,
            .rate_limit => options.rate_limit = value,
            .every => {
                const hours = parsePositiveInt(value) catch return .{ .invalid = "--every requires a positive number of hours" };
                every_hours = std.math.cast(u32, hours) orelse return .{ .invalid = "--every interval is too large" };
            },
        }
    }

    if (sections.items.len == 1) options.section = sections.items[0] else options.sections = sections.items;
    options.headers = headers.items;

    if (!command.arity.accepts(operands.items.len)) {
        if (group) |tag| {
            return .{ .invalid = try std.fmt.allocPrint(allocator, "expected: allonsy {s} {s}", .{ @tagName(tag), command.usage }) };
        }
        return .{ .invalid = try std.fmt.allocPrint(allocator, "expected: allonsy {s}", .{command.usage}) };
    }
    for (operands.items, 0..) |operand, index_of_operand| {
        if (index_of_operand == 1 and (command.operation == .library_tags or command.operation == .library_note)) continue;
        if (operand.len == 0) return .{ .invalid = "pass a nonempty value for each argument" };
    }
    return makeAction(allocator, command.operation, &operands, options, profile, match, every_hours) catch |err| switch (err) {
        error.InvalidNumber => .{ .invalid = "ID must be a positive integer" },
        error.OutOfMemory => return err,
    };
}

const ProfileMatch = struct { host: ?[]const u8 = null, url: ?[]const u8 = null };

fn makeAction(
    allocator: std.mem.Allocator,
    operation: Operation,
    operands: *std.ArrayList([]const u8),
    options: download.Options,
    profile: ?[]const u8,
    match: ProfileMatch,
    every_hours: u32,
) !Action {
    const args = operands.items;
    return switch (operation) {
        .download => .{ .download = .{ .sources = try operands.toOwnedSlice(allocator), .options = options, .profile = profile } },
        .formats => .{ .formats = args[0] },
        .playlist => .{ .playlist = args[0] },
        .doctor => .doctor,
        .queue_list => .{ .queue = .list },
        .queue_add => .{ .queue = .{ .add = .{ .sources = try operands.toOwnedSlice(allocator), .options = options, .profile = profile } } },
        .queue_run => .{ .queue = .{ .run = if (args.len == 0) null else try parsePositiveInt(args[0]) } },
        .queue_retry => .{ .queue = .{ .retry = try parsePositiveInt(args[0]) } },
        .queue_retry_failed => .{ .queue = .retry_failed },
        .queue_pause => .{ .queue = .{ .pause = try parsePositiveInt(args[0]) } },
        .queue_resume => .{ .queue = .{ .resume_job = try parsePositiveInt(args[0]) } },
        .queue_cancel => .{ .queue = .{ .cancel = try parsePositiveInt(args[0]) } },
        .queue_remove => .{ .queue = .{ .remove = try parsePositiveInt(args[0]) } },
        .queue_log => .{ .queue = .{ .log = try parsePositiveInt(args[0]) } },
        .library_list => .{ .library = .{ .list = if (args.len == 0) null else args[0] } },
        .library_export => .{ .library = .export_json },
        .library_metrics => .{ .library = .metrics },
        .library_metadata => .{ .library = .{ .metadata = try parsePositiveInt(args[0]) } },
        .library_search_subtitles => .{ .library = .{ .search_subtitles = args[0] } },
        .library_search_embedded_subtitles => .{ .library = .{ .search_embedded_subtitles = .{
            .query = args[0],
            .language = if (args.len >= 2) args[1] else "",
            .file_query = if (args.len == 3) args[2] else "",
        } } },
        .library_bookmarks => .{ .library = .{ .bookmarks = if (args.len == 0) null else args[0] } },
        .library_import => .{ .library = .{ .import_file = args[0] } },
        .library_favorite => .{ .library = .{ .favorite = .{
            .id = try parsePositiveInt(args[0]),
            .enabled = if (std.mem.eql(u8, args[1], "on")) true else if (std.mem.eql(u8, args[1], "off")) false else return .{ .invalid = "favorite expects on or off" },
        } } },
        .library_tags => .{ .library = .{ .details = .{ .id = try parsePositiveInt(args[0]), .tags = args[1] } } },
        .library_note => .{ .library = .{ .details = .{ .id = try parsePositiveInt(args[0]), .notes = args[1] } } },
        .library_open => .{ .library = .{ .open = try parsePositiveInt(args[0]) } },
        .library_reveal => .{ .library = .{ .reveal = try parsePositiveInt(args[0]) } },
        .library_forget => .{ .library = .{ .forget = try parsePositiveInt(args[0]) } },
        .library_convert => .{ .library = .{ .convert = .{ .id = try parsePositiveInt(args[0]), .output = args[1] } } },
        .profile_list => .{ .profile = .list },
        .profile_set => .{ .profile = .{ .set = .{ .name = args[0], .options = options, .match_host = match.host, .match_url = match.url } } },
        .profile_show => .{ .profile = .{ .show = args[0] } },
        .profile_remove => .{ .profile = .{ .remove = args[0] } },
        .subscription_list => .{ .subscription = .list },
        .subscription_add => .{ .subscription = .{ .add = .{
            .name = args[0],
            .url = args[1],
            .every_hours = every_hours,
            .profile = profile,
        } } },
        .subscription_run => .{ .subscription = .{ .run = if (args.len == 0) null else args[0] } },
        .subscription_reconcile => .{ .subscription = .{ .reconcile = args[0] } },
        .subscription_remove => .{ .subscription = .{ .remove = args[0] } },
        .subscription_active => .{ .subscription = .{ .active = .{
            .name = args[0],
            .enabled = if (std.mem.eql(u8, args[1], "on")) true else if (std.mem.eql(u8, args[1], "off")) false else return .{ .invalid = "active expects on or off" },
        } } },
        .backup_save => .{ .backup = .{ .save = args[0] } },
        .backup_save_portable => .{ .backup = .{ .save_portable = args[0] } },
        .backup_restore => .{ .backup = .{ .restore = args[0] } },
        .backup_restore_moved => .{ .backup = .{ .restore_moved = .{ .filename = args[0], .old_root = args[1], .new_root = args[2] } } },
    };
}

fn isOption(argument: []const u8) bool {
    return argument.len > 1 and argument[0] == '-';
}

fn isHelp(argument: []const u8) bool {
    return std.mem.eql(u8, argument, "-h") or std.mem.eql(u8, argument, "--help");
}

fn splitOption(argument: []const u8) struct { name: []const u8, value: ?[]const u8 } {
    if (std.mem.startsWith(u8, argument, "-o") and argument.len > 2) {
        const value = argument[2..];
        return .{ .name = "-o", .value = if (value[0] == '=') value[1..] else value };
    }
    if (std.mem.indexOfScalar(u8, argument, '=')) |equals| {
        return .{ .name = argument[0..equals], .value = argument[equals + 1 ..] };
    }
    return .{ .name = argument, .value = null };
}

fn parsePositiveInt(value: []const u8) error{InvalidNumber}!u64 {
    for (value) |character| {
        if (!std.ascii.isDigit(character)) return error.InvalidNumber;
    }
    const number = std.fmt.parseInt(u64, value, 10) catch return error.InvalidNumber;
    if (number == 0) return error.InvalidNumber;
    return number;
}

fn unknownOption(allocator: std.mem.Allocator, argument: []const u8) !Action {
    return .{ .invalid = try std.fmt.allocPrint(allocator, "unrecognized argument: {s}", .{argument}) };
}

fn missingValue(allocator: std.mem.Allocator, name: []const u8) !Action {
    return .{ .invalid = try std.fmt.allocPrint(allocator, "{s} requires a value", .{name}) };
}

test "help and version require no download arguments" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    try std.testing.expectEqualStrings(help, (try parse(allocator, &.{"-h"})).help);
    try std.testing.expectEqualStrings(help, (try parse(allocator, &.{"--help"})).help);
    try std.testing.expect((try parse(allocator, &.{"--version"})) == .version);
    const queue_help = (try parse(allocator, &.{ "queue", "add", "--help" })).help;
    try std.testing.expect(std.mem.indexOf(u8, queue_help, "run [ID]") != null);
    try std.testing.expect(std.mem.indexOf(u8, queue_help, "--output-dir") != null);
}

test "implicit download accepts interspersed and attached options" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const expected_sources: []const []const u8 = &.{ "A1234567890", "https://example.com/video" };

    const result = (try parse(allocator, &.{
        expected_sources[0], "--output-dir", "My Videos", expected_sources[1],
    })).download;
    try std.testing.expectEqualStrings("My Videos", result.options.output_dir.?);
    try std.testing.expectEqualDeep(expected_sources, result.sources);

    for ([_][]const u8{ "-oMy Videos", "-o=My Videos", "--output-dir=My Videos" }) |argument| {
        const attached = (try parse(allocator, &.{ argument, "A1234567890" })).download;
        try std.testing.expectEqualStrings("My Videos", attached.options.output_dir.?);
    }
    const cwd = (try parse(allocator, &.{ "--output-dir=", "A1234567890" })).download;
    try std.testing.expectEqualStrings("", cwd.options.output_dir.?);
}

test "download option terminator preserves leading dashes and command names" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const expected: []const []const u8 = &.{ "-ABCDEFGHIJ", "--version", "queue" };
    const result = (try parse(arena.allocator(), &.{ "--", expected[0], expected[1], expected[2] })).download;

    try std.testing.expectEqual(@as(?[]const u8, null), result.options.output_dir);
    try std.testing.expectEqualDeep(expected, result.sources);
}

test "explicit download accepts media settings and keeps profiles separate" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = (try parse(arena.allocator(), &.{
        "download",              "--profile",            "favorite",    "--format=251", "--container", "mkv",         "--audio=opus",
        "--playlist",            "--playlist-items=1,3", "--subtitles", "en,de",        "--auto-subs", "--thumbnail", "--info-json",
        "--section=00:20-00:40", "--rate-limit=2M",      "A1234567890",
    })).download;

    try std.testing.expectEqualStrings("favorite", result.profile.?);
    try std.testing.expectEqualStrings("251", result.options.format.?);
    try std.testing.expectEqualStrings("mkv", result.options.container.?);
    try std.testing.expectEqualStrings("opus", result.options.audio_format.?);
    try std.testing.expect(result.options.playlist);
    try std.testing.expectEqualStrings("1,3", result.options.playlist_items.?);
    try std.testing.expectEqualStrings("en,de", result.options.subtitle_languages.?);
    try std.testing.expect(result.options.auto_subs);
    try std.testing.expect(result.options.thumbnail);
    try std.testing.expect(result.options.info_json);
    try std.testing.expectEqualStrings("*00:20-00:40", result.options.section.?);
    try std.testing.expectEqualStrings("2M", result.options.rate_limit.?);

    const negative = (try parse(arena.allocator(), &.{ "--section=-00:40-inf", "--playlist-items=-1", "A1234567890" })).download;
    try std.testing.expectEqualStrings("*-00:40-inf", negative.options.section.?);
    try std.testing.expectEqualStrings("-1", negative.options.playlist_items.?);
}

test "command routing preserves typed names and IDs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    try std.testing.expect((try parse(allocator, &.{"doctor"})) == .doctor);
    try std.testing.expectEqualStrings("source", (try parse(allocator, &.{ "formats", "source" })).formats);
    try std.testing.expectEqualStrings("source", (try parse(allocator, &.{ "playlist", "source" })).playlist);
    try std.testing.expect((try parse(allocator, &.{"queue"})).queue == .list);
    try std.testing.expectEqual(@as(?u64, null), (try parse(allocator, &.{ "queue", "run" })).queue.run);
    try std.testing.expectEqual(@as(?u64, 42), (try parse(allocator, &.{ "queue", "run", "42" })).queue.run);
    try std.testing.expectEqualStrings("preset", (try parse(allocator, &.{ "queue", "add", "--profile=preset", "source" })).queue.add.profile.?);
    const conversion = (try parse(allocator, &.{ "library", "convert", "8", "output.mp4" })).library.convert;
    try std.testing.expectEqual(@as(u64, 8), conversion.id);
    try std.testing.expectEqualStrings("output.mp4", conversion.output);
    const profile = (try parse(allocator, &.{ "profile", "set", "preset", "--thumbnail" })).profile.set;
    try std.testing.expectEqualStrings("preset", profile.name);
    try std.testing.expect(profile.options.thumbnail);
    const subscription = (try parse(allocator, &.{ "subscription", "add", "name", "source", "--every=2", "--profile=preset" })).subscription.add;
    try std.testing.expectEqualStrings("name", subscription.name);
    try std.testing.expectEqualStrings("source", subscription.url);
    try std.testing.expectEqual(@as(u32, 2), subscription.every_hours);
    try std.testing.expectEqualStrings("preset", subscription.profile.?);
    const default = (try parse(allocator, &.{ "subscription", "add", "name", "source" })).subscription.add;
    try std.testing.expectEqual(@as(u32, 24), default.every_hours);
}

test "invalid arity and command-specific options return usage errors" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    for ([_][]const []const u8{
        &.{},
        &.{"-o"},
        &.{ "-o", "--", "A1234567890" },
        &.{"--unknown"},
        &.{ "--thumbnail=true", "source" },
        &.{ "formats", "one", "two" },
        &.{ "queue", "retry", "zero" },
        &.{ "queue", "run", "18446744073709551616" },
        &.{ "queue", "bogus" },
        &.{ "profile", "set", "" },
        &.{ "profile", "set", "one", "--profile=two" },
        &.{ "subscription", "add", "name", "" },
        &.{ "subscription", "add", "name", "source", "--every=0" },
        &.{ "subscription", "add", "name", "source", "--every=4294967296" },
    }) |args| {
        try std.testing.expect((try parse(allocator, args)) == .invalid);
    }
}
