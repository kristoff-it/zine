const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Writer = std.Io.Writer;
const builtin = @import("builtin");
const options = @import("options");
const supermd = @import("supermd");
const superhtml = @import("superhtml");
const ziggy = @import("ziggy");
const tracy = @import("tracy");
const root = @import("root.zig");
const fatal = @import("fatal.zig");
const context = @import("context.zig");
const Page = context.Page;
const Build = @import("Build.zig");
const StringTable = @import("StringTable.zig");
const String = StringTable.String;
const PathTable = @import("PathTable.zig");
const Path = PathTable.Path;
const PathName = PathTable.PathName;
const Variant = @import("Variant.zig");
const Template = @import("Template.zig");
const highlight = @import("highlight.zig");
const main = @import("main.zig");
const gpa = main.gpa;
const wuffs = @import("wuffs.zig");
const Channel = @import("channel.zig").Channel;

const log = std.log.scoped(.worker);

// singleton
var ch_buf: [64]Job = undefined;
var ch: Channel(Job) = .init(&ch_buf);
var wg: @import("hacks/WaitGroup.zig") = undefined;
var threads: []std.Thread = &.{};

pub var started = false;
pub threadlocal var cmark: supermd.Ast.CmarkParser = undefined;
pub const extensions: [*]supermd.c.cmark_llist = undefined;

pub const Job = union(enum) {
    template_parse: struct {
        template: *Template,
        build: *const Build,
        pn: PathName,
    },
    scan: struct {
        variant: *Variant,
        base_dir: Io.Dir,
        content_dir_path: []const u8,
        variant_id: u32,
        multilingual: ?Variant.MultilingualScanParams,
        output_path_prefix: []const u8,
    },
    section_activate: struct {
        cfg: *const root.Config,
        drafts: bool,
        variant: *const Variant,
        section: *Variant.Section,
        page: *Page,
    },
    page_parse: struct {
        cfg: *const root.Config,
        drafts: bool,
        progress: std.Progress.Node,
        variant: *const Variant,
        page: *Page,
    },
    page_analyze: struct {
        progress: std.Progress.Node,
        build: *const Build,
        variant_id: u32,
        page: *Page,
    },
    page_render: struct {
        progress: std.Progress.Node,
        build: *Build,
        sites: *const std.StringArrayHashMapUnmanaged(context.Site),
        page: *Page,
        kind: RenderJobKind,
    },

    variant_assets_install: struct {
        progress: std.Progress.Node,
        variant: *const Variant,
        install_dir: Io.Dir,
    },

    leave,
};

pub fn start(io: Io) void {
    assert(!started);
    started = true;

    wg = .{ .io = io };

    supermd.c.cmark_gfm_core_extensions_ensure_registered();

    if (builtin.single_threaded) {
        cmark = supermd.Ast.CmarkParser.default();
        return;
    }

    const thread_count = @max(1, std.Thread.getCpuCount() catch 1);
    threads = gpa.alloc(std.Thread, thread_count) catch fatal.oom();

    for (0..thread_count) |idx| {
        const _cmark = supermd.Ast.CmarkParser.default();
        threads[idx] = std.Thread.spawn(
            .{ .allocator = gpa },
            workerFn,
            .{ io, _cmark },
        ) catch |err| fatal.msg("error: unable to spawn thread pool: {s}\n", .{
            @errorName(err),
        });
    }
}

pub fn stopWaitAndDeinit(io: Io) void {
    if (builtin.mode != .debug) return;
    if (builtin.single_threaded) addJob(io, .leave);

    for (threads) |_| addJob(io, .leave);
    for (threads) |t| t.join();
    gpa.free(threads);
}

var single_threaded_arena_state = std.heap.ArenaAllocator.init(gpa);
const single_threaded_arena = single_threaded_arena_state.allocator();
pub fn addJob(io: Io, job: Job) void {
    if (builtin.single_threaded) {
        const continue_ = runOneJob(io, single_threaded_arena, job);
        _ = single_threaded_arena_state.reset(.retain_capacity);

        if (builtin.mode == .debug and !continue_) {
            single_threaded_arena_state.deinit();
        }
    } else {
        wg.start();
        ch.put(io, job) catch unreachable;
    }
}

pub fn wait() void {
    if (builtin.single_threaded) return;

    wg.wait();
    wg.reset();
}

