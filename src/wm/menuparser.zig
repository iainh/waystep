//! The text menu file parser of WINGs (menuparser.c and
//! menuparser_macros.c): lines of `title [SHORTCUT key] COMMAND params`,
//! with C-like comments, line continuations, #include, #define with
//! arguments, #ifdef/#ifndef/#else/#endif and the predefined macros.
//!
//! The C code works in place on a fixed 1024-byte line buffer; this port
//! keeps that buffer and its NUL terminator so that macro expansion,
//! truncation and fgets line splitting behave the same.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const MAXLINE = 1024;
/// The largest menu file or menu command output read; more is refused,
/// so a runaway file or command cannot take all memory.
pub const max_file_size = 16 << 20;
const MAX_NESTED_INCLUDES = 16;
/// #include's allowed in one parse. The nesting limit alone lets a file
/// that includes itself twice open 2^18 files.
const MAX_INCLUDES = 256;
const MAX_NESTED_MACROS = 24;
const MAX_MACRO_ARG_COUNT = 32;
/// Macro expansions allowed in one menu line. A macro whose value names
/// itself expands again after every token, so without a limit its line
/// never ends.
const MAX_LINE_EXPANSIONS = 256;

pub const WarnFn = *const fn (msg: []const u8) void;

fn defaultWarn(msg: []const u8) void {
    std.log.warn("{s}", .{msg});
}

/// isnamechr.
pub fn isNameChr(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_';
}

fn isSpace(ch: u8) bool {
    return ch == ' ' or ch == '\t' or ch == '\n' or ch == '\r' or ch == 0x0b or ch == 0x0c;
}

const MacroFn = enum { base_file, include_level, current_file, current_line, hostname, user_name, user_id };

const Macro = struct {
    name: [64]u8 = @splat(0),
    function: ?MacroFn = null,
    /// -1: no parentheses; otherwise the number of arguments.
    arg_count: i32 = 0,
    value: [MAXLINE * 4]u8 = @splat(0),

    fn nameSlice(m: *const Macro) []const u8 {
        return std.mem.sliceTo(&m.name, 0);
    }
};

const CondEntry = struct { skip: bool = false, name: [8]u8 = @splat(0), line: i32 = 0 };

/// One title/command/parameter/shortcut line. The strings belong to the
/// parser's allocator.
pub const Line = struct {
    title: ?[]u8 = null,
    command: ?[]u8 = null,
    parameter: ?[]u8 = null,
    shortcut: ?[]u8 = null,

    pub fn deinit(l: Line, gpa: Allocator) void {
        inline for (.{ "title", "command", "parameter", "shortcut" }) |f| if (@field(l, f)) |s| gpa.free(s);
    }
};

