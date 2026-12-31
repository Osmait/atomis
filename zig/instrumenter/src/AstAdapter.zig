const std = @import("std");
const Ast = std.zig.Ast;
const Zir = std.zig.Zir;

pub const Range = struct {
    start_line: usize,
    start_column: usize,
    end_line: usize,
    end_column: usize,
    start_byte: usize,
    end_byte: usize,
};

pub const Probe = struct {
    probe_id: [32]u8,
    /// As it is read: `type` for `@"type"`.
    name: []const u8,
    /// As it is written, a piece of the source.
    expression: []const u8,
    supported: bool,
    reason: ?[]const u8,
    range: Range,
    insertion_byte: ?usize,
    mode: enum { auto, manual },
};

pub const ParseDiagnostic = struct {
    message: []const u8,
    line: usize,
    column: usize,
};

pub const Result = struct {
    generated: ?[]u8,
    probes: []Probe,
    parse_diagnostics: []ParseDiagnostic,
};

const Position = struct { line: usize, column: usize };

/// What an identifier says: `@"a \"b\""` is `a "b"`.
fn readName(allocator: std.mem.Allocator, written: []const u8) ![]u8 {
    if (std.mem.startsWith(u8, written, "@\"")) {
        return std.zig.string_literal.parseAlloc(allocator, written[1..]) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.InvalidLiteral => allocator.dupe(u8, written),
        };
    }
    return allocator.dupe(u8, written);
}

/// Whether the compiler refuses the file for what it says alone: a variable
/// that never changes, a discard too many. In the copy `_ = &x` might change
/// `x`, and a probe is a use: with them it would compile, and run a program
/// that is not valid.
///
/// A name that nobody uses is no reason: `const x = 7;` is written here to see
/// the 7, and its probe is the use. Where nothing looks at the name, the
/// compiler still says it, about the copy.
///
/// The compiler asks with a function that calls itself for each expression
/// inside another, in a thread with a stack of 60 MiB. The frames here have
/// the checks of a safe build, so the stack is bigger; what is not touched
/// takes no memory. Without a thread the file is taken as good, as it was
/// before anybody asked.
const Refusal = struct {
    allocator: std.mem.Allocator,
    tree: Ast,
    refused: bool = false,

    const stack_size = 512 * 1024 * 1024;

    fn ask(allocator: std.mem.Allocator, tree: Ast) bool {
        var refusal: Refusal = .{ .allocator = allocator, .tree = tree };
        const thread = std.Thread.spawn(.{ .stack_size = stack_size }, run, .{&refusal}) catch return false;
        thread.join();
        return refusal.refused;
    }

    fn run(refusal: *Refusal) void {
        var zir = std.zig.AstGen.generate(refusal.allocator, refusal.tree) catch return;
        defer zir.deinit(refusal.allocator);
        if (!zir.hasCompileErrors()) return;
        const errors = zir.extraData(Zir.Inst.CompileErrors, zir.extra[@backingInt(Zir.ExtraIndex.compile_errors)]);
        var at = errors.end;
        for (0..errors.data.items_len) |_| {
            const item = zir.extraData(Zir.Inst.CompileErrors.Item, at);
            at = item.end;
            if (!isUnusedName(zir.nullTerminatedString(item.data.msg))) refusal.refused = true;
        }
    }

    fn isUnusedName(message: []const u8) bool {
        for ([_][]const u8{ "unused local constant", "unused local variable", "unused capture" }) |known| {
            if (std.mem.eql(u8, message, known)) return true;
        }
        return false;
    }
};

/// Byte offset of every line's start, so a position is a binary search and
/// a walk along one line rather than along the whole file.
fn lineStarts(allocator: std.mem.Allocator, source: []const u8) ![]const usize {
    var starts: std.ArrayList(usize) = .empty;
    try starts.append(allocator, 0);
    for (source, 0..) |byte, offset| if (byte == '\n') try starts.append(allocator, offset + 1);
    return starts.toOwnedSlice(allocator);
}

/// 1-based line, and column in code points, of a byte offset.
fn positionIn(source: []const u8, line_starts: []const usize, byte_offset: usize) Position {
    const offset = @min(byte_offset, source.len);
    const line = std.sort.upperBound(usize, line_starts, offset, struct {
        fn order(target: usize, start: usize) std.math.Order {
            return std.math.order(target, start);
        }
    }.order);
    var cursor = line_starts[line - 1];
    var column: usize = 1;
    while (cursor < offset) : (column += 1) {
        const width = std.unicode.utf8ByteSequenceLength(source[cursor]) catch 1;
        cursor += @min(width, source.len - cursor);
    }
    return .{ .line = line, .column = column };
}

fn isLogCallee(name: []const u8) bool {
    if (std.mem.eql(u8, name, "std.debug.print")) return true;
    inline for (.{ "std.log.debug", "std.log.info", "std.log.warn", "std.log.err" }) |candidate| {
        if (std.mem.eql(u8, name, candidate)) return true;
    }
    return false;
}

const ByteSpan = struct { first: usize, last: usize };

fn nodeByteSpan(tree: Ast, node: Ast.Node.Index) ByteSpan {
    const last_token = tree.lastToken(node);
    return .{
        .first = tree.tokenStart(tree.firstToken(node)),
        .last = tree.tokenStart(last_token) + tree.tokenSlice(last_token).len,
    };
}

const no_span = std.math.maxInt(u32);

/// A laminar family of token ranges (AST node spans: nested or disjoint),
/// indexed so "the innermost range around this node" is a walk up a short
/// parent chain instead of a scan of every node.
const Spans = struct {
    first: []Ast.TokenIndex,
    last: []Ast.TokenIndex,
    payload: []Ast.Node.Index,
    extra: []Ast.TokenIndex,
    parent: []u32,
    /// Per token, the innermost range containing it.
    innermost: []u32,

    const Entry = struct { first: Ast.TokenIndex, last: Ast.TokenIndex, payload: Ast.Node.Index, extra: Ast.TokenIndex = 0 };

    fn init(allocator: std.mem.Allocator, token_count: usize, entries: []Entry) !Spans {
        // Outer before inner when two start together, so the sweep pushes
        // the parent first.
        std.mem.sort(Entry, entries, {}, struct {
            fn lessThan(_: void, left: Entry, right: Entry) bool {
                return left.first < right.first or (left.first == right.first and left.last > right.last);
            }
        }.lessThan);
        const spans: Spans = .{
            .first = try allocator.alloc(Ast.TokenIndex, entries.len),
            .last = try allocator.alloc(Ast.TokenIndex, entries.len),
            .payload = try allocator.alloc(Ast.Node.Index, entries.len),
            .extra = try allocator.alloc(Ast.TokenIndex, entries.len),
            .parent = try allocator.alloc(u32, entries.len),
            .innermost = try allocator.alloc(u32, token_count),
        };
        var stack: std.ArrayList(u32) = .empty;
        defer stack.deinit(allocator);
        var next: u32 = 0;
        for (spans.innermost, 0..) |*innermost, token| {
            while (stack.items.len != 0 and spans.last[stack.items[stack.items.len - 1]] < token) _ = stack.pop();
            while (next < entries.len and entries[next].first == token) : (next += 1) {
                spans.first[next] = entries[next].first;
                spans.last[next] = entries[next].last;
                spans.payload[next] = entries[next].payload;
                spans.extra[next] = entries[next].extra;
                spans.parent[next] = if (stack.items.len != 0) stack.items[stack.items.len - 1] else no_span;
                try stack.append(allocator, next);
            }
            innermost.* = if (stack.items.len != 0) stack.items[stack.items.len - 1] else no_span;
        }
        return spans;
    }

    /// The innermost range containing `node`. Every range containing it
    /// contains its first token, so it is on that token's parent chain.
    fn around(spans: Spans, tree: Ast, node: Ast.Node.Index) ?u32 {
        const last = tree.lastToken(node);
        var at = spans.innermost[tree.firstToken(node)];
        while (at != no_span) : (at = spans.parent[at]) {
            if (spans.last[at] >= last) return at;
        }
        return null;
    }
};