fn workerFn(
    io: Io,
    _cmark: supermd.Ast.CmarkParser,
) void {
    cmark = _cmark;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    const arena = arena_state.allocator();
    while (runOneJob(io, arena, ch.get(io) catch return)) {
        _ = arena_state.reset(.retain_capacity);
        wg.finish();
    }
}

inline fn runOneJob(
    io: Io,
    arena: Allocator,
    job: Job,
) bool {
    switch (job) {
        .leave => {
            supermd.c.cmark_parser_free(cmark.parser);
            return false;
        },
        .template_parse => |tp| tp.template.parse(
            io,
            gpa,
            arena,
            tp.build,
            tp.pn,
        ),
        .scan => |s| s.variant.scanContentDir(
            io,
            gpa,
            arena,
            s.base_dir,
            s.content_dir_path,
            s.variant_id,
            s.multilingual,
            s.output_path_prefix,
        ),
        .section_activate => |ap| ap.section.activate(
            io,
            gpa,
            ap.cfg,
            ap.drafts,
            ap.variant,
            ap.page,
        ),
        .page_parse => |pp| pp.page.parse(
            io,
            gpa,
            cmark,
            pp.cfg,
            pp.drafts,
            pp.progress,
            pp.variant,
        ),
        .page_render => |pr| renderPage(
            io,
            arena,
            pr.progress,
            pr.build,
            pr.sites,
            pr.page,
            pr.kind,
        ),
        .page_analyze => |pa| analyzePage(
            io,
            arena,
            pa.progress,
            pa.build,
            pa.variant_id,
            pa.page,
        ),

        .variant_assets_install => |vai| vai.variant.installAssets(
            io,
            vai.progress,
            vai.install_dir,
        ),
    }
    return true;
}

fn analyzePage(
    io: Io,
    arena: Allocator,
    progress: std.Progress.Node,
    build: *const Build,
    variant_id: u32,
    page: *Page,
) void {
    const zone = tracy.trace(@src());
    defer zone.end();

    assert(page._parse.status == .parsed);
    if (builtin.mode == .debug) {
        const last = page._debug.stage.swap(.analyzed, .monotonic);
        assert(last == .parsed);
    }

    const v = &build.variants[variant_id];
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const page_path = std.fmt.bufPrint(&buf, "{f}", .{
        page._scan.file.fmt(
            &v.string_table,
            &v.path_table,
            v.content_dir_path,
            "",
        ),
    }) catch unreachable;

    const p = progress.start(page_path, 1);
    defer p.end();

    // We do not set all of analysis because it might contain a missing
    // layout error put there by the main thread.
    // page._analysis = .{};

    var arena_state = page._parse.arena.promote(gpa);
    defer page._parse.arena = arena_state.state;
    const page_arena = arena_state.allocator();

    analyzeFrontmatter(page_arena, page) catch fatal.oom();
    analyzeContent(io, page_arena, arena, build, variant_id, page) catch fatal.oom();
}

fn analyzeFrontmatter(page_arena: Allocator, p: *Page) error{OutOfMemory}!void {
    // We don't validate layout because it will be validated
    // later on by the main function where we will also check
    // if the file exists or not. Leaving this check here
    // would result in duplicated error reporting.
    // if (p.layout.len == 0) try errors.append(gpa, .layout);

    const errors = &p._analysis.frontmatter;
    if (p._scan.subsection_id == 0 and p.forbid_subsections) {
        try errors.append(gpa, .forbid_subsections);
    }

    for (p.aliases, 0..) |a, aidx| {
        const is_ascii = for (a) |c| {
            if (!std.ascii.isAscii(c)) break false;
        } else true;

        if (a.len == 0 or !is_ascii) try errors.append(page_arena, .{
            .alias = @intCast(aidx),
        });
    }

    for (p.alternatives, 0..) |alt, aidx| {
        const is_ascii = for (alt.output) |c| {
            if (!std.ascii.isAscii(c)) break false;
        } else true;

        if (alt.output.len == 0 or !is_ascii) try errors.append(page_arena, .{
            .alternative = .{
                .id = @intCast(aidx),
                .kind = .output,
            },
        });

        if (alt.name.len == 0) try errors.append(page_arena, .{
            .alternative = .{
                .id = @intCast(aidx),
                .kind = .name,
            },
        });
    }
}