pub const Parser = struct {
    gpa: Allocator,
    warn: WarnFn,
    include_file: ?*Parser = null,
    parent_file: ?*Parser = null,
    include_default_paths: []const u8,
    /// HOME for '~' in include paths.
    home: []const u8,
    file_name: []const u8,
    owns_name: bool = false,
    /// The file's contents, read through like fgets.
    data: []const u8,
    owns_data: bool = false,
    pos: usize = 0,
    line_number: i32 = 0,
    /// Macros expanded in the current line (MAX_LINE_EXPANSIONS).
    line_expansions: u32 = 0,
    /// #include's this parse has opened, counted on the top file.
    includes: u32 = 0,
    macros: std.ArrayList(*Macro) = .empty,
    cond_depth: usize = 0,
    cond: [32]CondEntry = @splat(.{}),
    rd: usize = 0,
    /// line_buffer, always NUL-terminated within MAXLINE bytes; one more
    /// byte so reads past the terminator stay in bounds.
    line: [MAXLINE + 1]u8 = @splat(0),

    /// WMenuParserCreate. `data` and `file_name` must outlive the parser.
    pub fn create(gpa: Allocator, file_name: []const u8, data: []const u8, include_default_paths: []const u8, home: []const u8, warn: ?WarnFn) !*Parser {
        const p = try createNew(gpa, file_name, data, include_default_paths, home, warn orelse defaultWarn);
        errdefer p.destroy();
        try p.registerPresetMacros();
        return p;
    }

    fn createNew(gpa: Allocator, file_name: []const u8, data: []const u8, paths: []const u8, home: []const u8, warn: WarnFn) !*Parser {
        const p = try gpa.create(Parser);
        p.* = .{ .gpa = gpa, .warn = warn, .include_default_paths = paths, .home = home, .file_name = file_name, .data = data };
        return p;
    }

    /// WMenuParserDelete.
    pub fn destroy(p: *Parser) void {
        if (p.include_file) |inc| inc.destroy();
        for (p.macros.items) |m| p.gpa.destroy(m);
        p.macros.deinit(p.gpa);
        if (p.owns_name) p.gpa.free(p.file_name);
        if (p.owns_data) p.gpa.free(p.data);
        p.gpa.destroy(p);
    }

    pub fn fileName(p: *const Parser) []const u8 {
        return p.file_name;
    }

    fn ch(p: *const Parser, i: usize) u8 {
        return if (i < p.line.len) p.line[i] else 0;
    }

    fn cur(p: *const Parser) u8 {
        return p.ch(p.rd);
    }

    /// fgets(line_buffer, MAXLINE, file): false at end of file.
    fn fgets(p: *Parser) bool {
        if (p.pos >= p.data.len) return false;
        var n: usize = 0;
        while (n < MAXLINE - 1 and p.pos < p.data.len) {
            const c = p.data[p.pos];
            p.line[n] = c;
            n += 1;
            p.pos += 1;
            if (c == '\n') break;
        }
        p.line[n] = 0;
        return true;
    }

    /// WMenuParserError.
    pub fn err(top: *Parser, comptime fmt: []const u8, args: anytype) void {
        var p = top;
        while (p.include_file) |inc| p = inc;
        var buf: [MAXLINE + 256]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, "WMenuParser: {s}:{d}: " ++ fmt, .{ p.file_name, p.line_number } ++ args) catch return;
        p.warn(msg);
        var parent = p.parent_file;
        while (parent) |par| : (parent = par.parent_file) {
            const m = std.fmt.bufPrint(&buf, "WMenuParser: {s}:{d}:    included from file \"{s}\" at line {d}", .{ p.file_name, p.line_number, par.file_name, par.line_number }) catch return;
            p.warn(m);
        }
    }

    /// WMenuParserGetLine: the next line, or null at the end of the file.
    pub fn getLine(top: *Parser) !?Line {
        const gpa = top.gpa;
        var result: Line = .{};
        errdefer result.deinit(gpa);
        var lineparam: [MAXLINE]u8 = undefined;
        var params: ?usize = null;
        const Mode = enum { title, command, parameters, shortcut };
        var mode: Mode = .title;

        filechange: while (true) {
            var cp = top;
            while (cp.include_file) |inc| cp = inc;

            nextline: while (true) {
                if (!cp.fgets()) {
                    if (cp.cond_depth > 0) {
                        for (0..cp.cond_depth) |i|
                            cp.err("missing #endif to match #{s} at line {d}", .{ std.mem.sliceTo(&cp.cond[i].name, 0), cp.cond[i].line });
                    }
                    const parent = cp.parent_file orelse return if (mode == .title) null else result;
                    parent.include_file = null;
                    cp.destroy();
                    continue :filechange;
                }
                cp.line_number += 1;
                cp.rd = 0;
                cp.line_expansions = 0;

                while (true) {
                    if (!cp.skipSpacesAndComments()) {
                        if (mode == .title) continue :nextline;
                        break;
                    }
                    if (mode == .title and cp.cur() == '#') {
                        cp.rd += 1;
                        try cp.getDirective();
                        continue :filechange;
                    }
                    if (cp.cond[0].skip) continue :nextline;

                    const token = try cp.isolateToken();
                    switch (mode) {
                        .title => {
                            result.title = token;
                            mode = .command;
                        },
                        .command => {
                            if (std.mem.eql(u8, token, "SHORTCUT")) {
                                mode = .shortcut;
                                gpa.free(token);
                            } else {
                                result.command = token;
                                mode = .parameters;
                            }
                        },
                        .shortcut => {
                            if (result.shortcut) |s| {
                                top.err("multiple SHORTCUT definition not valid", .{});
                                gpa.free(s);
                            }
                            result.shortcut = token;
                            mode = .command;
                        },
                        .parameters => {
                            defer gpa.free(token);
                            var w = params orelse 0;
                            if (params != null and w < lineparam.len - 1) {
                                lineparam[w] = ' ';
                                w += 1;
                            }
                            for (token) |c| {
                                if (w >= lineparam.len - 1) break;
                                lineparam[w] = c;
                                w += 1;
                            }
                            params = w;
                        },
                    }
                }
                break :filechange;
            }
        }
        if (params) |n| result.parameter = try gpa.dupe(u8, lineparam[0..n]);
        return result;
    }

    /// menu_parser_skip_spaces_and_comments: false at the end of the line.
    fn skipSpacesAndComments(p: *Parser) bool {
        while (true) {
            while (isSpace(p.cur())) p.rd += 1;
            const c0 = p.cur();
            if (c0 == 0) return false;
            if (c0 == '\\' and p.ch(p.rd + 1) == '\n' and p.ch(p.rd + 2) == 0) {
                if (!p.fgets()) {
                    p.err("premature end of file while expecting a new line after '\\'", .{});
                    return false;
                }
                p.line_number += 1;
                p.rd = 0;
            } else if (c0 == '/') {
                if (p.ch(p.rd + 1) == '/') return false;
                if (p.ch(p.rd + 1) == '*') {
                    const start_line = p.line_number;
                    p.rd += 2;
                    find: while (true) {
                        while (p.cur() != 0) : (p.rd += 1) {
                            if (p.cur() == '*' and p.ch(p.rd + 1) == '/') break :find;
                        }
                        if (!p.fgets()) {
                            p.err("reached end of file while searching '*/' for comment started at line {d}", .{start_line});
                            return false;
                        }
                        p.line_number += 1;
                        p.rd = 0;
                    }
                    p.rd += 2;
                    continue;
                }
                return true;
            } else return true;
        }
    }

    /// menu_parser_isolate_token.
    fn isolateToken(p: *Parser) ![]u8 {
        var buf: [MAXLINE + 1]u8 = undefined;
        var n: usize = 0;
        var limit: i32 = MAX_NESTED_MACROS;
        restart: while (true) {
            while (p.cur() != 0) {
                const c0 = p.cur();
                if (isSpace(c0)) break;
                if (c0 == '/' and (p.ch(p.rd + 1) == '*' or p.ch(p.rd + 1) == '/')) break;
                if (c0 == '\\') {
                    if (p.ch(p.rd + 1) == '\n') break;
                    // A backslash that fills the line buffer: drop it, or
                    // the next token would start on it again and never
                    // advance.
                    if (p.ch(p.rd + 1) == 0) {
                        p.rd += 1;
                        break;
                    }
                    p.rd += 1;
                    push(&buf, &n, p.cur());
                    p.rd += 1;
                } else if (c0 == '"') {
                    p.rd += 1;
                    var closed = false;
                    while (p.cur() != 0 and p.cur() != '\n') {
                        const c = p.cur();
                        p.rd += 1;
                        if (c == '\\') {
                            if (p.cur() == 0 or p.cur() == '\n') break;
                            push(&buf, &n, p.cur());
                            p.rd += 1;
                        } else if (c == '"') {
                            closed = true;
                            break;
                        } else {
                            push(&buf, &n, c);
                        }
                    }
                    if (!closed) p.err("missing closing double-quote before end-of-line", .{});
                } else if (c0 == '\'') {
                    push(&buf, &n, c0);
                    p.rd += 1;
                    var closed = false;
                    while (p.cur() != 0 and p.cur() != '\n') {
                        const c = p.cur();
                        p.rd += 1;
                        push(&buf, &n, c);
                        if (c == '\'') {
                            closed = true;
                            break;
                        }
                    }
                    if (!closed) p.err("missing closing simple-quote before end-of-line", .{});
                } else if (isNameChr(c0)) {
                    const found = if (p.line_expansions < MAX_LINE_EXPANSIONS) p.findMacro(p.line[p.rd..]) else null;
                    if (found) |macro| {
                        p.line_expansions += 1;
                        if (p.line_expansions == MAX_LINE_EXPANSIONS)
                            p.err("too many macro expansions in one line, leaving the rest unexpanded", .{});
                        try p.expandMacro(macro);
                        if (limit > 0) {
                            limit -= 1;
                            continue :restart;
                        }
                        p.err("too many nested macro expansions, breaking loop", .{});
                        while (isNameChr(p.cur())) p.rd += 1;
                        break;
                    } else {
                        while (isNameChr(p.cur())) {
                            push(&buf, &n, p.cur());
                            p.rd += 1;
                        }
                    }
                } else {
                    push(&buf, &n, c0);
                    p.rd += 1;
                }
            }
            break;
        }
        return p.gpa.dupe(u8, buf[0..n]);
    }

    /// Appends to a token, dropping what does not fit: a macro expanded
    /// in the middle of a token can make it longer than a line.
    fn push(buf: *[MAXLINE + 1]u8, n: *usize, c: u8) void {
        if (n.* == buf.len) return;
        buf[n.*] = c;
        n.* += 1;
    }

    /// The text from `start` up to the NUL, as C sees it.
    fn cstr(p: *const Parser, start: usize) []const u8 {
        return std.mem.sliceTo(p.line[start..], 0);
    }

    /// menu_parser_get_directive.
    fn getDirective(p: *Parser) !void {
        while (isSpace(p.cur())) p.rd += 1;
        const start = p.rd;
        while (p.cur() != 0) {
            if (isSpace(p.cur())) {
                p.line[p.rd] = 0;
                p.rd += 1;
                break;
            }
            p.rd += 1;
        }
        var cmd_buf: [MAXLINE]u8 = undefined;
        const command = cmd_buf[0..p.cstr(start).len];
        @memcpy(command, p.cstr(start));

        if (std.mem.eql(u8, command, "include")) {
            if (!(try p.includeFile())) return;
        } else if (std.mem.eql(u8, command, "define")) {
            try p.defineMacro();
        } else if (std.mem.eql(u8, command, "ifdef")) {
            p.conditionIfMacro(true);
        } else if (std.mem.eql(u8, command, "ifndef")) {
            p.conditionIfMacro(false);
        } else if (std.mem.eql(u8, command, "else")) {
            p.conditionElse();
        } else if (std.mem.eql(u8, command, "endif")) {
            p.conditionEnd();
        } else {
            p.err("unknown directive '#{s}'", .{command});
            return;
        }
        if (p.skipSpacesAndComments()) {
            const rest = p.cstr(p.rd);
            p.err("extra text after '#' command is ignored: \"{s}...\"", .{rest[0..@min(rest.len, 16)]});
        }
    }

    /// A menu or include must be a regular file. Open nonblocking so even
    /// a FIFO without a writer cannot stall the compositor before fstat.
    pub fn readFile(gpa: Allocator, path: []const u8) ?[]u8 {
        const c = @import("c");
        const z = gpa.dupeSentinel(u8, path, 0) catch return null;
        defer gpa.free(z);
        const fd = c.open(z.ptr, c.O_RDONLY | c.O_NONBLOCK | c.O_CLOEXEC);
        if (fd < 0) return null;
        defer _ = c.close(fd);
        var st: c.struct_stat = undefined;
        if (c.fstat(fd, &st) != 0 or st.st_mode & c.S_IFMT != c.S_IFREG) return null;
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        var chunk: [4096]u8 = undefined;
        while (true) {
            const n = c.read(fd, &chunk, chunk.len);
            if (n < 0 and c.__errno_location().* == c.EINTR) continue;
            if (n < 0) return null;
            if (n == 0) break;
            const got = chunk[0..@intCast(n)];
            if (out.items.len + got.len > max_file_size) return null;
            out.appendSlice(gpa, got) catch return null;
        }
        return out.toOwnedSlice(gpa) catch null;
    }

    /// menu_parser_include_file.
    fn includeFile(p: *Parser) !bool {
        if (!p.skipSpacesAndComments()) {
            p.err("no file name found for #include", .{});
            return false;
        }
        const open = p.cur();
        p.rd += 1;
        const eot: u8 = switch (open) {
            '<' => '>',
            '"' => '"',
            else => {
                p.err("file name must be enclosed in brackets or double-quotes for #define", .{});
                return false;
            },
        };
        const start = p.rd;
        while (p.cur() != 0 and p.cur() != eot) p.rd += 1;
        if (p.cur() != eot) {
            p.err("missing closing '{c}' in filename specification", .{eot});
            return false;
        }
        p.line[p.rd] = 0;
        p.rd += 1;
        if (p.cond[0].skip) return false;

        var count: usize = 0;
        var q = p;
        while (q.parent_file) |par| : (q = par) count += 1;
        if (count > MAX_NESTED_INCLUDES) {
            p.err("too many nested #include's", .{});
            return false;
        }
        const r = p.root();
        if (r.includes >= MAX_INCLUDES) {
            if (r.includes == MAX_INCLUDES) p.err("too many #include's, the rest are ignored", .{});
            r.includes = MAX_INCLUDES + 1;
            return false;
        }
        r.includes += 1;

        const req = p.cstr(start);
        const gpa = p.gpa;
        var data: ?[]u8 = null;
        if (req.len > 0 and req[0] == '/') {
            data = readFile(gpa, req);
        } else {
            // The directory of the current file first, then the defaults.
            var full: []const u8 = req;
            var tmp: ?[]u8 = null;
            defer if (tmp) |t| gpa.free(t);
            if (std.mem.lastIndexOfScalar(u8, p.file_name, '/')) |slash| {
                const len = @min(slash + 1, MAXLINE - 1);
                tmp = try std.mem.concat(gpa, u8, &.{ p.file_name[0..len], req });
                // Truncated as MAXLINE does; `tmp` keeps the whole
                // allocation for the free.
                full = tmp.?[0..@min(tmp.?.len, MAXLINE - 1)];
            }
            data = readFile(gpa, full);
            if (data == null) {
                var it = std.mem.splitScalar(u8, p.include_default_paths, ':');
                while (it.next()) |dir_| {
                    var dir = dir_;
                    var path: std.ArrayList(u8) = .empty;
                    defer path.deinit(gpa);
                    if (dir.len > 0 and dir[0] == '~') {
                        try path.appendSlice(gpa, p.home);
                        dir = dir[1..];
                    }
                    try path.appendSlice(gpa, dir);
                    try path.append(gpa, '/');
                    try path.appendSlice(gpa, req);
                    data = readFile(gpa, path.items);
                    if (data != null) break;
                }
            }
        }
        const contents = data orelse {
            p.err("could not find file \"{s}\" for #include", .{req});
            return false;
        };
        errdefer gpa.free(contents);
        const name = try gpa.dupe(u8, req);
        errdefer gpa.free(name);
        const inc = try createNew(gpa, name, contents, p.include_default_paths, p.home, p.warn);
        inc.owns_name = true;
        inc.owns_data = true;
        inc.parent_file = p;
        p.include_file = inc;
        return true;
    }

    fn root(p: *Parser) *Parser {
        var q = p;
        while (q.parent_file) |par| q = par;
        return q;
    }

    /// menu_parser_find_macro: the macro whose name `name` starts with,
    /// followed by a non-name character.
    fn findMacro(p: *Parser, name: []const u8) ?*Macro {
        const r = p.root();
        // Newest first, like the C list.
        var i = r.macros.items.len;
        while (i > 0) {
            i -= 1;
            const m = r.macros.items[i];
            const ref = m.nameSlice();
            if (name.len < ref.len or !std.mem.eql(u8, name[0..ref.len], ref)) continue;
            const next: u8 = if (name.len > ref.len) name[ref.len] else 0;
            if (isNameChr(next)) continue;
            return m;
        }
        return null;
    }

    fn conditionIfMacro(p: *Parser, check_exists: bool) void {
        const cmd_name: []const u8 = if (check_exists) "ifdef" else "ifndef";
        if (!p.skipSpacesAndComments()) {
            p.err("missing macro name argument to #{s}", .{cmd_name});
            return;
        }
        const name_start = p.rd;
        while (isNameChr(p.cur())) p.rd += 1;
        if (p.cond_depth >= p.cond.len) {
            p.err("too many nested #if sequences", .{});
            return;
        }
        var idx = p.cond_depth;
        while (idx > 0) : (idx -= 1) p.cond[idx] = p.cond[idx - 1];
        p.cond_depth += 1;
        if (p.cond[1].skip) {
            p.cond[0].skip = true;
        } else {
            const macro = p.findMacro(p.line[name_start..]);
            p.cond[0].skip = (check_exists and macro == null) or (!check_exists and macro != null);
        }
        p.cond[0].name = @splat(0);
        @memcpy(p.cond[0].name[0..cmd_name.len], cmd_name);
        p.cond[0].line = p.line_number;
    }

    fn conditionElse(p: *Parser) void {
        if (p.cond_depth == 0) {
            p.err("found #{s} but has no matching #if", .{"else"});
            return;
        }
        if (p.cond_depth > 1 and p.cond[1].skip) {
            p.cond[0].skip = true;
        } else p.cond[0].skip = !p.cond[0].skip;
    }

    fn conditionEnd(p: *Parser) void {
        if (p.cond_depth == 0) {
            p.err("found #{s} but has no matching #if", .{"endif"});
            return;
        }
        p.cond_depth -= 1;
        if (p.cond_depth > 0) {
            for (0..p.cond_depth) |i| p.cond[i] = p.cond[i + 1];
        } else p.cond[0].skip = false;
    }

    // ---- macros (menuparser_macros.c) ----

    /// menu_parser_define_macro.
    fn defineMacro(p: *Parser) !void {
        if (!p.skipSpacesAndComments()) {
            p.err("no macro name found for #define", .{});
            return;
        }
        const macro = try p.gpa.create(Macro);
        macro.* = .{};
        var keep = false;
        defer if (!keep) p.gpa.destroy(macro);
        var arg_names_buf: [MAXLINE]u8 = undefined;
        var arg_name: [MAX_MACRO_ARG_COUNT][]const u8 = undefined;

        var idx: usize = 0;
        while (isNameChr(p.cur())) : (p.rd += 1) {
            if (idx < macro.name.len - 1) {
                macro.name[idx] = p.cur();
                idx += 1;
            }
        }
        const name = macro.nameSlice();

        if (p.cur() == '(') {
            p.rd += 1;
            idx = 0;
            while (true) {
                if (!p.skipSpacesAndComments()) {
                    p.err("premature end of file while reading arg-list for macro \"{s}\"", .{name});
                    return;
                }
                if (p.cur() == ')') break;
                if (macro.arg_count >= MAX_MACRO_ARG_COUNT) {
                    p.err("too many parameters for macro \"{s}\" definition", .{name});
                    p.line[p.rd] = 0;
                    return;
                }
                if (isNameChr(p.cur())) {
                    const s = idx;
                    while (isNameChr(p.cur())) : (p.rd += 1) {
                        if (idx < arg_names_buf.len - 1) {
                            arg_names_buf[idx] = p.cur();
                            idx += 1;
                        }
                    }
                    arg_name[@intCast(macro.arg_count)] = arg_names_buf[s..idx];
                    macro.arg_count += 1;
                    if (idx < arg_names_buf.len - 1) idx += 1;
                } else {
                    p.err("invalid character '{c}' in arg-list for macro \"{s}\" while expecting parameter name", .{ p.cur(), name });
                    p.line[p.rd] = 0;
                    return;
                }
                if (!p.skipSpacesAndComments()) {
                    p.err("premature end of file while reading arg-list for macro \"{s}\"", .{name});
                    return;
                }
                if (p.cur() == ')') break;
                if (p.cur() != ',') {
                    p.err("invalid character '{c}' in arg-list for macro \"{s}\" while expecting ',' or ')'", .{ p.cur(), name });
                    p.line[p.rd] = 0;
                    return;
                }
                p.rd += 1;
            }
            p.rd += 1;
        } else macro.arg_count = -1;

        if (p.cond[0].skip) {
            p.line[p.rd] = 0;
            return;
        }
        _ = p.skipSpacesAndComments();
        if (!p.readMacroDef(macro, arg_name[0..@intCast(@max(macro.arg_count, 0))])) return;

        const r = p.root();
        if (r.findMacro(name) != null) {
            r.err("macro \"{s}\" already defined, ignoring redefinition", .{name});
            return;
        }
        try r.macros.append(p.gpa, macro);
        keep = true;
    }

    /// menu_parser_read_macro_def: the definition in the size-prefixed
    /// parts format of the C code.
    fn readMacroDef(p: *Parser, macro: *Macro, args: []const []const u8) bool {
        const cap = macro.value.len;
        var wr_size: usize = 0;
        var size_data: usize = 0;
        var wr: usize = 2;
        var size_max: usize = cap - wr - 3;
        outer: while (p.skipSpacesAndComments()) {
            if (isNameChr(p.cur())) {
                for (args, 0..) |a, i| {
                    const word = p.line[p.rd..];
                    if (word.len >= a.len and std.mem.eql(u8, word[0..a.len], a) and !isNameChr(p.ch(p.rd + a.len))) {
                        if (wr + 4 >= cap) {
                            p.err("more content than supported for the macro \"{s}\"", .{macro.nameSlice()});
                            return false;
                        }
                        macro.value[wr_size] = @truncate(size_data >> 8);
                        macro.value[wr_size + 1] = @truncate(size_data);
                        macro.value[wr] = @intCast(i);
                        wr += 1;
                        wr_size = wr;
                        wr += 2;
                        p.rd += a.len;
                        macro.value[wr] = ' ';
                        wr += 1;
                        size_data = 1;
                        size_max = cap - wr - 3;
                        continue :outer;
                    }
                }
                while (true) {
                    macro.value[wr] = p.cur();
                    wr += 1;
                    p.rd += 1;
                    size_data += 1;
                    if (size_data >= size_max) {
                        p.err("more content than supported for the macro \"{s}\"", .{macro.nameSlice()});
                        return false;
                    }
                    if (!isNameChr(p.cur())) break;
                }
                if (isSpace(p.cur())) {
                    macro.value[wr] = ' ';
                    wr += 1;
                    size_data += 1;
                    if (size_data >= size_max) {
                        p.err("more content than supported for the macro \"{s}\"", .{macro.nameSlice()});
                        return false;
                    }
                }
            } else {
                while (p.cur() != 0) {
                    const c0 = p.cur();
                    if (isNameChr(c0)) break;
                    if (c0 == '/' and (p.ch(p.rd + 1) == '*' or p.ch(p.rd + 1) == '/')) break;
                    if (c0 == '\\' and p.ch(p.rd + 1) == '\n' and p.ch(p.rd + 2) == 0) break;
                    macro.value[wr] = c0;
                    wr += 1;
                    p.rd += 1;
                    size_data += 1;
                    if (size_data >= size_max) {
                        p.err("more content than supported for the macro \"{s}\"", .{macro.nameSlice()});
                        return false;
                    }
                }
            }
        }
        macro.value[wr_size] = @truncate(size_data >> 8);
        macro.value[wr_size + 1] = @truncate(size_data);
        macro.value[wr] = 0xff;
        return true;
    }

    /// menu_parser_expand_macro: replaces the macro call at rd with its
    /// value in the line buffer and leaves rd on the expansion.
    fn expandMacro(p: *Parser, macro: *Macro) !void {
        var arg_values_buf: [MAXLINE]u8 = undefined;
        var arg_value: [MAX_MACRO_ARG_COUNT][]const u8 = @splat("");
        p.rd += macro.nameSlice().len;
        if (macro.arg_count >= 0) {
            _ = p.skipSpacesAndComments();
            if (!p.readMacroArgs(macro, &arg_value, &arg_values_buf)) return;
        }
        var save_buf: [MAXLINE + 1]u8 = undefined;
        const rest = p.cstr(p.rd);
        @memcpy(save_buf[0..rest.len], rest);
        const saved = save_buf[0..rest.len];

        // The expansion goes into line_buffer with space_left counting
        // down from MAXLINE - 1, as the C code does.
        var dst: usize = 0;
        p.rd = 0;
        var space_left: i32 = MAXLINE - 1;
        if (macro.function) |f| {
            p.runMacroFunction(macro, f);
            const v = std.mem.sliceTo(&macro.value, 0);
            for (v) |c| {
                space_left -= 1;
                if (space_left <= 0) break;
                p.line[dst] = c;
                dst += 1;
            }
        } else {
            var r: usize = 0;
            while (true) {
                var size: usize = (@as(usize, macro.value[r]) << 8) | macro.value[r + 1];
                r += 2;
                while (size > 0) : (size -= 1) {
                    p.line[dst] = macro.value[r];
                    r += 1;
                    space_left -= 1;
                    if (space_left > 0) dst += 1;
                }
                if (macro.value[r] == 0xff) break;
                const src = arg_value[macro.value[r]];
                r += 1;
                for (src) |c| {
                    p.line[dst] = c;
                    space_left -= 1;
                    if (space_left > 0) dst += 1;
                }
            }
        }
        var si: usize = 0;
        while (true) {
            space_left -= 1;
            if (space_left <= 0) break;
            const c: u8 = if (si < saved.len) saved[si] else 0;
            p.line[dst] = c;
            dst += 1;
            si += 1;
            if (c == 0) break;
        }
        p.line[dst] = 0;
        if (space_left <= 0) p.err("expansion for macro \"{s}\" too big, line truncated", .{macro.nameSlice()});
    }

    /// menu_parser_read_macro_args.
    fn readMacroArgs(p: *Parser, macro: *Macro, array: *[MAX_MACRO_ARG_COUNT][]const u8, buffer: *[MAXLINE]u8) bool {
        const name = macro.nameSlice();
        if (p.cur() != '(') {
            p.err("macro \"{s}\" needs parenthesis for arguments", .{name});
            return false;
        }
        p.rd += 1;
        var size: isize = MAXLINE - 1;
        var b: usize = 0;
        _ = p.skipSpacesAndComments();
        var arg: usize = 0;
        while (true) {
            const start = b;
            var paren: i32 = 0;
            while (p.cur() != 0) {
                if (p.cur() == '(') paren += 1;
                if (paren <= 0 and (p.cur() == ',' or p.cur() == ')')) break;
                if (p.cur() == '"' or p.cur() == '\'') {
                    const eot = p.cur();
                    p.rd += 1;
                    if (size > 0) {
                        buffer[b] = eot;
                        b += 1;
                    }
                    size -= 1;
                    var found = false;
                    while (p.cur() != 0) {
                        buffer[b] = p.cur();
                        p.rd += 1;
                        if (buffer[b] == eot) {
                            found = true;
                            break;
                        }
                        if (size > 0) b += 1;
                        size -= 1;
                    }
                    if (!found) {
                        p.err("missing closing quote or double-quote before end-of-line", .{});
                        return false;
                    }
                    continue;
                }
                if (isSpace(p.cur())) {
                    if (size > 0) {
                        buffer[b] = ' ';
                        b += 1;
                    }
                    size -= 1;
                    _ = p.skipSpacesAndComments();
                    continue;
                }
                buffer[b] = p.cur();
                p.rd += 1;
                if (size > 0) b += 1;
                size -= 1;
            }
            array[arg] = buffer[start..b];
            buffer[b] = 0;
            if (size > 0) b += 1;
            size -= 1;
            arg += 1;
            if (p.cur() == ',') {
                p.rd += 1;
                if (arg >= macro.arg_count) {
                    p.err("too many arguments for macro \"{s}\", expected only {d}", .{ name, macro.arg_count });
                    return false;
                }
                continue;
            }
            break;
        }
        if (p.cur() != ')') {
            p.err("premature end of line while searching for arguments to macro \"{s}\"", .{name});
            return false;
        }
        p.rd += 1;
        if (arg < macro.arg_count) {
            p.err("not enough arguments for macro \"{s}\", expected {d} but got only {d}", .{ name, macro.arg_count, arg });
            return false;
        }
        if (size < 0) p.err("too much data in parameter list of macro \"{s}\", truncated", .{name});
        return true;
    }

    /// WMenuParserRegisterSimpleMacro.
    pub fn registerSimpleMacro(p: *Parser, name: []const u8, value: []const u8) !void {
        const m = try p.gpa.create(Macro);
        m.* = .{ .arg_count = -1 };
        const n = @min(name.len, m.name.len - 1);
        @memcpy(m.name[0..n], name[0..n]);
        var len = value.len;
        if (len > m.value.len - 3) {
            p.warn("size of value for macro is too big, truncated");
            len = m.value.len - 3;
        }
        m.value[0] = @truncate(len >> 8);
        m.value[1] = @truncate(len);
        @memcpy(m.value[2..][0..len], value[0..len]);
        m.value[2 + len] = 0xff;
        try p.macros.append(p.gpa, m);
    }

    fn createMacro(p: *Parser, name: []const u8, f: MacroFn) !void {
        const m = try p.gpa.create(Macro);
        m.* = .{ .arg_count = -1, .function = f };
        @memcpy(m.name[0..name.len], name);
        try p.macros.append(p.gpa, m);
    }

    fn registerPresetMacros(p: *Parser) !void {
        try p.createMacro("__BASE_FILE__", .base_file);
        try p.createMacro("__INCLUDE_LEVEL__", .include_level);
        try p.createMacro("__FILE__", .current_file);
        try p.createMacro("__LINE__", .current_line);
        try p.createMacro("HOST", .hostname);
        try p.createMacro("UID", .user_id);
        try p.createMacro("USER", .user_name);
    }

    fn setValue(m: *Macro, text: []const u8) void {
        const n = @min(text.len, m.value.len - 1);
        @memcpy(m.value[0..n], text[0..n]);
        m.value[n] = 0;
    }

    fn quoted(m: *Macro, name: []const u8) void {
        var w: usize = 0;
        m.value[w] = '"';
        w += 1;
        for (name) |c| {
            if (w >= m.value.len - 2) break;
            m.value[w] = c;
            w += 1;
        }
        m.value[w] = '"';
        m.value[w + 1] = 0;
    }

    fn runMacroFunction(p: *Parser, m: *Macro, f: MacroFn) void {
        var buf: [64]u8 = undefined;
        switch (f) {
            .base_file => if (m.value[0] == 0) quoted(m, p.root().file_name),
            .include_level => {
                var level: usize = 0;
                var q = p;
                while (q.parent_file) |par| : (q = par) level += 1;
                setValue(m, std.fmt.bufPrint(&buf, "{d}", .{level}) catch "");
            },
            .current_file => quoted(m, p.file_name),
            .current_line => setValue(m, std.fmt.bufPrint(&buf, "{d}", .{p.line_number}) catch ""),
            .hostname => if (m.value[0] == 0) {
                if (std.c.getenv("HOSTNAME") orelse std.c.getenv("HOST")) |h| {
                    setValue(m, std.mem.span(h));
                } else {
                    var hb: [256]u8 = @splat(0);
                    if (std.c.gethostname(&hb, hb.len) != 0) {
                        p.err("could not determine {s}", .{"HOSTNAME"});
                        setValue(m, "???");
                    } else setValue(m, std.mem.sliceTo(&hb, 0));
                }
            },
            .user_name => if (m.value[0] == 0) {
                if (getlogin()) |u| {
                    setValue(m, std.mem.span(u));
                } else if (std.c.getpwuid(std.c.getuid())) |pw| {
                    if (pw.name) |n| setValue(m, std.mem.span(n)) else setValue(m, std.fmt.bufPrint(&buf, "{d}", .{std.c.getuid()}) catch "");
                } else {
                    p.err("could not determine {s}", .{"USER"});
                    setValue(m, std.fmt.bufPrint(&buf, "{d}", .{std.c.getuid()}) catch "");
                }
            },
            .user_id => if (m.value[0] == 0) setValue(m, std.fmt.bufPrint(&buf, "{d}", .{std.c.getuid()}) catch ""),
        }
    }
};