/// What the passes below ask about each node, gathered in one walk over the
/// tree. The questions used to rescan every node per declaration,
/// assignment, print and discard: 14k lines took seconds per keystroke.
const Index = struct {
    tree: Ast,
    source: []const u8,
    line_starts: []const usize,
    root: []bool,
    block_statement: []bool,
    loop_body: []bool,
    comptime_blocks: Spans,
    functions: Spans,
    /// Only loops that name a variable (payload: the loop, extra: the
    /// variable's token): a marker in a loop without one reports the next
    /// loop out, as it always has.
    loops: Spans,
    allocators: AllocatorNames,

    fn init(allocator: std.mem.Allocator, tree: Ast, source: []const u8, line_starts: []const usize) !Index {
        const node_count = tree.nodes.len;

        const root = try allocator.alloc(bool, node_count);
        const block_statement = try allocator.alloc(bool, node_count);
        const loop_body = try allocator.alloc(bool, node_count);
        @memset(root, false);
        @memset(block_statement, false);
        @memset(loop_body, false);
        for (tree.rootDecls()) |decl| root[@intFromEnum(decl)] = true;

        const imports = try importNames(allocator, tree);
        var comptime_entries: std.ArrayList(Spans.Entry) = .empty;
        var function_entries: std.ArrayList(Spans.Entry) = .empty;
        var loop_entries: std.ArrayList(Spans.Entry) = .empty;
        var allocators: AllocatorNames = .empty;
        var block_buffer: [2]Ast.Node.Index = undefined;
        var proto_buffer: [1]Ast.Node.Index = undefined;
        var index: usize = 1;
        while (index < node_count) : (index += 1) {
            const node: Ast.Node.Index = @enumFromInt(index);
            if (tree.blockStatements(&block_buffer, node)) |statements| {
                for (statements) |statement| block_statement[@intFromEnum(statement)] = true;
            }
            if (tree.fullVarDecl(node)) |declaration| {
                const typed = if (declaration.ast.type_node.unwrap()) |annotation| namesAllocatorType(tree, annotation) else false;
                const bound = if (declaration.ast.init_node.unwrap()) |init_node| isAllocatorExpression(tree, &allocators, init_node) else false;
                if (typed or bound) try allocators.put(allocator, tree.tokenSlice(declaration.ast.mut_token + 1), {});
            } else if (tree.fullContainerField(node)) |field| {
                if (field.ast.type_expr.unwrap()) |annotation| {
                    if (!field.ast.tuple_like and namesAllocatorType(tree, annotation)) try allocators.put(allocator, tree.tokenSlice(field.ast.main_token), {});
                }
            } else if (tree.fullFnProto(&proto_buffer, node)) |proto| {
                var params = proto.iterate(&tree);
                while (params.next()) |param| {
                    const name = param.name_token orelse continue;
                    const annotation = param.type_expr orelse continue;
                    if (namesAllocatorType(tree, annotation)) try allocators.put(allocator, tree.tokenSlice(name), {});
                }
            }
            // Spans only for the nodes kept: `firstToken` walks down the
            // left side, so taking it for every node was quadratic in a
            // left-deep `x + x + …` (40k operands, ~800M steps).
            const kept: ?*std.ArrayList(Spans.Entry) = switch (tree.nodeTag(node)) {
                .@"comptime" => &comptime_entries,
                .fn_decl => &function_entries,
                else => null,
            };
            if (kept) |entries| {
                try entries.append(allocator, .{ .first = tree.firstToken(node), .last = tree.lastToken(node), .payload = node });
            }
            var body: Ast.Node.Index = undefined;
            var variable: ?Ast.TokenIndex = null;
            if (tree.fullFor(node)) |loop| {
                body = loop.ast.then_expr;
                variable = lastPayloadIdentifier(tree, loop.payload_token);
            } else if (tree.fullWhile(node)) |loop| {
                body = loop.ast.then_expr;
                variable = if (loop.payload_token) |payload|
                    lastPayloadIdentifier(tree, payload)
                else
                    (if (loop.ast.cont_expr.unwrap()) |continuation| leftmostVariable(tree, imports, continuation) else null) orelse
                        leftmostVariable(tree, imports, loop.ast.cond_expr);
            } else continue;
            loop_body[@intFromEnum(body)] = true;
            try loop_entries.append(allocator, .{
                .first = tree.firstToken(body),
                .last = tree.lastToken(body),
                .payload = node,
                .extra = variable orelse continue,
            });
        }
        return .{
            .tree = tree,
            .source = source,
            .line_starts = line_starts,
            .root = root,
            .block_statement = block_statement,
            .loop_body = loop_body,
            .comptime_blocks = try Spans.init(allocator, tree.tokens.len, comptime_entries.items),
            .functions = try Spans.init(allocator, tree.tokens.len, function_entries.items),
            .loops = try Spans.init(allocator, tree.tokens.len, loop_entries.items),
            .allocators = allocators,
        };
    }

    fn position(index: Index, byte_offset: usize) Position {
        return positionIn(index.source, index.line_starts, byte_offset);
    }

    fn isRoot(index: Index, node: Ast.Node.Index) bool {
        return index.root[@intFromEnum(node)];
    }

    fn isDirectBlockStatement(index: Index, node: Ast.Node.Index) bool {
        return index.block_statement[@intFromEnum(node)];
    }

    fn isDirectLoopBody(index: Index, node: Ast.Node.Index) bool {
        return index.loop_body[@intFromEnum(node)];
    }

    fn inComptime(index: Index, node: Ast.Node.Index) bool {
        return index.comptime_blocks.around(index.tree, node) != null;
    }

    /// The byte span of the innermost function body containing `node`, so a
    /// question about scope ("does a probe observe this variable HERE?")
    /// never reaches across functions that merely reuse a name.
    fn enclosingFunctionSpan(index: Index, node: Ast.Node.Index) ?ByteSpan {
        const at = index.functions.around(index.tree, node) orelse return null;
        return nodeByteSpan(index.tree, index.functions.payload[at]);
    }

    fn enclosingLoop(index: Index, node: Ast.Node.Index) ?LoopContext {
        const at = index.loops.around(index.tree, node) orelse return null;
        // A function of a container declared in the loop cannot use the
        // variable of the loop: "'i' not accessible from inner function".
        if (index.functions.around(index.tree, node)) |function| {
            if (index.functions.first[function] > index.loops.first[at]) return null;
        }
        const loop = index.loops.payload[at];
        const loop_pos = index.position(index.tree.tokenStart(index.tree.nodeMainToken(loop)));
        return .{
            .line = loop_pos.line,
            .column = loop_pos.column,
            .variable = index.tree.tokenSlice(index.loops.extra[at]),
            .variable_byte = index.tree.tokenStart(index.loops.extra[at]),
        };
    }
};

const LoopContext = struct {
    line: usize,
    column: usize,
    variable: []const u8,
    /// Where the loop names it.
    variable_byte: usize,
};

fn plainIdentifier(value: []const u8) bool {
    if (value.len == 0 or !(std.ascii.isAlphabetic(value[0]) or value[0] == '_')) return false;
    for (value[1..]) |byte| if (!(std.ascii.isAlphanumeric(byte) or byte == '_')) return false;
    return !std.mem.eql(u8, value, "_");
}

fn lastPayloadIdentifier(tree: Ast, first_token: Ast.TokenIndex) ?Ast.TokenIndex {
    var result: ?Ast.TokenIndex = null;
    var token = first_token;
    while (token < tree.tokens.len and tree.tokenTag(token) != .pipe) : (token += 1) {
        if (tree.tokenTag(token) == .identifier and plainIdentifier(tree.tokenSlice(token))) result = token;
    }
    return result;
}

/// Names the file's top-level `@import`s bind: `std` in a loop condition
/// is a namespace, not a value to show.
fn importNames(allocator: std.mem.Allocator, tree: Ast) ![]const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    for (tree.rootDecls()) |decl| {
        const declaration = tree.fullVarDecl(decl) orelse continue;
        const init_node = declaration.ast.init_node.unwrap() orelse continue;
        if (!isBuiltinCall(tree, init_node, "@import")) continue;
        try names.append(allocator, tree.tokenSlice(declaration.ast.mut_token + 1));
    }
    return names.toOwnedSlice(allocator);
}

fn isBuiltinCall(tree: Ast, node: Ast.Node.Index, name: []const u8) bool {
    return switch (tree.nodeTag(node)) {
        .builtin_call_two, .builtin_call_two_comma, .builtin_call, .builtin_call_comma => std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(node)), name),
        else => false,
    };
}

/// The variable a `while` is about: the leftmost operand, through unary
/// operators, parentheses, member access and indexing down to a plain name
/// (`list` in `list.items.len > 0`, `i` in `i += 1`). A call, a builtin, a
/// literal, a primitive or an imported namespace gives none: passing `std`
/// from `std.ascii.isDigit(s[i])` was a compile error. Same rule as the
/// other instrumenters.
fn leftmostVariable(tree: Ast, imports: []const []const u8, start: Ast.Node.Index) ?Ast.TokenIndex {
    var node = start;
    while (true) switch (tree.nodeTag(node)) {
        .grouped_expression, .field_access, .unwrap_optional => node = tree.nodeData(node).node_and_token[0],
        .bool_not, .negation, .bit_not, .negation_wrap, .address_of, .@"try", .deref => node = tree.nodeData(node).node,
        .slice_open, .slice, .slice_sentinel => node = tree.fullSlice(node).?.ast.sliced,
        .@"catch",
        .@"orelse",
        .array_access,
        .equal_equal,
        .bang_equal,
        .less_than,
        .greater_than,
        .less_or_equal,
        .greater_or_equal,
        .bool_and,
        .bool_or,
        .mul,
        .div,
        .mod,
        .mul_wrap,
        .mul_sat,
        .add,
        .sub,
        .add_wrap,
        .sub_wrap,
        .add_sat,
        .sub_sat,
        .shl,
        .shl_sat,
        .shr,
        .bit_and,
        .bit_xor,
        .bit_or,
        .assign,
        .assign_mul,
        .assign_div,
        .assign_mod,
        .assign_add,
        .assign_sub,
        .assign_shl,
        .assign_shl_sat,
        .assign_shr,
        .assign_bit_and,
        .assign_bit_xor,
        .assign_bit_or,
        .assign_mul_wrap,
        .assign_add_wrap,
        .assign_sub_wrap,
        .assign_mul_sat,
        .assign_add_sat,
        .assign_sub_sat,
        => node = tree.nodeData(node).node_and_node[0],
        .identifier => {
            const token = tree.nodeMainToken(node);
            const name = tree.tokenSlice(token);
            if (!plainIdentifier(name) or std.zig.primitives.isPrimitive(name)) return null;
            for (imports) |import| if (std.mem.eql(u8, name, import)) return null;
            return token;
        },
        else => return null,
    };
}

fn titleCase(name: []const u8) bool {
    return name.len != 0 and std.ascii.isUpper(name[0]);
}

