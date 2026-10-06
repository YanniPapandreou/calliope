const std = @import("std");

const c = @cImport({
    @cInclude("tree_sitter/api.h");
});

extern fn tree_sitter_zig() ?*const c.TSLanguage;

pub const HighlightKind = enum {
    variable,
    number,
};

pub const Highlight = struct {
    start_byte: u32,
    end_byte: u32,
    kind: HighlightKind,
};

pub fn highlight(
    alloc: std.mem.Allocator,
    source: []const u8,
) ![]Highlight {
    const parser = c.ts_parser_new() orelse
        return error.ParserCreationFailed;
    defer c.ts_parser_delete(parser);

    if (!c.ts_parser_set_language(parser, tree_sitter_zig()))
        return error.LanguageAssignmentFailed;

    const tree = c.ts_parser_parse_string(
        parser,
        null,
        source.ptr,
        std.math.cast(u32, source.len) orelse return error.SourceTooLarge,
    ) orelse return error.ParseFailed;
    defer c.ts_tree_delete(tree);

    const query_source =
        \\(identifier) @variable
        \\(integer) @number
    ;

    var error_offset: u32 = 0;
    var query_error: c.TSQueryError = c.TSQueryErrorNone;

    const query = c.ts_query_new(
        tree_sitter_zig(),
        query_source.ptr,
        @intCast(query_source.len),
        &error_offset,
        &query_error,
    ) orelse return error.QueryCreationFailed;
    defer c.ts_query_delete(query);

    const cursor = c.ts_query_cursor_new() orelse
        return error.QueryCursorCreationFailed;
    defer c.ts_query_cursor_delete(cursor);

    c.ts_query_cursor_exec(cursor, query, c.ts_tree_root_node(tree));

    var highlights: std.ArrayList(Highlight) = .empty;
    errdefer highlights.deinit(alloc);

    var match: c.TSQueryMatch = undefined;
    var capture_index: u32 = 0;

    while (c.ts_query_cursor_next_capture(cursor, &match, &capture_index)) {
        const capture = match.captures[capture_index];

        var name_len: u32 = 0;
        const name_ptr = c.ts_query_capture_name_for_id(
            query,
            capture.index,
            &name_len,
        );
        const name = name_ptr[0..name_len];

        const kind: HighlightKind =
            if (std.mem.eql(u8, name, "variable"))
                .variable
            else if (std.mem.eql(u8, name, "number"))
                .number
            else
                return error.UnexpectedCapture;

        try highlights.append(alloc, .{
            .start_byte = c.ts_node_start_byte(capture.node),
            .end_byte = c.ts_node_end_byte(capture.node),
            .kind = kind,
        });
    }

    return highlights.toOwnedSlice(alloc);
}

test "highlight identifiers and integers" {
    const alloc = std.testing.allocator;
    const highlights = try highlight(alloc, "const x = 42;");
    defer alloc.free(highlights);

    const expected = [_]Highlight{
        .{ .start_byte = 6, .end_byte = 7, .kind = .variable },
        .{ .start_byte = 10, .end_byte = 12, .kind = .number },
    };

    try std.testing.expectEqualDeep(
        @as([]const Highlight, &expected),
        @as([]const Highlight, highlights),
    );
}