extern "c" fn getlogin() ?[*:0]u8;

const testing = std.testing;

fn noWarn(_: []const u8) void {}

fn expectLines(text: []const u8, expected: []const [4]?[]const u8) !void {
    const p = try Parser.create(testing.allocator, "/nonexistent/menu", text, "", "/nonexistent", noWarn);
    defer p.destroy();
    for (expected) |e| {
        const l = (try p.getLine()).?;
        defer l.deinit(testing.allocator);
        inline for (.{ "title", "command", "parameter", "shortcut" }, 0..) |f, i| {
            if (e[i]) |s| try testing.expectEqualStrings(s, @field(l, f).?) else try testing.expectEqual(@as(?[]u8, null), @field(l, f));
        }
    }
    try testing.expectEqual(@as(?Line, null), try p.getLine());
}

test "menu lines, quoting and comments" {
    try expectLines(
        \\// comment
        \\"My Menu" MENU
        \\  "X Term" SHORTCUT Mod1+x EXEC xterm -e 'a  b' /* c */ "q r"
        \\  Run\ it SHEXEC a \
        \\     b
        \\"My Menu" END
        \\
    , &.{
        .{ "My Menu", "MENU", null, null },
        .{ "X Term", "EXEC", "xterm -e 'a  b' q r", "Mod1+x" },
        .{ "Run it", "SHEXEC", "a b", null },
        .{ "My Menu", "END", null, null },
    });
}