/// A declaration whose value is a type, namespace or function: comptime
/// only, so there is nothing to show at runtime (and `const T =
/// @TypeOf(x);` used to be a compile error in the probe). Where syntax
/// cannot tell, Zig's naming convention does: a TitleCase name bound to a
/// TitleCase call or path (`const List = std.ArrayList(u8);`) is a type.
/// The name matters: `const status = c.GetStatus();` is a value from a C
/// API. The runtime skips whatever this misses, so where even the name
/// cannot tell (a TitleCase path, `Limits.Bytes`) the probe stays.
fn unsupportedInitializer(tree: Ast, declaration: Ast.full.VarDecl, init_node: Ast.Node.Index) bool {
    if (declaration.ast.type_node.unwrap()) |annotation| {
        // `const T: type = …`; any other annotation names a runtime type.
        return tree.nodeTag(annotation) == .identifier and
            std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(annotation)), "type");
    }
    const type_name = titleCase(tree.tokenSlice(declaration.ast.mut_token + 1));
    var call_buffer: [1]Ast.Node.Index = undefined;
    if (tree.fullCall(&call_buffer, init_node)) |call| {
        return type_name and titleCase(tree.tokenSlice(tree.lastToken(call.ast.fn_expr)));
    }
    return switch (tree.nodeTag(init_node)) {
        .fn_decl,
        .fn_proto,
        .fn_proto_multi,
        .fn_proto_one,
        .fn_proto_simple,
        .container_decl,
        .container_decl_trailing,
        .container_decl_two,
        .container_decl_two_trailing,
        .container_decl_arg,
        .container_decl_arg_trailing,
        .tagged_union,
        .tagged_union_trailing,
        .tagged_union_two,
        .tagged_union_two_trailing,
        .tagged_union_enum_tag,
        .tagged_union_enum_tag_trailing,
        .error_set_decl,
        .merge_error_sets,
        .error_union,
        .optional_type,
        .array_type,
        .array_type_sentinel,
        .ptr_type,
        .ptr_type_aligned,
        .ptr_type_sentinel,
        .ptr_type_bit_range,
        .anyframe_type,
        => true,
        .builtin_call_two, .builtin_call_two_comma, .builtin_call, .builtin_call_comma => {
            const builtin = tree.tokenSlice(tree.nodeMainToken(init_node))[1..];
            return titleCase(builtin) or std.mem.eql(u8, builtin, "import") or
                std.mem.eql(u8, builtin, "cImport") or std.mem.eql(u8, builtin, "typeInfo");
        },
        .identifier => {
            const name = tree.tokenSlice(tree.nodeMainToken(init_node));
            if (std.zig.primitives.isPrimitive(name)) {
                // `u8`, `type`, `anyerror`… but not the value primitives;
                // `undefined` has a reason of its own.
                inline for (.{ "true", "false", "null", "undefined" }) |value| {
                    if (std.mem.eql(u8, name, value)) return false;
                }
                return true;
            }
            return type_name and titleCase(name);
        },
        // `const Bytes = Limits.Bytes;` is as often a value (a `usize`
        // constant) as a type: kept, and the runtime skips it at comptime
        // when it turns out to be a type, namespace or function.
        else => false,
    };
}

fn isUndefined(tree: Ast, start: Ast.Node.Index) bool {
    var node = start;
    // `name = (undefined);` is the same undefined.
    while (tree.nodeTag(node) == .grouped_expression) node = tree.nodeData(node).node_and_token[0];
    return tree.nodeTag(node) == .identifier and std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(node)), "undefined");
}

/// The names the file allocates with: parameters, fields and declarations
/// typed `Allocator`, and declarations bound to an allocator
/// (`const arena = state.allocator();`). File-wide, not per scope: enough
/// to tell `mem.create(Node)` from `Counter.create()`.
const AllocatorNames = std.StringHashMapUnmanaged(void);

fn namesAllocatorType(tree: Ast, type_node: Ast.Node.Index) bool {
    return std.mem.eql(u8, tree.tokenSlice(tree.lastToken(type_node)), "Allocator");
}

fn allocatorName(name: []const u8) bool {
    return std.ascii.findIgnoreCase(name, "allocator") != null or std.mem.eql(u8, name, "alloc") or
        std.mem.eql(u8, name, "gpa");
}

/// `allocator`, `self.gpa`, `std.heap.page_allocator`, `arena.allocator()`,
/// or a name the file declares as an allocator.
fn isAllocatorExpression(tree: Ast, names: *const AllocatorNames, start: Ast.Node.Index) bool {
    var node = start;
    while (tree.nodeTag(node) == .grouped_expression) node = tree.nodeData(node).node_and_token[0];
    var call_buffer: [1]Ast.Node.Index = undefined;
    if (tree.fullCall(&call_buffer, node)) |call| {
        return tree.nodeTag(call.ast.fn_expr) == .field_access and
            std.mem.eql(u8, tree.tokenSlice(tree.lastToken(call.ast.fn_expr)), "allocator");
    }
    const name = switch (tree.nodeTag(node)) {
        .identifier => tree.tokenSlice(tree.nodeMainToken(node)),
        .field_access => tree.tokenSlice(tree.lastToken(node)),
        else => return false,
    };
    return allocatorName(name) or names.contains(name);
}

/// `u8`, `[]const u8`, `?*Node`, `Node`, `std.ArrayList(u8)`, `@This()`:
/// what `alloc` and `create` take first, and a constructor's argument
/// rarely is.
fn isTypeExpression(tree: Ast, node: Ast.Node.Index) bool {
    var call_buffer: [1]Ast.Node.Index = undefined;
    if (tree.fullCall(&call_buffer, node)) |call| return titleCase(tree.tokenSlice(tree.lastToken(call.ast.fn_expr)));
    return switch (tree.nodeTag(node)) {
        .optional_type,
        .array_type,
        .array_type_sentinel,
        .ptr_type,
        .ptr_type_aligned,
        .ptr_type_sentinel,
        .ptr_type_bit_range,
        .error_union,
        .container_decl,
        .container_decl_trailing,
        .container_decl_two,
        .container_decl_two_trailing,
        .container_decl_arg,
        .container_decl_arg_trailing,
        .tagged_union,
        .tagged_union_trailing,
        .tagged_union_two,
        .tagged_union_two_trailing,
        .tagged_union_enum_tag,
        .tagged_union_enum_tag_trailing,
        => true,
        .builtin_call_two, .builtin_call_two_comma, .builtin_call, .builtin_call_comma => titleCase(tree.tokenSlice(tree.nodeMainToken(node))[1..]),
        .field_access => titleCase(tree.tokenSlice(tree.lastToken(node))),
        .identifier => {
            const name = tree.tokenSlice(tree.nodeMainToken(node));
            if (!std.zig.primitives.isPrimitive(name)) return titleCase(name);
            inline for (.{ "true", "false", "null", "undefined" }) |value| {
                if (std.mem.eql(u8, name, value)) return false;
            }
            return true;
        },
        else => false,
    };
}

/// `allocator.alloc(T, n)` and its kin hand back memory with nothing in it
/// yet. Rendering it right after the declaration reads that memory — and in
/// a slice of slices (`[][]const u8`) the "strings" are garbage pointers the
/// preview follows: a valid program died of a segfault it never caused.
/// The method name alone is not enough: `count = Counter.create();` is a
/// value like any other. It takes an allocator receiver, a type where
/// `alloc`/`create` take one (`create(Node)`), or, for an `ArrayList`'s
/// `addOne`/`addMany…`, an allocator argument (`list.addOne(gpa)`).
fn allocatesUninitialized(tree: Ast, names: *const AllocatorNames, init_node: Ast.Node.Index) bool {
    var node = init_node;
    while (true) switch (tree.nodeTag(node)) {
        .@"try" => node = tree.nodeData(node).node,
        .@"catch" => node = tree.nodeData(node).node_and_node[0],
        .grouped_expression => node = tree.nodeData(node).node_and_token[0],
        else => break,
    };
    var call_buffer: [1]Ast.Node.Index = undefined;
    const call = tree.fullCall(&call_buffer, node) orelse return false;
    if (tree.nodeTag(call.ast.fn_expr) != .field_access) return false;
    const callee = tree.tokenSlice(tree.lastToken(call.ast.fn_expr));
    const receiver = tree.nodeData(call.ast.fn_expr).node_and_token[0];
    const takes_type = [_][]const u8{ "alloc", "allocSentinel", "alignedAlloc", "allocWithOptions", "create", "allocAdvanced" };
    for (takes_type) |name| if (std.mem.eql(u8, callee, name)) {
        return isAllocatorExpression(tree, names, receiver) or
            (call.ast.params.len != 0 and isTypeExpression(tree, call.ast.params[0]));
    };
    // `Allocator.realloc(old, n)`: whatever the receiver is (a call that
    // returns an allocator included), two arguments is its shape, and the
    // grown tail is undefined. A missed probe is the safe side.
    if (std.mem.eql(u8, callee, "realloc"))
        return isAllocatorExpression(tree, names, receiver) or call.ast.params.len == 2;
    // A list's new slots are undefined until written, managed list (no
    // allocator argument) or unmanaged alike.
    const list_slots = [_][]const u8{ "addOne", "addManyAsSlice", "addManyAsArray", "addManyAt" };
    for (list_slots) |name| if (std.mem.eql(u8, callee, name)) return true;
    return false;
}

fn probeId(uri: []const u8, start: usize, end: usize, name: []const u8) [32]u8 {
    var hash: [32]u8 = undefined;
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update("atomis-probe-v1\x00");
    hasher.update(uri);
    var numbers: [16]u8 = undefined;
    std.mem.writeInt(u64, numbers[0..8], start, .little);
    std.mem.writeInt(u64, numbers[8..16], end, .little);
    hasher.update(&numbers);
    hasher.update(name);
    hasher.final(&hash);
    var short: [32]u8 = undefined;
    _ = std.fmt.bufPrint(&short, "{x}", .{hash[0..16]}) catch unreachable;
    return short;
}

fn selected(id: *const [32]u8, manual_ids: []const []const u8) bool {
    for (manual_ids) |manual| if (std.mem.eql(u8, id, manual)) return true;
    return false;
}

/// Put at the top of `main`: past its first hits a probe keeps only its
/// latest value, and this sends what is still waiting when main returns.
const flush_call = "runzig_runtime.zig\").flush();";

/// The runtime as a file beside it imports it.
const sibling_runtime = "runzig_runtime.zig";

pub fn instrument(
    allocator: std.mem.Allocator,
    source: [:0]const u8,
    uri: []const u8,
    auto_inspect: bool,
    manual_ids: []const []const u8,
    file_id: u32,
) !Result {
    return instrumentWith(allocator, source, uri, auto_inspect, manual_ids, file_id, sibling_runtime);
}