fn analyzeContent(
    io: Io,
    page_arena: Allocator,
    scratch: Allocator,
    b: *const Build,
    variant_id: u32,
    page: *Page,
) error{OutOfMemory}!void {
    const ast = &page._parse.ast;
    const errors = &page._analysis.page;
    const variant = &b.variants[variant_id];
    const autosize = b.cfg.getImageAutosize();
    const index_smd: String = @fromBackingInt(@intCast(1));
    assert(variant.string_table.get("index.smd") == index_smd);
    const index_html: String = @fromBackingInt(@intCast(11));
    assert(variant.string_table.get("index.html") == index_html);

    var current: ?supermd.Node = ast.md.root.firstChild();
    outer: while (current) |n| : (current = n.next(ast.md.root)) {
        if (n.nodeType() == .CODE_BLOCK) blk: {
            const fence_info = n.fenceInfo() orelse break :blk;
            var fence_it = std.mem.tokenizeScalar(u8, fence_info, ' ');
            const lang = fence_it.next() orelse break :blk;

            if (!languageExists(lang)) {
                try errors.append(page_arena, .{
                    .node = n,
                    .kind = .{
                        .unknown_language = .{
                            .lang = lang,
                        },
                    },
                });
            }

            continue :outer;
        }

        const directive = n.getDirective() orelse continue;

        switch (directive.kind) {
            .section, .block, .heading, .text, .mathtex => {},
            .code => |code| {
                const path, const base_dir = switch (code.src.?) {
                    else => unreachable,
                    .page_asset => |pa| blk: {
                        assert(std.mem.indexOfScalar(u8, pa.ref, '\\') == null);
                        var buf: std.ArrayList(String) = .empty;

                        try buf.appendSlice(scratch, page._scan.url.slice(
                            &variant.path_table,
                        ));

                        var it = std.mem.tokenizeScalar(u8, pa.ref, '/');
                        while (it.next()) |component_bytes| {
                            const component = variant.string_table.get(
                                component_bytes,
                            ) orelse {
                                try errors.append(page_arena, .{
                                    .node = n,
                                    .kind = .{
                                        .missing_asset = .{
                                            .ref = pa.ref,
                                            .kind = .page,
                                        },
                                    },
                                });
                                continue :outer;
                            };
                            try buf.append(scratch, component);
                        }

                        const path_strings = buf.items[0 .. buf.items.len - 1];
                        const name = buf.items[buf.items.len - 1];
                        if (variant.path_table.get(path_strings)) |path| {
                            const pn: PathName = .{ .path = path, .name = name };
                            if (variant.urls.getPtr(pn)) |hint| {
                                switch (hint.kind) {
                                    .page_asset => {
                                        break :blk .{
                                            try std.fmt.allocPrint(scratch, "{f}", .{
                                                pn.fmt(
                                                    &variant.string_table,
                                                    &variant.path_table,
                                                    null,
                                                    "",
                                                ),
                                            }),
                                            variant.content_dir,
                                        };
                                    },
                                    else => {},
                                }
                            }
                        }

                        try errors.append(page_arena, .{
                            .node = n,
                            .kind = .{
                                .missing_asset = .{
                                    .ref = pa.ref,
                                    .kind = .page,
                                },
                            },
                        });
                        continue :outer;
                    },
                    .build_asset => |ba| blk: {
                        const asset = b.build_assets.get(ba.ref) orelse {
                            try errors.append(page_arena, .{
                                .node = n,
                                .kind = .{
                                    .missing_asset = .{
                                        .ref = ba.ref,
                                        .kind = .build,
                                    },
                                },
                            });
                            continue :outer;
                        };
                        break :blk .{ asset.input_path, Io.Dir.cwd() };
                    },
                    .site_asset => |*sa| blk: {
                        if (PathName.get(&b.st, &b.pt, sa.ref)) |pn| {
                            if (b.site_assets.contains(pn)) {
                                break :blk .{
                                    sa.ref,
                                    // dir is not relevant because the path is
                                    // absolute
                                    b.site_assets_dir,
                                };
                            }
                        }

                        try errors.append(page_arena, .{
                            .node = n,
                            .kind = .{
                                .missing_asset = .{
                                    .ref = sa.ref,
                                    .kind = .site,
                                },
                            },
                        });
                        continue :outer;
                    },
                };
                const src = base_dir.readFileAlloc(
                    io,
                    path,
                    page_arena,
                    .unlimited,
                ) catch |err| fatal.file(path, err);

                if (!languageExists(code.language)) {
                    try errors.append(page_arena, .{
                        .node = n,
                        .kind = .{
                            .unknown_language = .{
                                .lang = code.language.?,
                            },
                        },
                    });
                    continue :outer;
                }
                const snippet = if (code.lines) |lines| blk: {
                    var line_num: usize = 1;
                    var slice_start: usize = 0;

                    for (src, 0..) |byte, index| {
                        if (byte == '\n') {
                            line_num += 1;
                            if (line_num == lines.start) {
                                slice_start = index + 1;
                            }
                            if (line_num == lines.end + 1) {
                                break :blk src[slice_start .. index + 1];
                            }
                        }
                    }
                    break :blk src[slice_start..];
                } else src;

                directive.kind.code.src = .{ .url = snippet };
            },

            // Link, Image, Video, Audio directives
            inline else => |*val| {
                switch (val.src.?) {
                    .url => continue :outer,
                    .self_page => |*resolved_alt| {
                        // This value is only expected for Link directives.
                        if (@TypeOf(val.*) != supermd.context.Link) continue :outer;

                        if (val.alternative) |alt_name| {
                            for (page.alternatives) |alt| {
                                if (std.mem.eql(u8, alt.name, alt_name)) {
                                    resolved_alt.* = alt.output;
                                    break;
                                }
                            } else {
                                try errors.append(page_arena, .{
                                    .node = n,
                                    .kind = .{
                                        .unknown_alternative = .{
                                            .name = alt_name,
                                        },
                                    },
                                });
                                continue :outer;
                            }
                        }

                        if (val.ref) |ref| {
                            if (!val.ref_unsafe and !ast.ids.contains(ref) and ref.len > 0) {
                                try errors.append(page_arena, .{
                                    .node = n,
                                    .kind = .{
                                        .unknown_ref = .{
                                            .ref = ref,
                                        },
                                    },
                                });
                                continue :outer;
                            }
                        }
                    },

                    .page => |*p| {
                        // This value is only expected for Link directives.
                        if (@TypeOf(val.*) != supermd.context.Link) continue :outer;

                        const path: Path = switch (p.kind) {
                            .absolute => blk: {
                                log.debug("absolute page link '{s}'", .{p.ref});
                                if (variant.path_table.getPathNoName(
                                    &variant.string_table,
                                    &.{},
                                    p.ref,
                                )) |path| break :blk path;
                                log.debug("page link '{s}': path not found", .{p.ref});
                                if (builtin.mode == .debug) {
                                    var it = std.mem.tokenizeScalar(u8, p.ref, '/');
                                    while (it.next()) |c| {
                                        log.debug("'{s}' -> [{?d}]", .{
                                            c, variant.string_table.get(c),
                                        });
                                    }
                                }

                                try errors.append(page_arena, .{
                                    .node = n,
                                    .kind = .{
                                        .unknown_page = .{
                                            .ref = p.ref,
                                        },
                                    },
                                });
                                continue :outer;
                            },
                            .sibling => blk: {
                                // Sibling means that the path is rooted in
                                // the current's section path. All pages have
                                // a section except the root index page.
                                const section_id = page._scan.parent_section_id;
                                if (section_id == 0) {
                                    try errors.append(page_arena, .{
                                        .node = n,
                                        .kind = .no_parent_section,
                                    });
                                    continue :outer;
                                }

                                const section = variant.sections.items[section_id];
                                if (variant.path_table.getPathNoName(
                                    &variant.string_table,
                                    section.content_sub_path.slice(
                                        &variant.path_table,
                                    ),
                                    p.ref,
                                )) |path| break :blk path;

                                try errors.append(page_arena, .{
                                    .node = n,
                                    .kind = .{
                                        .unknown_page = .{
                                            .ref = p.ref,
                                        },
                                    },
                                });
                                continue :outer;
                            },
                            .sub => blk: {
                                // Subpage means that the final path is
                                // based on the current page's URL path.
                                // It also is only available on pages that
                                // are sections, which means that the page
                                // is guaranteed to be named `index.smd`.
                                if (page._scan.file.name != index_smd) {
                                    try errors.append(page_arena, .{
                                        .node = n,
                                        .kind = .not_a_section,
                                    });
                                    continue :outer;
                                }

                                var buf: std.ArrayList(String) = .empty;
                                try buf.appendSlice(scratch, page._scan.file.path.slice(
                                    &variant.path_table,
                                ));

                                if (variant.path_table.getPathNoName(
                                    &variant.string_table,
                                    buf.items,
                                    p.ref,
                                )) |path| break :blk path;

                                try errors.append(page_arena, .{
                                    .node = n,
                                    .kind = .{
                                        .unknown_page = .{
                                            .ref = p.ref,
                                        },
                                    },
                                });
                                continue :outer;
                            },
                        };

                        const pn: PathName = .{ .path = path, .name = index_html };
                        const hint = variant.urls.get(pn) orelse {
                            log.debug("absolute page link '{s}': hint not found", .{
                                p.ref,
                            });
                            try errors.append(page_arena, .{
                                .node = n,
                                .kind = .{
                                    .unknown_page = .{
                                        .ref = p.ref,
                                    },
                                },
                            });
                            continue :outer;
                        };

                        log.debug("absolute page link '{s}' hint: {any}", .{ p.ref, hint });
                        switch (hint.kind) {
                            .page_main => {},
                            else => {
                                log.debug("absolute page link '{s}' wrong kint kind: {any}", .{ p.ref, hint.kind });
                                try errors.append(page_arena, .{
                                    .node = n,
                                    .kind = .{
                                        .resource_kind_mismatch = .{
                                            .expected = .page_main,
                                            .got = hint.kind,
                                        },
                                    },
                                });
                                continue :outer;
                            },
                        }

                        const other_page = if (p.locale) |loc| {
                            _ = loc;
                            @panic("TODO");
                        } else variant.pages.items[hint.id];

                        p.resolved = .{
                            .page_id = hint.id,
                            .variant_id = other_page._scan.variant_id,
                            .path = @backingInt(path),
                        };

                        if (val.alternative) |alt_name| {
                            log.debug("absolute page link '{s}' has alternative: {s}", .{
                                p.ref,
                                alt_name,
                            });
                            for (other_page.alternatives) |alt| {
                                if (std.mem.eql(u8, alt.name, alt_name)) {
                                    p.resolved.alt = alt.output;
                                    break;
                                }
                            } else {
                                try errors.append(page_arena, .{
                                    .node = n,
                                    .kind = .{
                                        .unknown_alternative = .{
                                            .name = alt_name,
                                        },
                                    },
                                });
                                continue :outer;
                            }
                        }

                        if (val.ref) |ref| {
                            if (!val.ref_unsafe and !other_page._parse.ast.ids.contains(ref)) {
                                try errors.append(page_arena, .{
                                    .node = n,
                                    .kind = .{
                                        .unknown_ref = .{
                                            .ref = ref,
                                        },
                                    },
                                });
                                continue :outer;
                            }
                        }
                    },

                    .page_asset => |*pa| {
                        assert(std.mem.indexOfScalar(u8, pa.ref, '\\') == null);
                        var buf: std.ArrayList(String) = .empty;

                        try buf.appendSlice(
                            scratch,
                            page._scan.url.slice(&variant.path_table),
                        );

                        var it = std.mem.tokenizeScalar(u8, pa.ref, '/');
                        while (it.next()) |component_bytes| {
                            const component = variant.string_table.get(
                                component_bytes,
                            ) orelse {
                                try errors.append(page_arena, .{
                                    .node = n,
                                    .kind = .{
                                        .missing_asset = .{
                                            .ref = pa.ref,
                                            .kind = .site,
                                        },
                                    },
                                });
                                continue :outer;
                            };
                            try buf.append(scratch, component);
                        }

                        const path_strings = buf.items[0 .. buf.items.len - 1];
                        const name = buf.items[buf.items.len - 1];
                        if (variant.path_table.get(path_strings)) |path| {
                            const pn: PathName = .{ .path = path, .name = name };
                            if (variant.urls.getPtr(pn)) |hint| {
                                switch (hint.kind) {
                                    .page_asset => |*rc| {
                                        // TODO: when going from zero to one
                                        //       grab image size info if needed
                                        _ = rc.fetchAdd(1, .acq_rel);
                                        pa.resolved = .{
                                            .path = @backingInt(path),
                                            .name = @backingInt(name),
                                        };

                                        const bytes = try std.fmt.allocPrint(scratch, "{f}", .{
                                            pn.fmt(
                                                &variant.string_table,
                                                &variant.path_table,
                                                null,
                                                "/",
                                            ),
                                        });

                                        if (autosize and directive.kind == .image and directive.kind.image.size == null) {
                                            wuffs.setImageSize(
                                                io,
                                                scratch,
                                                directive,
                                                variant.content_dir,
                                                bytes,
                                            );
                                        }
                                        continue :outer;
                                    },
                                    else => {},
                                }
                            }
                        }

                        try errors.append(page_arena, .{
                            .node = n,
                            .kind = .{
                                .missing_asset = .{
                                    .ref = pa.ref,
                                    .kind = .page,
                                },
                            },
                        });
                        continue :outer;
                    },
                    .site_asset => |*sa| { //ref
                        assert(std.mem.indexOfScalar(u8, sa.ref, '\\') == null);

                        const dirname = std.fs.path.dirnamePosix(sa.ref) orelse "";
                        if (b.pt.getPathNoName(&b.st, &.{}, dirname)) |path| {
                            const basename = std.fs.path.basenamePosix(sa.ref);
                            if (b.st.get(basename)) |name| {
                                const pn: PathName = .{
                                    .path = path,
                                    .name = name,
                                };

                                if (b.site_assets.getPtr(pn)) |rc| {
                                    _ = rc.fetchAdd(1, .acq_rel);
                                    sa.resolved = .{
                                        .path = @backingInt(path),
                                        .name = @backingInt(name),
                                    };

                                    if (autosize and directive.kind == .image and directive.kind.image.size == null) {
                                        wuffs.setImageSize(
                                            io,
                                            scratch,
                                            directive,
                                            b.site_assets_dir,
                                            sa.ref,
                                        );
                                    }
                                    continue :outer;
                                }
                            }
                        }

                        try errors.append(page_arena, .{
                            .node = n,
                            .kind = .{
                                .missing_asset = .{
                                    .ref = sa.ref,
                                    .kind = .site,
                                },
                            },
                        });
                        continue :outer;
                    },
                    .build_asset => |*ba| {
                        const asset = b.build_assets.getPtr(ba.ref) orelse {
                            try errors.append(page_arena, .{
                                .node = n,
                                .kind = .{
                                    .missing_asset = .{
                                        .ref = ba.ref,
                                        .kind = .build,
                                    },
                                },
                            });
                            continue :outer;
                        };

                        if (autosize and directive.kind == .image and directive.kind.image.size == null) {
                            wuffs.setImageSize(
                                io,
                                scratch,
                                directive,
                                b.site_assets_dir,
                                asset.input_path,
                            );
                        }

                        _ = asset.rc.fetchAdd(1, .acq_rel);

                        const output_path = asset.install_path orelse {
                            try errors.append(page_arena, .{
                                .node = n,
                                .kind = .{
                                    .build_asset_missing_install_path = .{
                                        .ref = ba.ref,
                                    },
                                },
                            });
                            continue :outer;
                        };

                        ba.ref = output_path;
                    },
                }
            },
        }
    }
}