test "a backslash at the end of a full line buffer ends the token" {
    // fgets splits the line after MAXLINE - 1 bytes, leaving the
    // backslash last in the buffer with nothing after it.
    const head = "T EXEC ";
    const ys: [MAXLINE - 2 - head.len]u8 = @splat('y');
    try expectLines(head ++ ys ++ "\\z\n", &.{
        .{ "T", "EXEC", &ys, null },
        .{ "z", null, null, null },
    });
}

test "a macro that names itself does not expand forever" {
    const p = try Parser.create(testing.allocator, "/nonexistent/menu", "#define A x A\nT EXEC A\nU EXEC y\n", "", "/nonexistent", noWarn);
    defer p.destroy();
    const l = (try p.getLine()).?;
    defer l.deinit(testing.allocator);
    try testing.expectEqualStrings("T", l.title.?);
    try testing.expect(std.mem.startsWith(u8, l.parameter.?, "x x x"));
    // The next line is read as usual.
    const next = (try p.getLine()).?;
    defer next.deinit(testing.allocator);
    try testing.expectEqualStrings("y", next.parameter.?);
    try testing.expectEqual(@as(?Line, null), try p.getLine());
}

test "a macro expanded inside a long token is truncated, not overrun" {
    const value: [900]u8 = @splat('x');
    const dashes: [600]u8 = @splat('-');
    const p = try Parser.create(testing.allocator, "/nonexistent/menu", "#define M " ++ value ++ "\nT EXEC " ++ dashes ++ "M\n", "", "/nonexistent", noWarn);
    defer p.destroy();
    const l = (try p.getLine()).?;
    defer l.deinit(testing.allocator);
    try testing.expect(std.mem.startsWith(u8, l.parameter.?, &dashes ++ "xxx"));
    try testing.expect(l.parameter.?.len <= MAXLINE + 1);
}