/// `runtime_import` is the runtime's path from the folder the generated file
/// is written to: Zig resolves an import from the file that has it, and the
/// runtime is only at the top of the generated copy, so `utils/math.zig`
/// has to import `../runzig_runtime.zig`.
pub fn instrumentWith(
    allocator: std.mem.Allocator,
    source: [:0]const u8,
    uri: []const u8,
    auto_inspect: bool,
    manual_ids: []const []const u8,
    file_id: u32,
    runtime_import: []const u8,
) !Result {
    // Whatever the folder: the end of the import is the same in all.
    if (std.mem.indexOf(u8, source, "runzig_runtime.zig\").probe(") != null or
        std.mem.indexOf(u8, source, "runzig_runtime.zig\").logSource(") != null or
        std.mem.indexOf(u8, source, "runzig_runtime.zig\").logSourceLoop(") != null or
        std.mem.indexOf(u8, source, flush_call) != null)
    {
        return .{
            .generated = try allocator.dupe(u8, source[0..source.len]),
            .probes = try allocator.alloc(Probe, 0),
            .parse_diagnostics = try allocator.alloc(ParseDiagnostic, 0),
        };
    }
    var tree = try Ast.parse(allocator, source, .{ .mode = .zig });
    defer tree.deinit(allocator);
    // The index and its tables live only for this call.
    var scratch_arena = std.heap.ArenaAllocator.init(allocator);
    defer scratch_arena.deinit();
    const scratch = scratch_arena.allocator();
    const line_starts = try lineStarts(scratch, source);

    if (tree.errors.len != 0) {
        var diagnostics: std.ArrayList(ParseDiagnostic) = .empty;
        for (tree.errors) |parse_error| {
            var buffer: [512]u8 = undefined;
            var writer: std.Io.Writer = .fixed(&buffer);
            tree.renderError(parse_error, &writer) catch {};
            var byte_offset = tree.tokenStart(parse_error.token);
            if (parse_error.token_is_prev) byte_offset += @intCast(tree.tokenSlice(parse_error.token).len);
            const location = positionIn(source, line_starts, byte_offset);
            try diagnostics.append(allocator, .{
                .message = try allocator.dupe(u8, writer.buffered()),
                .line = location.line,
                .column = location.column,
            });
        }
        return .{ .generated = null, .probes = &.{}, .parse_diagnostics = try diagnostics.toOwnedSlice(allocator) };
    }

    const index = try Index.init(scratch, tree, source, line_starts);
    var probes: std.ArrayList(Probe) = .empty;
    var node_index: usize = 1;
    while (node_index < tree.nodes.len) : (node_index += 1) {
        const node: Ast.Node.Index = @enumFromInt(node_index);
        const declaration = tree.fullVarDecl(node) orelse continue;
        const name_token = declaration.ast.mut_token + 1;
        const name = tree.tokenSlice(name_token);
        const first_byte = tree.tokenStart(declaration.firstToken());
        var last_token = tree.lastToken(node);
        if (tree.tokenTag(last_token + 1) == .semicolon) last_token += 1;
        const end_byte = tree.tokenStart(last_token) + tree.tokenSlice(last_token).len;
        const start_pos = index.position(first_byte);
        const end_pos = index.position(end_byte);
        var supported = true;
        var reason: ?[]const u8 = null;

        if (index.isRoot(node) or tree.nodeTag(node) == .global_var_decl) {
            supported = false;
            reason = "top-level declaration";
        } else if (std.mem.eql(u8, name, "_")) {
            supported = false;
            reason = "discard identifier";
        } else if (declaration.comptime_token != null or index.inComptime(node)) {
            supported = false;
            reason = "comptime context";
        } else if (declaration.ast.init_node.unwrap()) |init_node| {
            if (unsupportedInitializer(tree, declaration, init_node)) {
                supported = false;
                reason = "type, namespace, or function value";
            } else if (isUndefined(tree, init_node)) {
                // Rendering `undefined` reads it: a 4MB undefined buffer is
                // a stack-sized copy, and an undefined enum's tag panics in
                // Debug — inside a program that never asked to.
                supported = false;
                reason = "undefined value";
            } else if (allocatesUninitialized(tree, &index.allocators, init_node)) {
                supported = false;
                reason = "freshly allocated, still undefined";
            }
        } else {
            supported = false;
            reason = "declaration has no initializer";
        }
        if (supported and !index.isDirectBlockStatement(node)) {
            // A struct/enum/union member `const` is a declaration, not a
            // statement: splicing a call after it does not parse
            // ("declarations are not allowed between container fields").
            // Same standard the assignment loop below already applies.
            supported = false;
            reason = "container-level declaration";
        }

        const id = probeId(uri, first_byte, end_byte, name);
        const is_manual = selected(&id, manual_ids);
        const active = supported and (auto_inspect or is_manual);
        try probes.append(allocator, .{
            .probe_id = id,
            .name = try readName(allocator, name),
            .expression = name,
            .supported = supported,
            .reason = reason,
            .range = .{
                .start_line = start_pos.line,
                .start_column = start_pos.column,
                .end_line = end_pos.line,
                .end_column = end_pos.column,
                .start_byte = first_byte,
                .end_byte = end_byte,
            },
            .insertion_byte = if (active) end_byte else null,
            .mode = if (is_manual) .manual else .auto,
        });
    }

    // Assignments to plain identifiers (`x = …`, `x <<= …`) re-probe the
    // variable so bit operations expose their intermediate values; the peek
    // panel derives its A · op · B rows from this history. Statement position
    // only (mirrors log markers) so the appended probe stays in the block.
    node_index = 1;
    while (node_index < tree.nodes.len) : (node_index += 1) {
        const node: Ast.Node.Index = @enumFromInt(node_index);
        switch (tree.nodeTag(node)) {
            .assign, .assign_mul, .assign_div, .assign_mod, .assign_add, .assign_sub, .assign_shl, .assign_shl_sat, .assign_shr, .assign_bit_and, .assign_bit_xor, .assign_bit_or, .assign_mul_wrap, .assign_add_wrap, .assign_sub_wrap, .assign_mul_sat, .assign_add_sat, .assign_sub_sat => {},
            else => continue,
        }
        const lhs, const rhs = tree.nodeData(node).node_and_node;
        if (tree.nodeTag(lhs) != .identifier) continue;
        const name = tree.tokenSlice(tree.nodeMainToken(lhs));
        if (std.mem.eql(u8, name, "_")) continue;
        // What the declarations above refuse to render, for the same
        // reasons: `name = undefined;` then rendering the slice followed a
        // 0xaa… pointer and killed a valid program.
        if (isUndefined(tree, rhs) or allocatesUninitialized(tree, &index.allocators, rhs)) continue;
        if (index.inComptime(node) or !index.isDirectBlockStatement(node)) continue;
        const first_byte = tree.tokenStart(tree.firstToken(node));
        var last_token = tree.lastToken(node);
        if (tree.tokenTag(last_token + 1) != .semicolon) continue;
        last_token += 1;
        const end_byte = tree.tokenStart(last_token) + tree.tokenSlice(last_token).len;
        const start_pos = index.position(first_byte);
        const end_pos = index.position(end_byte);
        const id = probeId(uri, first_byte, end_byte, name);
        const is_manual = selected(&id, manual_ids);
        try probes.append(allocator, .{
            .probe_id = id,
            .name = try readName(allocator, name),
            .expression = name,
            .supported = true,
            .reason = null,
            .range = .{
                .start_line = start_pos.line,
                .start_column = start_pos.column,
                .end_line = end_pos.line,
                .end_column = end_pos.column,
                .start_byte = first_byte,
                .end_byte = end_byte,
            },
            .insertion_byte = if (auto_inspect or is_manual) end_byte else null,
            .mode = if (is_manual) .manual else .auto,
        });
    }

    // The copy is then the file as it is, and the compiler says why.
    if (Refusal.ask(allocator, tree)) {
        for (probes.items) |*probe| probe.insertion_byte = null;
        return .{
            .generated = try allocator.dupe(u8, source[0..source.len]),
            .probes = try probes.toOwnedSlice(allocator),
            .parse_diagnostics = &.{},
        };
    }

    const Insertion = struct {
        offset: usize,
        kind: enum { probe, discard_address, log_block_open, log_marker, flush },
        probe_index: usize = 0,
        line: usize = 0,
        column: usize = 0,
        loop: ?LoopContext = null,
        closes_loop_block: bool = false,
    };
    var insertions: std.ArrayList(Insertion) = .empty;
    defer insertions.deinit(allocator);
    for (probes.items, 0..) |probe, probe_index| {
        if (probe.insertion_byte) |offset| try insertions.append(allocator, .{ .offset = offset, .kind = .probe, .probe_index = probe_index });
    }
    for (tree.rootDecls()) |decl| {
        if (tree.nodeTag(decl) != .fn_decl) continue;
        var proto_buffer: [1]Ast.Node.Index = undefined;
        const proto = tree.fullFnProto(&proto_buffer, decl) orelse continue;
        const name = proto.name_token orelse continue;
        if (!std.mem.eql(u8, tree.tokenSlice(name), "main")) continue;
        const body = tree.nodeData(decl).node_and_node[1];
        const lbrace = tree.nodeMainToken(body);
        if (tree.tokenTag(lbrace) != .l_brace) continue;
        try insertions.append(allocator, .{ .offset = tree.tokenStart(lbrace) + 1, .kind = .flush });
    }

    // Append a private marker after direct std.debug.print/std.log statements in the
    // generated copy. Compact loop bodies are wrapped in a generated block so the
    // marker remains inside the loop; the visible document is never changed.
    node_index = 1;
    while (node_index < tree.nodes.len) : (node_index += 1) {
        const node: Ast.Node.Index = @enumFromInt(node_index);
        var call_buffer: [1]Ast.Node.Index = undefined;
        const call = tree.fullCall(&call_buffer, node) orelse continue;
        const fn_first = tree.tokenStart(tree.firstToken(call.ast.fn_expr));
        const fn_last_token = tree.lastToken(call.ast.fn_expr);
        const fn_last = tree.tokenStart(fn_last_token) + tree.tokenSlice(fn_last_token).len;
        if (!isLogCallee(source[fn_first..fn_last])) continue;
        const wraps_loop_body = index.isDirectLoopBody(node);
        if (index.inComptime(node) or (!index.isDirectBlockStatement(node) and !wraps_loop_body)) continue;
        const call_last_token = tree.lastToken(node);
        const semicolon = call_last_token + 1;
        if (tree.tokenTag(semicolon) != .semicolon) continue;
        const marker_offset = tree.tokenStart(semicolon) + tree.tokenSlice(semicolon).len;
        const call_pos = index.position(fn_first);
        if (wraps_loop_body) try insertions.append(allocator, .{
            .offset = tree.tokenStart(tree.firstToken(node)),
            .kind = .log_block_open,
        });
        try insertions.append(allocator, .{
            .offset = marker_offset,
            .kind = .log_marker,
            .line = call_pos.line,
            .column = call_pos.column,
            .loop = index.enclosingLoop(node),
            .closes_loop_block = wraps_loop_body,
        });
    }

    // Zig 0.17 refuses `_ = value;` as a pointless discard once a probe or a
    // marker also uses value. In the generated copy those become
    // `_ = &value;`, which is a use like any other: right whether the value
    // is used somewhere else or not, so a name taken for another variable of
    // the same name costs nothing. (They were commented, which left the
    // other variable unused, and could not be done before more text of the
    // line.)
    // What is observed by name, then position: one binary search per discard.
    const Observed = struct { name: []const u8, start_byte: usize };
    var observed_names: std.ArrayList(Observed) = .empty;
    for (probes.items) |probe| {
        if (probe.insertion_byte != null) try observed_names.append(scratch, .{ .name = probe.expression, .start_byte = probe.range.start_byte });
    }
    for (insertions.items) |insertion| {
        const loop = insertion.loop orelse continue;
        try observed_names.append(scratch, .{ .name = loop.variable, .start_byte = loop.variable_byte });
    }
    const ObservedOrder = struct {
        fn lessThan(_: void, left: Observed, right: Observed) bool {
            return switch (std.mem.order(u8, left.name, right.name)) {
                .lt => true,
                .gt => false,
                .eq => left.start_byte < right.start_byte,
            };
        }
        fn compare(target: Observed, candidate: Observed) std.math.Order {
            return switch (std.mem.order(u8, target.name, candidate.name)) {
                .eq => std.math.order(target.start_byte, candidate.start_byte),
                else => |order| order,
            };
        }
    };
    std.mem.sort(Observed, observed_names.items, {}, ObservedOrder.lessThan);
    node_index = 1;
    while (node_index < tree.nodes.len) : (node_index += 1) {
        const node: Ast.Node.Index = @enumFromInt(node_index);
        if (tree.nodeTag(node) != .assign) continue;
        const lhs, const rhs = tree.nodeData(node).node_and_node;
        if (tree.nodeTag(lhs) != .identifier or tree.nodeTag(rhs) != .identifier) continue;
        if (!std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(lhs)), "_")) continue;
        const rhs_name = tree.tokenSlice(tree.nodeMainToken(rhs));
        // Same name is not same variable: a probe on `y` in one function
        // must not comment out `_ = y;` discarding another function's
        // parameter — that trades one diagnostic for a build error.
        const scope = index.enclosingFunctionSpan(node) orelse ByteSpan{ .first = 0, .last = std.math.maxInt(usize) };
        // The first probe on this name at or after the scope's start.
        const at = std.sort.lowerBound(Observed, observed_names.items, Observed{ .name = rhs_name, .start_byte = scope.first }, ObservedOrder.compare);
        if (at == observed_names.items.len) continue;
        const candidate = observed_names.items[at];
        if (!std.mem.eql(u8, candidate.name, rhs_name) or candidate.start_byte > scope.last) continue;
        try insertions.append(allocator, .{ .offset = tree.tokenStart(tree.firstToken(rhs)), .kind = .discard_address });
    }
    // Built front to back: inserting into the copy moved the whole tail once
    // per insertion. The sort is stable, so insertions at one offset keep
    // the order they were found in.
    std.mem.sort(Insertion, insertions.items, {}, struct {
        fn lessThan(_: void, left: Insertion, right: Insertion) bool {
            return left.offset < right.offset;
        }
    }.lessThan);

    var generated: std.ArrayList(u8) = .empty;
    try generated.ensureTotalCapacity(allocator, source.len + insertions.items.len * 160);
    var copied: usize = 0;
    for (insertions.items) |insertion| {
        try generated.appendSlice(allocator, source[copied..insertion.offset]);
        copied = insertion.offset;
        switch (insertion.kind) {
            .discard_address => try generated.append(allocator, '&'),
            .flush => try generated.print(allocator, " defer @import(\"{s}\").flush();", .{runtime_import}),
            .log_block_open => try generated.appendSlice(allocator, "{ "),
            .log_marker => {
                const suffix: []const u8 = if (insertion.closes_loop_block) " }" else "";
                if (insertion.loop) |loop|
                    try generated.print(allocator, " @import(\"{s}\").logSourceLoop(.{{ .file_id = {d}, .line = {d}, .column = {d}, .loop_line = {d}, .loop_column = {d}, .loop_name = \"{f}\" }}, {s});{s}", .{ runtime_import, file_id, insertion.line, insertion.column, loop.line, loop.column, std.zig.fmtString(try readName(scratch, loop.variable)), loop.variable, suffix })
                else
                    try generated.print(allocator, " @import(\"{s}\").logSource(.{{ .file_id = {d}, .line = {d}, .column = {d} }});{s}", .{ runtime_import, file_id, insertion.line, insertion.column, suffix });
            },
            .probe => {
                const probe = probes.items[insertion.probe_index];
                try generated.print(allocator, " @import(\"{s}\").probe(\"{s}\", {s}, .{{ .line = {d}, .column = {d}, .name = \"{f}\" }});", .{ runtime_import, &probe.probe_id, probe.expression, probe.range.start_line, probe.range.start_column, std.zig.fmtString(probe.name) });
            },
        }
    }
    try generated.appendSlice(allocator, source[copied..]);

    std.mem.sort(Probe, probes.items, {}, struct {
        fn lessThan(_: void, left: Probe, right: Probe) bool {
            return left.range.start_byte < right.range.start_byte;
        }
    }.lessThan);

    return .{
        .generated = try generated.toOwnedSlice(allocator),
        .probes = try probes.toOwnedSlice(allocator),
        .parse_diagnostics = &.{},
    };
}