pub const RenderJobKind = union(enum) { main, alternative: u32 };
const SuperVM = superhtml.VM(context.Value);
fn renderPage(
    io: Io,
    arena: Allocator,
    progress: std.Progress.Node,
    build: *Build,
    sites: *const std.StringArrayHashMapUnmanaged(context.Site),
    page: *Page,
    kind: RenderJobKind,
) void {
    renderPageInner(io, arena, progress, build, sites, page, kind) catch |err| switch (err) {
        error.OutOfMemory => fatal.oom(),
    };
}

fn renderPageInner(
    io: Io,
    arena: Allocator,
    progress: std.Progress.Node,
    build: *Build,
    sites: *const std.StringArrayHashMapUnmanaged(context.Site),
    page: *Page,
    kind: RenderJobKind,
) !void {
    const zone = tracy.trace(@src());
    defer zone.end();

    const variant_id = page._scan.variant_id;
    const variant = &build.variants[variant_id];

    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const page_path = std.fmt.bufPrint(&buf, "{f}", .{
        page._scan.file.fmt(
            &variant.string_table,
            &variant.path_table,
            variant.content_dir_path,
            "",
        ),
    }) catch unreachable;

    tracy.messageCopy(page_path);

    const progress_name = switch (kind) {
        .main => page_path,
        .alternative => |idx| blk: {
            const alt_name = page.alternatives[idx].name;
            break :blk try std.fmt.allocPrint(arena, "{s} (alternative '{s}')", .{
                page_path,
                alt_name,
            });
        },
    };

    const p = progress.start(progress_name, 0);
    defer p.end();

    var ctx: context.Root = .{
        .site = &sites.entries.items(.value)[variant_id],
        .page = page,
        .i18n = variant.i18n,
        .build = undefined,
        ._meta = .{
            .io = io,
            .build = build,
            .sites = sites,
        },
    };

    ctx.build.generated = .initNow(io);
    ctx.build.development = build.mode == .memory;
    if (build.git) |g| {
        ctx.build._git = .{
            ._in_repo = true,

            .commit_hash = g.commit_hash,
            .commit_date = context.DateTime.init(.{ .unix = g.commit_date.unix }) catch .initNow(io),
            .commit_message = g.commit_message,
            .author_name = g.author_name,
            .author_email = g.author_email,
            ._tag = g._tag,
            ._branch = g._branch,
        };
    }

    const layout_path = switch (kind) {
        .main => page.layout,
        .alternative => |idx| page.alternatives[idx].layout,
    };

    const layout_pn = PathName.get(&build.st, &build.pt, layout_path).?;
    const layout = build.templates.get(layout_pn).?;
    assert(layout.layout);

    var out_aw: Writer.Allocating = .init(gpa);
    var err_aw: Writer.Allocating = .init(gpa);
    defer if (build.mode == .disk) err_aw.deinit();

    var super_vm = SuperVM.init(
        arena,
        &ctx,
        layout_path,
        build.cfg.getLayoutsDirPath(),
        layout.src,
        layout.html_ast,
        layout.ast,
        std.mem.endsWith(u8, layout_path, ".xml"),
        page_path,
        &out_aw.writer,
        &err_aw.writer,
    );

    while (true) super_vm.run() catch |err| switch (err) {
        error.Done => break,
        error.Fatal => {
            std.debug.print("{s}\n", .{err_aw.written()});
            build.any_rendering_error.store(true, .release);
            if (build.mode == .memory) {
                switch (kind) {
                    .main => page._render.errors = err_aw.written(),
                    .alternative => |aidx| page._render.alternatives[aidx].errors = err_aw.written(),
                }
            }
            return;
        },
        error.OutOfMemory => fatal.oom(),
        error.OutIO, error.ErrIO => fatal.msg("i/o error in superhtml", .{}),
        error.Quota => super_vm.setQuota(100),
        error.WantSnippet => @panic("TODO: looad snippet"),
        error.WantTemplate => {
            const template_subpath = super_vm.wantedTemplateName();
            const template_path = try root.join(
                arena,
                &.{
                    "templates",
                    template_subpath,
                },
                '/',
            );

            const template_pn = PathName.get(&build.st, &build.pt, template_path).?;
            const t = build.templates.get(template_pn).?;
            assert(!t.layout);

            super_vm.insertTemplate(
                // full template path
                try root.join(
                    arena,
                    &.{
                        build.cfg.getLayoutsDirPath(),
                        template_path,
                    },
                    '/',
                ),
                t.src,
                t.html_ast,
                t.ast,
                std.mem.endsWith(u8, template_subpath, ".xml"),
            );
        },
    };

    switch (build.mode) {
        .memory => switch (kind) {
            .main => {
                page._render.out = out_aw.written();
                page._render.errors = "";
            },
            .alternative => |aidx| {
                page._render.alternatives[aidx].out = out_aw.written();
                page._render.alternatives[aidx].errors = "";
            },
        },
        .disk => |disk| {
            defer out_aw.deinit();
            const out_raw = switch (kind) {
                .main => blk: {
                    // aliases
                    for (page.aliases) |a| {
                        const out_path = if (a[0] == '/') a[1..] else switch (build.cfg.site) {
                            .simple => try std.fmt.allocPrint(arena, "{f}{s}", .{
                                page._scan.url.fmt(
                                    &variant.string_table,
                                    &variant.path_table,
                                    null,
                                    true,
                                ),
                                a,
                            }),
                            .multilingual => try std.fmt.allocPrint(arena, "{f}{s}", .{
                                page._scan.url.fmt(
                                    &variant.string_table,
                                    &variant.path_table,
                                    variant.output_path_prefix,
                                    true,
                                ),
                                a,
                            }),
                        };

                        if (std.fs.path.dirnamePosix(out_path)) |path| {
                            disk.output_dir.createDirPath(
                                io,
                                path,
                            ) catch |err| fatal.dir(path, err);
                        }

                        const f = disk.output_dir.createFile(
                            io,
                            out_path,
                            .{},
                        ) catch |err| fatal.file(out_path, err);
                        defer f.close(io);
                        var file_writer = f.writerStreaming(io, &.{});
                        file_writer.interface.writeAll(out_aw.written()) catch |err| fatal.file(
                            out_path,
                            err,
                        );
                    }

                    // main
                    {
                        const out_dir_path = switch (build.cfg.site) {
                            .simple => try std.fmt.allocPrint(arena, "{f}", .{
                                page._scan.url.fmt(
                                    &variant.string_table,
                                    &variant.path_table,
                                    null,
                                    true,
                                ),
                            }),
                            .multilingual => try std.fmt.allocPrint(arena, "{f}", .{
                                page._scan.url.fmt(
                                    &variant.string_table,
                                    &variant.path_table,
                                    variant.output_path_prefix,
                                    true,
                                ),
                            }),
                        };

                        // note: do not close build.install_dir
                        var out_dir = if (out_dir_path.len == 0) disk.output_dir else disk.output_dir.createDirPathOpen(
                            io,
                            out_dir_path,
                            .{},
                        ) catch |err| fatal.dir(out_dir_path, err);
                        defer if (out_dir_path.len > 0) out_dir.close(io);

                        break :blk out_dir.createFile(
                            io,
                            "index.html",
                            .{},
                        ) catch |err| fatal.file("index.html", err);
                    }
                },

                .alternative => |idx| blk: {
                    const raw_path = page.alternatives[idx].output;
                    const out_path = if (raw_path[0] == '/') raw_path[1..] else switch (build.cfg.site) {
                        .simple => try std.fmt.allocPrint(arena, "{f}{s}", .{
                            page._scan.url.fmt(
                                &variant.string_table,
                                &variant.path_table,
                                null,
                                true,
                            ),
                            raw_path,
                        }),
                        .multilingual => try std.fmt.allocPrint(arena, "{f}{s}", .{
                            page._scan.url.fmt(
                                &variant.string_table,
                                &variant.path_table,
                                variant.output_path_prefix,
                                true,
                            ),
                            raw_path,
                        }),
                    };

                    if (std.fs.path.dirnamePosix(out_path)) |path| {
                        disk.output_dir.createDirPath(
                            io,
                            path,
                        ) catch |err| fatal.dir(path, err);
                    }

                    break :blk disk.output_dir.createFile(
                        io,
                        out_path,
                        .{},
                    ) catch |err| fatal.file(out_path, err);
                },
            };
            defer out_raw.close(io);

            var file_writer = out_raw.writer(io, &.{});
            file_writer.interface.writeAll(out_aw.written()) catch |err| fatal.file(
                page_path,
                err,
            );
        },
    }
}

// Null language evaluates to true for convenience.
pub fn languageExists(language: ?[]const u8) bool {
    if (!options.enable_treesitter) return true;

    const lang = language orelse return true;
    if (std.mem.eql(u8, lang, "=html")) return true;
    if (std.mem.eql(u8, lang, "=mathtex")) return true;
    if (std.mem.eql(u8, lang, "console")) return true;

    const syntax = @import("syntax");
    if (syntax.FileType.get_by_name_static(lang) == null) {
        var buf: [1024]u8 = undefined;
        const filename = std.fmt.bufPrint(
            &buf,
            "file.{s}",
            .{lang},
        ) catch "<lang name too long>";

        const guess = syntax.FileType.guess_static(filename, "") orelse return false;
        log.debug("guessed '{?s}' as '{s}'", .{ language, guess.name });
    }

    return true;
}