test "menu files and includes reject a FIFO without a writer" {
    const c = @import("c");
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(testing.io, &buf)];
    const path = try std.fmt.allocPrintSentinel(testing.allocator, "{s}/fifo", .{dir}, 0);
    defer testing.allocator.free(path);
    try testing.expect(c.mkfifo(path.ptr, 0o600) == 0);
    try testing.expectEqual(null, Parser.readFile(testing.allocator, path));
}

test "a file that includes itself twice opens a bounded number of files" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = dir_buf[0..try tmp.dir.realPath(io, &dir_buf)];
    const data = "T EXEC x\n#include \"self.menu\"\n#include \"self.menu\"\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "self.menu", .data = data });
    const name = try std.fs.path.join(testing.allocator, &.{ dir, "self.menu" });
    defer testing.allocator.free(name);

    const p = try Parser.create(testing.allocator, name, data, dir, dir, noWarn);
    defer p.destroy();
    // Each file gives one line; without a total limit the nesting limit
    // alone lets this open 2^18 - 1 files.
    var lines: usize = 0;
    while (try p.getLine()) |l| {
        l.deinit(testing.allocator);
        lines += 1;
    }
    try testing.expect(lines > MAX_NESTED_INCLUDES);
    try testing.expect(lines <= 1 + MAX_INCLUDES);
}

test "macros and conditionals" {
    try expectLines(
        \\#define DIR /usr/share
        \\#define TERM(prog, flag) xterm flag -e prog
        \\#ifdef DIR
        \\A EXEC TERM(top, -sb) DIR/x
        \\#else
        \\B EXEC nothing
        \\#endif
        \\#ifndef NOPE
        \\C EXEC "DIR" DIR
        \\#endif
        \\
    , &.{
        // A definition ending a line keeps the newline as a space, so
        // DIR/x is two words, as in WINGs.
        .{ "A", "EXEC", "xterm -sb -e top /usr/share /x", null },
        .{ "C", "EXEC", "DIR /usr/share", null },
    });
}