test "main sends what its probes still hold when it returns" {
    const source: [:0]const u8 = "const std = @import(\"std\");\npub fn main() !void {\n    const x: i32 = 2;\n    _ = x;\n}\nfn helper() void {}\nconst S = struct {\n    fn main() void {}\n};\n";
    const result = try instrument(std.testing.allocator, source, "file:///main.zig", true, &.{}, 0);
    defer {
        if (result.generated) |generated| std.testing.allocator.free(generated);
        for (result.probes) |probe| std.testing.allocator.free(probe.name);
        std.testing.allocator.free(result.probes);
    }
    const generated = result.generated.?;
    try std.testing.expect(std.mem.indexOf(u8, generated, "pub fn main() !void { defer @import(\"runzig_runtime.zig\").flush();\n") != null);
    // Only the file's own main: a method named main is not the program's.
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, generated, "flush()"));
    try std.testing.expectEqual(std.mem.count(u8, source, "\n"), std.mem.count(u8, generated, "\n"));
    const generated_z = try std.testing.allocator.dupeSentinel(u8, generated, 0);
    defer std.testing.allocator.free(generated_z);
    const again = try instrument(std.testing.allocator, generated_z, "file:///main.zig", true, &.{}, 0);
    defer std.testing.allocator.free(again.generated.?);
    try std.testing.expectEqualStrings(generated, again.generated.?);
}

test "a file in a folder imports the runtime from above it" {
    const source: [:0]const u8 = "const std = @import(\"std\");\npub fn main() void {\n    const x: i32 = 2;\n    std.debug.print(\"{d}\\n\", .{x});\n    for (0..2) |i| std.debug.print(\"{d}\\n\", .{i});\n}\n";
    const result = try instrumentWith(std.testing.allocator, source, "file:///a/b/c.zig", true, &.{}, 0, "../../runzig_runtime.zig");
    defer {
        if (result.generated) |generated| std.testing.allocator.free(generated);
        for (result.probes) |probe| std.testing.allocator.free(probe.name);
        std.testing.allocator.free(result.probes);
    }
    const generated = result.generated.?;
    // The probe, both kinds of marker and the flush: none beside the file.
    try std.testing.expectEqual(@as(usize, 4), std.mem.count(u8, generated, "@import(\"../../runzig_runtime.zig\")."));
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, generated, "@import(\"runzig_runtime.zig\")"));
    // And such a copy is known for what it is.
    const generated_z = try std.testing.allocator.dupeSentinel(u8, generated, 0);
    defer std.testing.allocator.free(generated_z);
    const again = try instrument(std.testing.allocator, generated_z, "file:///a/b/c.zig", true, &.{}, 0);
    defer std.testing.allocator.free(again.generated.?);
    try std.testing.expectEqualStrings(generated, again.generated.?);
}

test "instruments local declarations and preserves lines" {
    const source: [:0]const u8 = "const top = 1;\npub fn main() void {\n const x: i32 = 2; const y = x + 1;\n _ = y;\n}\n";
    const result = try instrument(std.testing.allocator, source, "file:///main.zig", true, &.{}, 0);
    defer {
        if (result.generated) |generated| std.testing.allocator.free(generated);
        for (result.probes) |probe| std.testing.allocator.free(probe.name);
        std.testing.allocator.free(result.probes);
    }
    try std.testing.expectEqual(@as(usize, 3), result.probes.len);
    try std.testing.expect(!result.probes[0].supported);
    try std.testing.expectEqual(std.mem.count(u8, source, "\n"), std.mem.count(u8, result.generated.?, "\n"));
    try std.testing.expect(std.mem.indexOf(u8, result.generated.?, "probe(") != null);
}

test "assignments to identifiers are re-probed after the statement" {
    const source =
        "pub fn main() void {\n" ++
        "    var flags: u8 = 43;\n" ++
        "    flags = flags << 1;\n" ++
        "    flags &= 240;\n" ++
        "}\n";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try instrument(arena.allocator(), source, "file:///t.zig", true, &.{}, 1);
    const generated = result.generated.?;
    try std.testing.expectEqual(@as(usize, 3), result.probes.len);
    try std.testing.expectEqualStrings("flags", result.probes[1].name);
    try std.testing.expectEqual(@as(usize, 3), result.probes[1].range.start_line);
    try std.testing.expectEqual(@as(usize, 4), result.probes[2].range.start_line);
    const line_count = std.mem.count(u8, generated, "\n");
    try std.testing.expectEqual(@as(usize, 5), line_count);
    try std.testing.expect(std.mem.indexOf(u8, generated, "flags = flags << 1; @import(\"runzig_runtime.zig\").probe(") != null);
    try std.testing.expect(std.mem.indexOf(u8, generated, "flags &= 240; @import(\"runzig_runtime.zig\").probe(") != null);
}

test "marks log statements with original source locations" {
    const source: [:0]const u8 = "const std = @import(\"std\");\npub fn main() void {\n    std.debug.print(\"hello\\n\", .{});\n    std.log.info(\"world\", .{});\n}\n";
    const result = try instrument(std.testing.allocator, source, "file:///logs.zig", false, &.{}, 0);
    defer {
        std.testing.allocator.free(result.generated.?);
        for (result.probes) |probe| std.testing.allocator.free(probe.name);
        std.testing.allocator.free(result.probes);
    }
    try std.testing.expect(std.mem.indexOf(u8, result.generated.?, "std.debug.print(\"hello\\n\", .{}); @import(\"runzig_runtime.zig\").logSource(.{ .file_id = 0, .line = 3, .column = 5 });") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.generated.?, "std.log.info(\"world\", .{}); @import(\"runzig_runtime.zig\").logSource(.{ .file_id = 0, .line = 4, .column = 5 });") != null);
    try std.testing.expectEqual(std.mem.count(u8, source, "\n"), std.mem.count(u8, result.generated.?, "\n"));
}

test "captures the innermost loop variable for logs" {
    const source: [:0]const u8 = "const std = @import(\"std\");\npub fn main() void {\n    for (0..3) |i| {\n        std.debug.print(\"{d}\\n\", .{i});\n    }\n}\n";
    const result = try instrument(std.testing.allocator, source, "file:///loop.zig", false, &.{}, 0);
    defer {
        std.testing.allocator.free(result.generated.?);
        for (result.probes) |probe| std.testing.allocator.free(probe.name);
        std.testing.allocator.free(result.probes);
    }
    try std.testing.expect(std.mem.indexOf(u8, result.generated.?, "logSourceLoop(.{ .file_id = 0, .line = 4, .column = 9, .loop_line = 3, .loop_column = 5, .loop_name = \"i\" }, i)") != null);
}

test "wraps compact loop log bodies without changing visible source positions" {
    const source: [:0]const u8 = "const std = @import(\"std\");\npub fn main() void {\n    for (0..10) |i| std.debug.print(\"{}\\n\", .{i});\n}\n";
    const result = try instrument(std.testing.allocator, source, "file:///compact-loop.zig", false, &.{}, 0);
    defer {
        std.testing.allocator.free(result.generated.?);
        for (result.probes) |probe| std.testing.allocator.free(probe.name);
        std.testing.allocator.free(result.probes);
    }
    try std.testing.expect(std.mem.indexOf(u8, result.generated.?, "|i| { std.debug.print(\"{}\\n\", .{i}); @import(\"runzig_runtime.zig\").logSourceLoop(.{ .file_id = 0, .line = 3, .column = 21, .loop_line = 3, .loop_column = 5, .loop_name = \"i\" }, i); }") != null);
    try std.testing.expectEqual(std.mem.count(u8, source, "\n"), std.mem.count(u8, result.generated.?, "\n"));
}

test "captures a while continuation variable for logs" {
    const source: [:0]const u8 = "const std = @import(\"std\");\npub fn main() void {\n    var i: usize = 0;\n    while (i < 2) : (i += 1) {\n        std.debug.print(\"{d}\\n\", .{i});\n    }\n}\n";
    const result = try instrument(std.testing.allocator, source, "file:///while.zig", false, &.{}, 0);
    defer {
        std.testing.allocator.free(result.generated.?);
        for (result.probes) |probe| std.testing.allocator.free(probe.name);
        std.testing.allocator.free(result.probes);
    }
    try std.testing.expect(std.mem.indexOf(u8, result.generated.?, "logSourceLoop(.{ .file_id = 0, .line = 5, .column = 9, .loop_line = 4, .loop_column = 5, .loop_name = \"i\" }, i)") != null);
}

test "parse errors do not generate source" {
    const source: [:0]const u8 = "pub fn main( {";
    const result = try instrument(std.testing.allocator, source, "file:///bad.zig", true, &.{}, 0);
    defer {
        for (result.parse_diagnostics) |diagnostic| std.testing.allocator.free(diagnostic.message);
        std.testing.allocator.free(result.parse_diagnostics);
    }
    try std.testing.expect(result.generated == null);
    try std.testing.expect(result.parse_diagnostics.len > 0);
    try std.testing.expect(result.parse_diagnostics[0].line >= 1);
    try std.testing.expect(result.parse_diagnostics[0].column >= 1);
}

test "ids deterministic and Unicode position is codepoint based" {
    const source: [:0]const u8 = "pub fn main() void { const smile = \"😀\"; const x = 1; _ = .{ smile, x }; }";
    const first = try instrument(std.testing.allocator, source, "file:///unicode.zig", false, &.{}, 0);
    const second = try instrument(std.testing.allocator, source, "file:///unicode.zig", false, &.{}, 0);
    defer {
        for (first.probes) |probe| std.testing.allocator.free(probe.name);
        for (second.probes) |probe| std.testing.allocator.free(probe.name);
        std.testing.allocator.free(first.probes);
        std.testing.allocator.free(second.probes);
        std.testing.allocator.free(first.generated.?);
        std.testing.allocator.free(second.generated.?);
    }
    try std.testing.expectEqualStrings(&first.probes[1].probe_id, &second.probes[1].probe_id);
    try std.testing.expect(first.probes[1].range.start_byte > first.probes[1].range.start_column);
}

test "nested blocks branches loops and other functions are discovered" {
    const source: [:0]const u8 =
        "fn helper() void { const h = 1; _ = h; }\n" ++
        "pub fn main() void {\n" ++
        " if (true) { var branch: i32 = 2; branch += 1; }\n" ++
        " while (false) { const loop_value = 3; _ = loop_value; }\n" ++
        " { const nested = 4; _ = nested; }\n" ++
        " helper();\n}\n";
    const result = try instrument(std.testing.allocator, source, "file:///nested.zig", true, &.{}, 0);
    defer {
        std.testing.allocator.free(result.generated.?);
        for (result.probes) |probe| std.testing.allocator.free(probe.name);
        std.testing.allocator.free(result.probes);
    }
    var supported: usize = 0;
    for (result.probes) |probe| supported += @intFromBool(probe.supported);
    // Four declarations plus the `branch += 1;` assignment re-probe.
    try std.testing.expectEqual(@as(usize, 5), supported);
    try std.testing.expectEqual(std.mem.count(u8, source, "\n"), std.mem.count(u8, result.generated.?, "\n"));
}

test "top-level comptime and type-producing declarations are safely omitted" {
    const source: [:0]const u8 =
        "const global = 1;\n" ++
        "pub fn main() void {\n" ++
        " comptime { const compile_value = 2; _ = compile_value; }\n" ++
        " const Namespace = struct { value: i32 };\n" ++
        " _ = Namespace;\n" ++
        "}\n";
    const result = try instrument(std.testing.allocator, source, "file:///omitted.zig", true, &.{}, 0);
    defer {
        std.testing.allocator.free(result.generated.?);
        for (result.probes) |probe| std.testing.allocator.free(probe.name);
        std.testing.allocator.free(result.probes);
    }
    for (result.probes) |probe| try std.testing.expect(!probe.supported);
}

test "comments and strings do not create declarations and manual mode selects one id" {
    const source: [:0]const u8 =
        "pub fn main() void {\n" ++
        " // const fake = 1;\n" ++
        " const text = \"var fake = 2;\";\n" ++
        " _ = text;\n" ++
        "}\n";
    const catalog = try instrument(std.testing.allocator, source, "file:///manual.zig", false, &.{}, 0);
    defer {
        std.testing.allocator.free(catalog.generated.?);
        for (catalog.probes) |probe| std.testing.allocator.free(probe.name);
        std.testing.allocator.free(catalog.probes);
    }
    try std.testing.expectEqual(@as(usize, 1), catalog.probes.len);
    try std.testing.expect(catalog.probes[0].insertion_byte == null);
    const manual_ids = [_][]const u8{&catalog.probes[0].probe_id};
    const manual = try instrument(std.testing.allocator, source, "file:///manual.zig", false, &manual_ids, 0);
    defer {
        std.testing.allocator.free(manual.generated.?);
        for (manual.probes) |probe| std.testing.allocator.free(probe.name);
        std.testing.allocator.free(manual.probes);
    }
    try std.testing.expect(manual.probes[0].insertion_byte != null);
    try std.testing.expectEqual(.manual, manual.probes[0].mode);
}

test "destructuring declarations are catalogued as unsupported" {
    const source: [:0]const u8 = "pub fn main() void { const a, const b = .{ 1, 2 }; _ = .{ a, b }; }";
    const result = try instrument(std.testing.allocator, source, "file:///destructure.zig", true, &.{}, 0);
    defer {
        std.testing.allocator.free(result.generated.?);
        for (result.probes) |probe| std.testing.allocator.free(probe.name);
        std.testing.allocator.free(result.probes);
    }
    try std.testing.expectEqual(@as(usize, 2), result.probes.len);
    for (result.probes) |probe| {
        try std.testing.expect(!probe.supported);
        try std.testing.expectEqualStrings("declaration has no initializer", probe.reason.?);
    }
}

test "a container member const is never probed and the output parses" {
    const source: [:0]const u8 =
        "pub fn main() void {\n" ++
        "    const v = Vec.zero;\n" ++
        "    _ = v;\n" ++
        "}\n" ++
        "const Vec = struct {\n" ++
        "    x: f32,\n" ++
        "    const zero = Vec{ .x = 0 };\n" ++
        "};\n";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try instrument(arena.allocator(), source, "file:///container.zig", true, &.{}, 0);
    const generated = result.generated.?;
    // Splicing after the member was "declarations are not allowed between
    // container fields": any Zig file with a struct const broke.
    for (result.probes) |probe| {
        if (std.mem.eql(u8, probe.name, "zero")) {
            try std.testing.expect(!probe.supported);
            try std.testing.expectEqualStrings("container-level declaration", probe.reason.?);
        }
    }
    const sentinel = try arena.allocator().dupeSentinel(u8, generated, 0);
    var tree = try Ast.parse(arena.allocator(), sentinel, .{ .mode = .zig });
    try std.testing.expectEqual(@as(usize, 0), tree.errors.len);
    _ = &tree;
}

test "a discard in another function keeps its name" {
    const source: [:0]const u8 =
        "pub fn a() void {\n" ++
        "    const y = 1;\n" ++
        "    _ = y;\n" ++
        "}\n" ++
        "pub fn b(y: i32) void {\n" ++
        "    _ = y;\n" ++
        "}\n";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try instrument(arena.allocator(), source, "file:///discard.zig", true, &.{}, 0);
    const generated = result.generated.?;
    // a's discard is now pointless (the probe observes y) and takes the
    // address; b's discards a PARAMETER a whole function away.
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, generated, "_ = &y;"));
    try std.testing.expect(std.mem.indexOf(u8, generated, "pub fn b(y: i32) void {\n    _ = y;\n}") != null);
}

test "an undefined initializer is catalogued but never rendered" {
    const source: [:0]const u8 =
        "pub fn main() void {\n" ++
        "    var buffer: [64]u8 = undefined;\n" ++
        "    buffer[0] = 1;\n" ++
        "    _ = buffer;\n" ++
        "}\n";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try instrument(arena.allocator(), source, "file:///undef.zig", true, &.{}, 0);
    for (result.probes) |probe| {
        if (std.mem.eql(u8, probe.name, "buffer") and probe.range.start_line == 2) {
            try std.testing.expect(!probe.supported);
            try std.testing.expectEqualStrings("undefined value", probe.reason.?);
        }
    }
}

test "freshly allocated memory is catalogued but never rendered" {
    // Rendering `keys` before it is filled read garbage slices: the demo
    // mini-redis segfaulted inside the preview, never in its own code.
    const source: [:0]const u8 =
        "const std = @import(\"std\");\n" ++
        "pub fn main() !void {\n" ++
        "    const gpa = std.heap.page_allocator;\n" ++
        "    const keys = try gpa.alloc([]const u8, 4);\n" ++
        "    const one = (gpa.create(u32) catch unreachable);\n" ++
        "    const filled = try gpa.dupe(u8, \"kept\");\n" ++
        "    _ = .{ keys, one, filled };\n" ++
        "}\n";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try instrument(arena.allocator(), source, "file:///alloc.zig", true, &.{}, 0);
    var seen: usize = 0;
    for (result.probes) |probe| {
        if (std.mem.eql(u8, probe.name, "keys") or std.mem.eql(u8, probe.name, "one")) {
            seen += 1;
            try std.testing.expect(!probe.supported);
            try std.testing.expectEqualStrings("freshly allocated, still undefined", probe.reason.?);
        }
        // Copying in is not allocating blank: that one shows its value.
        if (std.mem.eql(u8, probe.name, "filled")) try std.testing.expect(probe.supported);
    }
    try std.testing.expectEqual(@as(usize, 2), seen);
}

test "generated code is not reinstrumented" {
    const source: [:0]const u8 = "pub fn main() void { const x = 1; _ = x; }";
    const first = try instrument(std.testing.allocator, source, "file:///once.zig", true, &.{}, 0);
    defer {
        for (first.probes) |probe| std.testing.allocator.free(probe.name);
        std.testing.allocator.free(first.probes);
        std.testing.allocator.free(first.generated.?);
    }
    const sentinel = try std.testing.allocator.dupeSentinel(u8, first.generated.?, 0);
    defer std.testing.allocator.free(sentinel);
    const second = try instrument(std.testing.allocator, sentinel, "file:///once.zig", true, &.{}, 0);
    defer {
        std.testing.allocator.free(second.probes);
        std.testing.allocator.free(second.parse_diagnostics);
        std.testing.allocator.free(second.generated.?);
    }
    try std.testing.expectEqualStrings(first.generated.?, second.generated.?);
    try std.testing.expectEqual(@as(usize, 0), second.probes.len);
}

test "assigning undefined or fresh allocations is not re-probed" {
    // Rendering `name` after `name = undefined;` followed a 0xaa… pointer:
    // a General protection exception in a valid program.
    const source: [:0]const u8 =
        "const std = @import(\"std\");\n" ++
        "pub fn main() !void {\n" ++
        "    const gpa = std.heap.page_allocator;\n" ++
        "    var name: []const u8 = \"ana\";\n" ++
        "    name = undefined;\n" ++
        "    var keys: [][]const u8 = undefined;\n" ++
        "    keys = try gpa.alloc([]const u8, 4);\n" ++
        "    keys = try gpa.dupe([]const u8, keys);\n" ++
        "    name = \"eva\";\n" ++
        "    _ = .{ name, keys };\n" ++
        "}\n";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try instrument(arena.allocator(), source, "file:///assign.zig", true, &.{}, 0);
    var lines: [16]bool = @splat(false);
    for (result.probes) |probe| {
        if (probe.insertion_byte != null) lines[probe.range.start_line] = true;
    }
    try std.testing.expect(!lines[5] and !lines[7]);
    try std.testing.expect(lines[8] and lines[9]);
}

test "type-valued declarations are catalogued as unsupported" {
    const source: [:0]const u8 =
        "const std = @import(\"std\");\n" ++
        "const c = struct { fn GetStatus() i32 { return 1; } };\n" ++
        "pub fn main() void {\n" ++
        "    const x: u16 = 7;\n" ++
        "    const T = @TypeOf(x);\n" ++
        "    const List = std.ArrayList(u8);\n" ++
        "    const Byte = u8;\n" ++
        "    const Ptr = *const T;\n" ++
        "    const Alloc = std.mem.Allocator;\n" ++
        "    const T2: type = T;\n" ++
        "    const status = c.GetStatus();\n" ++
        "    const kind: std.builtin.Endian = .little;\n" ++
        "    _ = .{ List, Byte, Ptr, Alloc, T2, status, kind };\n" ++
        "}\n";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try instrument(arena.allocator(), source, "file:///types.zig", true, &.{}, 0);
    var checked: usize = 0;
    for (result.probes) |probe| {
        if (probe.range.start_line < 4) continue;
        checked += 1;
        // A value from a TitleCase C-style function, and one typed by
        // annotation, are still shown; so is a TitleCase path, which may
        // be a value just as well (the runtime skips it as a type).
        const value = std.mem.eql(u8, probe.name, "x") or std.mem.eql(u8, probe.name, "status") or
            std.mem.eql(u8, probe.name, "kind") or std.mem.eql(u8, probe.name, "Alloc");
        try std.testing.expectEqual(value, probe.supported);
        if (!value) try std.testing.expectEqualStrings("type, namespace, or function value", probe.reason.?);
    }
    try std.testing.expectEqual(@as(usize, 9), checked);
}

test "a while condition passes only a plain variable" {
    const source: [:0]const u8 =
        "const std = @import(\"std\");\n" ++
        "pub fn main() void {\n" ++
        "    const text = \"12a\";\n" ++
        "    var i: usize = 0;\n" ++
        "    while (std.ascii.isDigit(text[i])) {\n" ++
        "        std.debug.print(\"a\", .{});\n" ++
        "        i += 1;\n" ++
        "    }\n" ++
        "    var list: [2]u8 = .{ 1, 2 };\n" ++
        "    while (!(list[0] == 0)) {\n" ++
        "        std.debug.print(\"b\", .{});\n" ++
        "        list[0] = 0;\n" ++
        "    }\n" ++
        "    for (0..1) |outer| {\n" ++
        "        while (true) {\n" ++
        "            std.debug.print(\"c\", .{});\n" ++
        "            break;\n" ++
        "        }\n" ++
        "        _ = outer;\n" ++
        "    }\n" ++
        "}\n";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try instrument(arena.allocator(), source, "file:///while-cond.zig", false, &.{}, 0);
    const generated = result.generated.?;
    // A call (and the `std` namespace in it) names no variable: passing
    // `std` was "cannot load comptime-only type".
    try std.testing.expect(std.mem.indexOf(u8, generated, "std.debug.print(\"a\", .{}); @import(\"runzig_runtime.zig\").logSource(.{ .file_id = 0, .line = 6, .column = 9 });") != null);
    try std.testing.expect(std.mem.indexOf(u8, generated, ".loop_name = \"list\" }, list);") != null);
    // `true` is no variable either: the marker reports the loop around it.
    try std.testing.expect(std.mem.indexOf(u8, generated, ".loop_line = 14, .loop_column = 5, .loop_name = \"outer\" }, outer);") != null);
}

test "a marker in a function of the loop's body does not name the loop's variable" {
    const source: [:0]const u8 =
        "const std = @import(\"std\");\npub fn main() void {\n" ++
        "    for (0..3) |i| {\n" ++
        "        const S = struct {\n            fn f() void {\n                std.debug.print(\"x\\n\", .{});\n            }\n        };\n" ++
        "        S.f();\n        _ = i; std.debug.print(\"y\\n\", .{});\n    }\n}\n";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try instrument(arena.allocator(), source, "file:///nested.zig", true, &.{}, 0);
    const generated = result.generated.?;
    try std.testing.expect(std.mem.indexOf(u8, generated, "print(\"x\\n\", .{}); @import(\"runzig_runtime.zig\").logSource(") != null);
    // The body itself still shows it, and its discard gives way.
    try std.testing.expect(std.mem.indexOf(u8, generated, "_ = &i; std.debug.print(\"y\\n\", .{}); @import(\"runzig_runtime.zig\").logSourceLoop(") != null);
}

test "a probe and the discard right after it keep their order" {
    // Both insert at the same byte. Built front to back, the probe goes
    // first, and the discard after it is still whole.
    const source: [:0]const u8 = "pub fn main() void {\n    const y = 1;_ = y;\n}\n";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try instrument(arena.allocator(), source, "file:///tie.zig", true, &.{}, 0);
    const generated = result.generated.?;
    const probe_at = std.mem.indexOf(u8, generated, "probe(").?;
    const discard_at = std.mem.indexOf(u8, generated, "_ = &y;\n}").?;
    try std.testing.expect(probe_at < discard_at);
}

test "positions and scopes hold across a large file" {
    // The index replaces per-question scans of every node; the answers
    // must not drift far from the start of the file.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var source: std.ArrayList(u8) = .empty;
    try source.appendSlice(arena.allocator(), "const std = @import(\"std\");");
    for (0..300) |k| try source.print(arena.allocator(),
        \\fn fun{d}(y: u32) u32 {{
        \\    var total: u32 = 0;
        \\    for (0..2) |j| {{
        \\        total += 1;
        \\        std.debug.print("{{d}}", .{{j}});
        \\    }}
        \\    const z = total;
        \\    _ = z;
        \\    _ = y;
        \\    return total;
        \\}}
        \\
    , .{k});
    const sentinel = try arena.allocator().dupeSentinel(u8, source.items, 0);
    const result = try instrument(arena.allocator(), sentinel, "file:///large.zig", true, &.{}, 0);
    const generated = result.generated.?;
    try std.testing.expectEqual(std.mem.count(u8, sentinel, "\n"), std.mem.count(u8, generated, "\n"));
    // Function 299 starts at line 299 * 11 + 1; its print is 4 lines in.
    try std.testing.expect(std.mem.indexOf(u8, generated, ".line = 3294, .column = 9, .loop_line = 3292, .loop_column = 5, .loop_name = \"j\" }, j);") != null);
    // Every `_ = z;` is commented (z is probed); no `_ = y;` is (a
    // parameter, never probed, even though `y` is a name in scope).
    try std.testing.expectEqual(@as(usize, 300), std.mem.count(u8, generated, "_ = &z;"));
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, generated, "_ = &y;"));
}

test "a left-deep operator chain is indexed in linear time" {
    // Taking every node's span made `x + x + …` quadratic: `firstToken`
    // walks the left side, and 40k operands were ~800M steps before the
    // spans of all but comptime blocks and functions were dropped.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var source: std.ArrayList(u8) = .empty;
    try source.appendSlice(arena.allocator(), "pub fn main() void {\n    var x: u64 = 1;\n    _ = &x;\n    const y = x");
    for (1..40_000) |_| try source.appendSlice(arena.allocator(), " + x");
    try source.appendSlice(arena.allocator(), ";\n    _ = y;\n}\n");
    const sentinel = try arena.allocator().dupeSentinel(u8, source.items, 0);
    const started = std.Io.Clock.awake.now(std.testing.io);
    const result = try instrument(arena.allocator(), sentinel, "file:///chain.zig", true, &.{}, 0);
    const elapsed = started.durationTo(std.Io.Clock.awake.now(std.testing.io)).toMilliseconds();
    // `x` and `y`.
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, result.generated.?, "probe(\""));
    // Linear is a few milliseconds even in Debug; quadratic was seconds.
    try std.testing.expect(elapsed < 2000);
}

test "a while continuation with no variable falls back to its condition" {
    // The runtime shows `limit` when a 128-bit integer holds it and sends a
    // plain marker when not (`1 << 200`): the loop marker stays either way.
    const source: [:0]const u8 =
        "const std = @import(\"std\");\n" ++
        "pub fn main() void {\n" ++
        "    const limit = 1;\n" ++
        "    while (limit > 0) : (@trap()) {\n" ++
        "        std.debug.print(\"ok\", .{});\n" ++
        "        break;\n" ++
        "    }\n" ++
        "}\n";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try instrument(arena.allocator(), source, "file:///trap.zig", false, &.{}, 0);
    try std.testing.expect(std.mem.indexOf(u8, result.generated.?, ".loop_line = 4, .loop_column = 5, .loop_name = \"limit\" }, limit);") != null);
}

test "a TitleCase path is probed and left to the runtime" {
    // `Limits.Bytes` is a `usize` here; refusing it refused manual probes
    // too, while `const Bytes: usize = Limits.Bytes;` was shown.
    const source: [:0]const u8 =
        "const Limits = struct { const Bytes: usize = 4096; };\n" ++
        "pub fn main() void {\n" ++
        "    const Bytes = Limits.Bytes;\n" ++
        "    _ = Bytes;\n" ++
        "}\n";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const catalog = try instrument(arena.allocator(), source, "file:///path.zig", false, &.{}, 0);
    var bytes: ?Probe = null;
    for (catalog.probes) |probe| if (std.mem.eql(u8, probe.name, "Bytes") and probe.range.start_line == 3) {
        bytes = probe;
    };
    try std.testing.expect(bytes.?.supported);
    const manual_ids = [_][]const u8{&bytes.?.probe_id};
    const manual = try instrument(arena.allocator(), source, "file:///path.zig", false, &manual_ids, 0);
    try std.testing.expect(std.mem.indexOf(u8, manual.generated.?, "const Bytes = Limits.Bytes; @import(\"runzig_runtime.zig\").probe(") != null);
}

test "a parenthesized undefined is still undefined" {
    const source: [:0]const u8 =
        "pub fn main() void {\n" ++
        "    var name: []const u8 = \"ana\";\n" ++
        "    name = (undefined);\n" ++
        "    var other: []const u8 = ((undefined));\n" ++
        "    other = \"eva\";\n" ++
        "    _ = .{ name, other };\n" ++
        "}\n";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try instrument(arena.allocator(), source, "file:///grouped.zig", true, &.{}, 0);
    var lines: [8]bool = @splat(false);
    for (result.probes) |probe| {
        if (probe.insertion_byte != null) lines[probe.range.start_line] = true;
        if (probe.range.start_line == 4) try std.testing.expectEqualStrings("undefined value", probe.reason.?);
    }
    try std.testing.expect(lines[2] and !lines[3] and !lines[4] and lines[5]);
}

test "only allocator calls count as fresh allocations" {
    const source: [:0]const u8 =
        "const std = @import(\"std\");\n" ++
        "const Counter = struct {\n" ++
        "    fn create() u32 { return 7; }\n" ++
        "    fn alloc(seed: u32) u32 { return seed; }\n" ++
        "};\n" ++
        "fn fill(mem: std.mem.Allocator, list: *std.ArrayList(u32)) !void {\n" ++
        "    const bytes = try mem.alloc(u8, 4);\n" ++
        "    const slot = try list.addOne(mem);\n" ++
        "    const grown = try mem.realloc(bytes, 8);\n" ++
        "    _ = .{ slot, grown };\n" ++
        "}\n" ++
        "pub fn main() !void {\n" ++
        "    var state = std.heap.ArenaAllocator.init(std.heap.page_allocator);\n" ++
        "    const arena = state.allocator();\n" ++
        "    const node = try arena.create(u64);\n" ++
        "    const shared = try std.heap.page_allocator.create(u64);\n" ++
        "    const typed = Counter.alloc(3);\n" ++
        "    var count = Counter.create();\n" ++
        "    count = Counter.create();\n" ++
        "    count = Counter.alloc(count);\n" ++
        "    _ = .{ node, shared, typed };\n" ++
        "}\n";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try instrument(arena.allocator(), source, "file:///alloc-evidence.zig", true, &.{}, 0);
    var lines: [24]bool = @splat(false);
    for (result.probes) |probe| {
        if (probe.insertion_byte != null) lines[probe.range.start_line] = true;
    }
    // An `Allocator` parameter, an ArrayList slot taken with it, a realloc
    // through it, a name bound to `state.allocator()`, `std.heap.…`.
    for ([_]usize{ 7, 8, 9, 15, 16 }) |line| try std.testing.expect(!lines[line]);
    // `Counter.create()` / `Counter.alloc(3)` return values like any call.
    for ([_]usize{ 17, 18, 19, 20 }) |line| try std.testing.expect(lines[line]);
}

test "slots of a managed list and a realloc through any receiver are not probed before they are written" {
    const source: [:0]const u8 =
        "const std = @import(\"std\");\n" ++
        "fn getMemory() std.mem.Allocator { return std.heap.page_allocator; }\n" ++
        "fn fill(list: *std.array_list.Managed([]const u8), bytes: [][]const u8) !void {\n" ++
        "    const slots = try list.addManyAsSlice(1);\n" ++
        "    slots[0] = \"safe\";\n" ++
        "    const grown = try getMemory().realloc(bytes, 8);\n" ++
        "    _ = grown;\n" ++
        "}\n";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try instrument(arena.allocator(), source, "file:///slots.zig", true, &.{}, 0);
    var lines: [12]bool = @splat(false);
    for (result.probes) |probe| {
        if (probe.insertion_byte != null) lines[probe.range.start_line] = true;
    }
    try std.testing.expect(!lines[4] and !lines[6]);
}

test "a file that the compiler refuses is copied as it is" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_][:0]const u8{
        "pub fn main() void {\n    const unused = 1;\n    var never: u8 = 1;\n    _ = never;\n}\n",
        "pub fn main() void {\n    var never: u8 = 1;\n    _ = never;\n}\n",
        "pub fn main() void {\n    const used: u8 = 1;\n    _ = used;\n    f(used);\n}\nfn f(_: u8) void {}\n",
    }) |source| {
        const result = try instrument(arena.allocator(), source, "file:///bad.zig", true, &.{}, 0);
        try std.testing.expectEqualStrings(source, result.generated.?);
        for (result.probes) |probe| try std.testing.expectEqual(null, probe.insertion_byte);
    }
}

test "a name that nobody uses has its probe, which is the use" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_][2][:0]const u8{
        .{ "pub fn main() void { const x: i32 = 7; }\n", ".probe(" },
        .{ "pub fn main() void {\n    for (0..2) |i| {\n        std.debug.print(\"\", .{});\n    }\n}\nconst std = @import(\"std\");\n", ".logSourceLoop(" },
    }) |row| {
        const result = try instrument(arena.allocator(), row[0], "file:///unused.zig", true, &.{}, 0);
        try std.testing.expect(std.mem.indexOf(u8, result.generated.?, row[1]) != null);
    }
}

test "a name in quotes is written as it is and read without them" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const letters: [300]u8 = @splat('n');
    const long: []const u8 = &letters;
    const source = try std.fmt.allocPrintSentinel(
        arena.allocator(),
        "pub fn main() void {{\n    var @\"a \\\"b\\\"\": u8 = 1;\n    @\"a \\\"b\\\"\" = 2;\n    const {s}: u8 = 3;\n    _ = {s};\n}}\n",
        .{ long, long },
        0,
    );
    const result = try instrument(arena.allocator(), source, "file:///names.zig", true, &.{}, 0);
    try std.testing.expectEqualStrings("a \"b\"", result.probes[0].name);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, result.generated.?, ", @\"a \\\"b\\\"\", .{"));
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, result.generated.?, ".name = \"a \\\"b\\\"\" }"));
    const named = try std.fmt.allocPrint(arena.allocator(), ".name = \"{s}\"", .{long});
    try std.testing.expect(std.mem.indexOf(u8, result.generated.?, named) != null);
}
