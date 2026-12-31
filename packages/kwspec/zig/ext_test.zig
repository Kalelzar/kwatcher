// This file is part of the kwatcher project.
//
// Copyright (C) 2025-2026 Borislav Atanasov
//
// This program is free software: you can redistribute it and/or modify it
// under the terms of the GNU General Public License as published by the Free
// Software Foundation, version 3 of the License only.
//
// This program is distributed in the hope that it will be useful, but WITHOUT
// ANY WARRANTY; without even the implied warranty of MERCHANTABILITY or
// FITNESS FOR A PARTICULAR PURPOSE. See the GNU General Public License for
// more details.
//
// You should have received a copy of the GNU General Public License along
// with this program. If not, see <https://www.gnu.org/licenses/>.

//! Runs the fixtures of kwspec's compiler extension (test/ext-fixtures/):
//!
//!   ext_test DFL SUT     (in the package's directory)
//!
//! - its package, which depends on kwspec by path, builds, and a second
//!   build makes no project compiler; its specs pass and fail against the
//!   SUT as the defuns they stand for would;
//! - `checks/`: a `kwspec:check` calls each function in it once, and tells
//!   the host where each subexpression is written;
//! - `invariants/`, a package too: its specs hold its suite's invariants, or
//!   break the ones they must; with `--all` each spec runs, those after one
//!   that is wrong too, and one that uses a spec that failed is `blocked`,
//!   also when the file has its specs the other way round (`reversed`);
//! - `provider/`, a package too: its specs verify contracts, on either of two
//!   channels, in states that are no specs of its suite;
//! - `records/`, a package too, and its copy with another form, type and lock:
//!   which contracts `--record` writes to kwspec.verified, and with which
//!   identities;
//! - `audiences/`, a package with an integration suite, and copies of it that
//!   are a visible suite or a hold-out suite: what `--report` writes for the
//!   gate and for the implementer;
//! - the first two packages again, optimized: what such a harness does not know of an
//!   error a body raised, its report does not say;
//! - test/schema-fixtures/, compiled by Zettel's extension besides: specs
//!   take the versions of schemas;
//! - `lowering/`: a defspec and the defun it stands for are the same Zig;
//! - `later/`: each form that waits is given the `on`s that come after it;
//! - `identity/`: the hash of a contract is that of its form as printed,
//!   with line ends of both kinds;
//! - `diff/`: a program that prints values as a report does and compares them
//!   with `kwspec:diff` writes what its expected.txt has; `names/`, whose
//!   types it compares too, compiles without it;
//! - `refused/`: each program, a file or a directory of them, has the errors
//!   its `;! TEXT` comments say, each on its line, and no other; and the
//!   same diagnostics with the analysis cache off, empty and filled;
//! - `second-suite/`, a package with a suite that depends on test/sut-specs,
//!   does not build: a program is one suite, and that is its one error.

const std = @import("std");

const fixtures = "test/ext-fixtures";
/// Where the test writes: beside its own build's cache, which git ignores.
const work = "zig/.zig-cache/ext_test";

const Runner = struct {
    arena: std.mem.Allocator,
    io: std.Io,
    dfl: []const u8,
    /// The project compiler with kwspec's extension, and its options.
    compiler: []const []const u8 = &.{},
    failures: usize = 0,

    fn run(r: *Runner, argv: []const []const u8, cwd: []const u8) !std.process.RunResult {
        return std.process.run(r.arena, r.io, .{ .argv = argv, .cwd = .{ .path = cwd } });
    }

    fn wrong(r: *Runner, comptime fmt: []const u8, args: anytype) void {
        r.failures += 1;
        std.debug.print("ext_test: " ++ fmt ++ "\n", args);
    }

    fn expect(r: *Runner, name: []const u8, text: []const u8, wanted: []const u8) void {
        if (std.mem.find(u8, text, wanted) == null) r.wrong("{s}: no \"{s}\" in\n{s}", .{ name, wanted, text });
    }

    fn read(r: *Runner, path: []const u8) ![]const u8 {
        return std.Io.Dir.cwd().readFileAlloc(r.io, path, r.arena, .unlimited);
    }

    /// Compile kwspec's sources with `file`, in the package's directory.
    fn compile(r: *Runner, options: []const []const u8, file: []const u8) !std.process.RunResult {
        return r.run(try std.mem.concat(r.arena, []const u8, &.{ r.compiler, options, &.{ "--library", "src", file } }), ".");
    }
};

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 3) {
        std.debug.print("usage: ext_test DFL SUT\n", .{});
        return 2;
    }
    var r: Runner = .{ .arena = arena, .io = init.io, .dfl = args[1] };
    const cwd = std.Io.Dir.cwd();
    try cwd.deleteTree(init.io, work);
    try cwd.createDirPath(init.io, work);

    try specs(&r, try build(&r, fixtures, "fixtures", &.{}) orelse return 1, args[2]);
    try invariants(&r, try build(&r, fixtures ++ "/invariants", "invariants", &.{}) orelse return 1, args[2]);
    try provider(&r, try build(&r, fixtures ++ "/provider", "provider", &.{}) orelse return 1, args[2]);
    try records(&r, args[2]);
    try audiences(&r, args[2]);
    try optimized(&r, args[2]);
    try schemas(&r, args[2]);
    try secondSuite(&r);

    const found = try r.run(&.{ r.dfl, "compiler" }, ".");
    if (!found.term.success()) {
        std.debug.print("ext_test: dfl compiler fails:\n{s}\n", .{found.stderr});
        return 1;
    }
    var command: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.tokenizeAny(u8, found.stdout, "\r\n");
    while (lines.next()) |line| try command.append(arena, line);
    r.compiler = command.items;

    try lowering(&r);
    try once(&r);
    try laterOns(&r);
    try identity(&r);
    try differences(&r);
    const refusals = try refused(&r);

    if (r.failures > 0) {
        std.debug.print("ext_test: {d} failures\n", .{r.failures});
        return 1;
    }
    std.debug.print("ext_test: the fixtures' specs ran as they must, a defspec is its defun, kwspec:diff says where values differ, and {d} programs were refused\n", .{refusals});
    return 0;
}

/// Build the package in `package` with `options`, twice; its harness, the
/// executable `name`, or null when it does not build.
fn build(r: *Runner, package: []const u8, name: []const u8, options: []const []const u8) !?[]const u8 {
    var harness: []const u8 = "";
    for (0..2) |i| {
        const built = try r.run(try std.mem.concat(r.arena, []const u8, &.{ &.{ r.dfl, "build" }, options }), package);
        const said = try r.arena.print("executable '{s}' (", .{name});
        const at = std.mem.find(u8, built.stderr, said);
        if (!built.term.success() or at == null) {
            std.debug.print("ext_test: dfl build of {s} fails:\n{s}\n", .{ package, built.stderr });
            return null;
        }
        const dir = std.mem.cutScalar(u8, built.stderr[at.? + said.len ..], ')').?[0];
        harness = try r.arena.print("{s}/{s}/zig-out/bin/{s}{s}", .{ package, dir, name, @import("builtin").target.exeFileExt() });
        if (i > 0 and std.mem.find(u8, built.stderr, "building the project compiler") != null)
            r.wrong("a second dfl build makes a project compiler again:\n{s}", .{built.stderr});
    }
    return harness;
}

/// Run the specs of src/.
fn specs(r: *Runner, harness: []const u8, sut: []const u8) !void {
    for ([_][]const u8{ "order-is-priced", "a-spec-in-a-spec", "payloads-differ", "asks-and-replies", "functions-named-as-forms", "a-channel-needs-no-upstream", "the-suite-config", "a-spec-config-wins", "a-struct-in-config", "values-are-written", "calls-its-case", "waits-by-other-names", "waits-by-known-values", "checks-hold", "check-leaves-out-an-operand", "checks-of-what-a-call-may-leave-out", "checks-of-a-nil-that-is-there", "contract-binds-a-body", "contract-matches-a-query", "contract-holds-to-defaults", "contract-binds-each-part", "contract-checks-a-response", "contract-generates-its-messages", "contract-has-an-identity", "contract-reads-nil-as-its-builder", "contract-answers-by-its-seed", "contract-has-no-answer", "contract-answers-an-order", "contract-answers-by-each-parameter", "contract-binds-a-publish", "contract-generates-its-publishes", "contract-answers-a-publish" }) |spec| {
        const got = try r.run(&.{ harness, "--spec", spec, "--sut", sut }, ".");
        if (!std.meta.eql(got.term, .{ .exited = 0 })) r.wrong("{s}: {f}\n{s}", .{ spec, got.term, got.stderr });
        r.expect(spec, got.stderr, try r.arena.print("spec {s}: passed\n", .{spec}));
    }
    // The spec is wrong, not the SUT: that is all the harness says, once.
    const orders = try r.read(fixtures ++ "/src/orders.dfl");
    for ([_]struct { spec: []const u8, says: []const u8, form: ?[]const u8 = null }{
        .{ .spec = "a-config-that-raises", .says = "harness error: the CONFIG of the spec 'a-config-that-raises' raised an error\n" },
        .{ .spec = "sends-nowhere", .says = "harness error: the spec 'sends-nowhere': the suite has no channel nowhere\n", .form = "(kwspec:send nowhere " },
        .{ .spec = "uses-what-sends-nowhere", .says = "harness error: the spec 'uses-what-sends-nowhere': the suite has no channel nowhere\n", .form = "(kwspec:send nowhere " },
        .{ .spec = "answers-amqp", .says = "harness error: the spec 'answers-amqp': channel amqp is amqp, which takes no `respond`\n", .form = "(kwspec:on amqp " },
        .{ .spec = "requests-on-amqp", .says = "harness error: the spec 'requests-on-amqp': channel amqp is amqp, which takes no such message\n", .form = "(kwspec:send amqp " },
    }) |case| {
        const got = try r.run(&.{ harness, "--spec", case.spec, "--sut", sut }, ".");
        if (!std.meta.eql(got.term, .{ .exited = 3 })) r.wrong("{s}: {f}\n{s}", .{ case.spec, got.term, got.stderr });
        const at = if (case.form) |form| try r.arena.print("at src/orders.dfl:{d}: ({s}", .{ lineOf(orders, std.mem.find(u8, orders, form).?), form["(kwspec:".len..] }) else "";
        if (!std.mem.startsWith(u8, got.stderr, try r.arena.print("{s}{s}", .{ case.says, at })) or
            std.mem.countScalar(u8, got.stderr, '\n') != @as(usize, if (case.form == null) 1 else 2))
            r.wrong("{s}: the harness does not say\n{s}{s}but\n{s}", .{ case.spec, case.says, at, got.stderr });
    }
    // So is one whose handler has no answer of its contract (§13.3).
    const contracts = try r.read(fixtures ++ "/src/contracts.dfl");
    const narrow = "no answer by the contract `asks-for-too-much`: none of 100 values generated satisfies its PREDICATE:\n" ++
        "    (response http (http:status 200) price (= (.price it) 3000000019))\n  seed 7\n";
    for ([_]struct { spec: []const u8, says: []const u8, form: []const u8, channel: []const u8 = "http-client" }{
        .{ .spec = "answers-against-the-contract", .form = "(contract never-gives-it-away :respond (make-price :price (* price 0))))", .says = "no answer by the contract `never-gives-it-away`: the value of its `:respond` breaks it:\n" ++
            "    (response http (http:status 200) price (> (.price it) 0))\n  it is\n    200 {\"price\":0}\n" ++
            "  case 1 of 4\n    price = 0\n  seed 7\n" },
        .{ .spec = "answers-with-no-value", .form = "(contract is-asked-for :respond (+| u32 qty 51)))", .says = "no answer by the contract `is-asked-for`: its `:respond` raised an error, or its value is not of the TYPE:\n" ++
            "    (response http (http:status 200) (or small-qty nil))\n" ++
            "  case 1 of 4\n    qty = 0\n  seed 7\n" },
        .{ .spec = "answers-by-too-much", .form = "(contract asks-for-too-much))", .says = narrow },
        // A reply has no status.
        .{ .spec = "replies-against-the-contract", .channel = "amqp", .form = "(contract tells-the-stock :respond (make-stock :item (.item ask) :left 5)))", .says = "no answer by the contract `tells-the-stock`: the value of its `:respond` breaks it:\n" ++
            "    (response amqp stock (< (.left it) 5))\n  it is\n    {\"item\":\"mug\",\"left\":5}\n" },
        .{ .spec = "uses-what-is-against-it", .form = "(contract asks-for-too-much))", .says = narrow },
    }) |case| {
        const got = try r.run(&.{ harness, "--spec", case.spec, "--seed", "7", "--sut", sut }, ".");
        const wanted = try r.arena.print("harness error: the spec '{s}': {s}at src/contracts.dfl:{d}: (on {s} {s}\n", .{ case.spec, case.says, lineOf(contracts, std.mem.find(u8, contracts, case.form).?), case.channel, case.form });
        if (!std.meta.eql(got.term, .{ .exited = 3 }) or !std.mem.eql(u8, got.stderr, wanted)) r.wrong("{s}: {f}: the harness does not say\n{s}but\n{s}", .{ case.spec, got.term, wanted, got.stderr });
    }
    {
        const spec = "closed-at-the-end";
        const got = try r.run(&.{ harness, "--spec", spec, "--sut", sut }, ".");
        if (!std.meta.eql(got.term, .{ .exited = 1 })) r.wrong("{s}: {f}\n{s}", .{ spec, got.term, got.stderr });
        r.expect(spec, got.stderr, "spec closed-at-the-end: failed: closed-violation\n");
        r.expect(spec, got.stderr, "1 records on amqp were matched by no on and no await");
        // The place of the defspec, and that of the form as written.
        const source = try r.read(fixtures ++ "/src/orders.dfl");
        const defspec = std.mem.find(u8, source, "(defspec " ++ spec).?;
        r.expect(spec, got.stderr, try r.arena.print("\n  defspec at src/orders.dfl:{d}\n", .{std.mem.countScalar(u8, source[0..defspec], '\n') + 1}));
        const form = std.mem.findPos(u8, source, defspec, "(kwspec:closed ").?;
        const line = std.mem.countScalar(u8, source[0..form], '\n') + 1;
        r.expect(spec, got.stderr, try r.arena.print("\nat src/orders.dfl:{d}: (closed amqp)\n", .{line}));
    }
    // The end of each report of src/checks.dfl, after the form's line.
    for ([_]struct { spec: []const u8, says: []const u8 }{
        .{ .spec = "check-shows-arguments", .says = "  (= (concat (.name (.client order)) \"é\" (format \"~D\" (+% u8 1 (length (.tags order))))) (.item order))\n" ++
            "     |       |      |        |           |            |        |       |      |          |      |\n" ++
            "     |       |      |        |           |            |        |       |      |          |      #S(kwspec-fixtures:checks:purchase :item \"mug\" :client #S(kwspec-fixtures:checks:client :name \"ann\" :age nil) :tags (\"é\"))\n" ++
            "     |       |      |        |           |            |        |       |      |          \"mug\"\n" ++
            "     |       |      |        |           |            |        |       |      #S(kwspec-fixtures:checks:purchase :item \"mug\" :client #S(kwspec-fixtures:checks:client :name \"ann\" :age nil) :tags (\"é\"))\n" ++
            "     |       |      |        |           |            |        |       (\"é\")\n" ++
            "     |       |      |        |           |            |        1\n" ++
            "     |       |      |        |           |            2\n" ++
            "     |       |      |        |           \"2\"\n" ++
            "     |       |      |        #S(kwspec-fixtures:checks:purchase :item \"mug\" :client #S(kwspec-fixtures:checks:client :name \"ann\" :age nil) :tags (\"é\"))\n" ++
            "     |       |      #S(kwspec-fixtures:checks:client :name \"ann\" :age nil)\n" ++
            "     |       \"ann\"\n" ++
            "     \"anné2\"\n" },
        .{ .spec = "check-shows-values-as-they-were", .says = "  (= (digits n (progn (setf n 1) 0) n (logand n 3)) 0)\n" ++
            "     |       | |                    | |       |\n" ++
            "     |       | |                    | |       1\n" ++
            "     |       | |                    | 1\n" ++
            "     |       | |                    1\n" ++
            "     |       | 0\n" ++
            "     |       6\n" ++
            "     6011\n" },
        .{ .spec = "check-shows-operands-as-they-were", .says = "  (= n (progn (setf n 1) n))\n" ++
            "     | |\n" ++
            "     | 1\n" ++
            "     6\n" },
        .{ .spec = "check-shows-lines-as-one", .says = "  (= (concat (guarded (parts-of \"a,b\")) \"!\") (guarded (no-parts)))\n" ++
            "     |       |        |                      |        |\n" ++
            "     |       |        |                      |        nil\n" ++
            "     |       |        |                      \"\"\n" ++
            "     |       |        (\"a\" \"b\")\n" ++
            "     |       \"a\"\n" ++
            "     \"a!\"\n" },
        .{ .spec = "check-shows-a-form-whole", .says = "  (= (if (= (length none) 0) 1 2) (length none))\n" ++
            "     |                            |       |\n" ++
            "     |                            |       nil\n" ++
            "     |                            0\n" ++
            "     1\n" },
        .{ .spec = "check-shows-what-is-printed", .says = "  (= (funcall (.f h) (.n h)) (* 2 3))\n" ++
            "     |               |       |\n" ++
            "     |               |       6\n" ++
            "     |               3\n" ++
            "     4\n" },
        .{ .spec = "check-shows-arithmetic-of-literals", .says = "  (= half (* 0.25 (+ 1 2)))\n" ++
            "     |    |       |\n" ++
            "     |    |       3\n" ++
            "     |    0.75\n" ++
            "     0.5\n" },
        .{ .spec = "check-shows-a-difference", .says = "  (= order (purchase-of \"bob\" (.tags order)))\n" ++
            "     |     |                  |      |\n" ++
            "     |     |                  |      #S(kwspec-fixtures:checks:purchase :item \"mug\" :client #S(kwspec-fixtures:checks:client :name \"ann\" :age nil) :tags (\"x\"))\n" ++
            "     |     |                  (\"x\")\n" ++
            "     |     #S(kwspec-fixtures:checks:purchase :item \"mug\" :client #S(kwspec-fixtures:checks:client :name \"bob\" :age nil) :tags (\"x\"))\n" ++
            "     #S(kwspec-fixtures:checks:purchase :item \"mug\" :client #S(kwspec-fixtures:checks:client :name \"ann\" :age nil) :tags (\"x\"))\n" ++
            "  the two differ:\n" ++
            "    .client.name: \"ann\" ≠ \"bob\"\n" },
        .{ .spec = "check-shows-a-difference-from-one-that-may-be-nil", .says = "  (= (purchase-unless-9 1) (purchase-of \"bob\" (parts-of \"x\")))\n" ++
            "     |                     |                  |\n" ++
            "     |                     |                  (\"x\")\n" ++
            "     |                     #S(kwspec-fixtures:checks:purchase :item \"mug\" :client #S(kwspec-fixtures:checks:client :name \"bob\" :age nil) :tags (\"x\"))\n" ++
            "     #S(kwspec-fixtures:checks:purchase :item \"mug\" :client #S(kwspec-fixtures:checks:client :name \"ann\" :age nil) :tags (\"x\"))\n" ++
            "  the two differ:\n" ++
            "    .client.name: \"ann\" ≠ \"bob\"\n" },
        .{ .spec = "check-shows-what-an-equal-computed", .says = "  (= (progn (setf n 1) n) (nil-for-9 (more-of n)))\n" ++
            "                          |          |        |\n" ++
            "                          |          |        6\n" ++
            "                          |          9\n" ++
            "                          nil\n" },
        .{ .spec = "check-shows-a-struct-that-is-nil", .says = "  (= (purchase-of \"bob\" (no-parts)) (purchase-unless-9 9))\n" ++
            "                                    |\n" ++
            "                                    nil\n" },
        .{ .spec = "check-shows-what-is-not-nil", .says = "  (= (purchase-of \"ann\" (no-parts)) nil)\n" },
        .{ .spec = "check-shows-an-optional", .says = "  (= x nil)\n" ++
            "     |\n" ++
            "     17\n" },
        .{ .spec = "check-shows-a-keyword", .says = "  (= x nil)\n" ++
            "     |\n" ++
            "     17\n" },
        .{ .spec = "check-shows-a-difference-from-an-optional", .says = "  (= order (purchase-of \"bob\" (parts-of \"x\")))\n" ++
            "     |     |                  |\n" ++
            "     |     |                  (\"x\")\n" ++
            "     |     #S(kwspec-fixtures:checks:purchase :item \"mug\" :client #S(kwspec-fixtures:checks:client :name \"bob\" :age nil) :tags (\"x\"))\n" ++
            "     #S(kwspec-fixtures:checks:purchase :item \"mug\" :client #S(kwspec-fixtures:checks:client :name \"ann\" :age nil) :tags (\"x\"))\n" ++
            "  the two differ:\n" ++
            "    .client.name: \"ann\" ≠ \"bob\"\n" },
        .{ .spec = "check-shows-a-difference-from-a-keyword", .says = "  (= (purchase-of \"bob\" (parts-of \"x\")) order)\n" ++
            "     |                  |               |\n" ++
            "     |                  |               #S(kwspec-fixtures:checks:purchase :item \"mug\" :client #S(kwspec-fixtures:checks:client :name \"ann\" :age nil) :tags (\"x\"))\n" ++
            "     |                  (\"x\")\n" ++
            "     #S(kwspec-fixtures:checks:purchase :item \"mug\" :client #S(kwspec-fixtures:checks:client :name \"bob\" :age nil) :tags (\"x\"))\n" ++
            "  the two differ:\n" ++
            "    .client.name: \"bob\" ≠ \"ann\"\n" },
        .{ .spec = "check-shows-an-optional-left-out", .says = "  (= order (purchase-of \"bob\" (parts-of \"x\")))\n" ++
            "     |\n" ++
            "     nil\n" },
        .{ .spec = "check-shows-a-keyword-left-out", .says = "  (= (purchase-of \"bob\" (parts-of \"x\")) order)\n" ++
            "                                        |\n" ++
            "                                        nil\n" },
        .{ .spec = "check-shows-a-nil-that-is-there", .says = "  (= order (purchase-of \"bob\" (parts-of \"x\")))\n" ++
            "     |     |                  |\n" ++
            "     |     |                  (\"x\")\n" ++
            "     |     #S(kwspec-fixtures:checks:purchase :item \"mug\" :client #S(kwspec-fixtures:checks:client :name \"bob\" :age nil) :tags (\"x\"))\n" ++
            "     nil\n" ++
            "  the two differ:\n" ++
            "    nil ≠ #S(kwspec-fixtures:checks:purchase :item \"mug\" :client #S(kwspec-fixtures:checks:client :name \"bob\" :age nil) :tags (\"x\"))\n" },
        .{ .spec = "check-shows-a-nil-that-is-left-out", .says = "  (= order (purchase-of \"bob\" (parts-of \"x\")))\n" ++
            "     |\n" ++
            "     nil\n" },
        .{ .spec = "check-shows-a-first-that-is-nil", .says = "  (= (first-is-nil) (purchase-of \"bob\" (parts-of \"x\")))\n" ++
            "     |              |                  |\n" ++
            "     |              |                  (\"x\")\n" ++
            "     |              #S(kwspec-fixtures:checks:purchase :item \"mug\" :client #S(kwspec-fixtures:checks:client :name \"bob\" :age nil) :tags (\"x\"))\n" ++
            "     nil\n" ++
            "  the two differ:\n" ++
            "    nil ≠ #S(kwspec-fixtures:checks:purchase :item \"mug\" :client #S(kwspec-fixtures:checks:client :name \"bob\" :age nil) :tags (\"x\"))\n" },
        .{ .spec = "check-shows-a-refined-optional", .says = "  (= n nil)\n" ++
            "     |\n" ++
            "     17\n" },
        .{ .spec = "check-shows-an-expression", .says = "  (or (= n 1) (small-p n))\n" },
    }) |case| {
        const got = try r.run(&.{ harness, "--spec", case.spec, "--sut", sut }, ".");
        if (!std.meta.eql(got.term, .{ .exited = 1 })) r.wrong("{s}: {f}\n{s}", .{ case.spec, got.term, got.stderr });
        r.expect(case.spec, got.stderr, try r.arena.print("spec {s}: failed: check\n", .{case.spec}));
        if (!std.mem.endsWith(u8, got.stderr, try r.arena.print(")\n{s}", .{case.says})))
            r.wrong("{s}: the report does not end in\n{s}but is\n{s}", .{ case.spec, case.says, got.stderr });
    }
    try generated(r, harness, sut);
}

/// Run the specs of invariants/, whose suite has invariants: each passes, or
/// breaks the one named.
fn invariants(r: *Runner, harness: []const u8, sut: []const u8) !void {
    const Broken = struct { spec: []const u8, invariant: []const u8, form: []const u8, says: []const u8, inputs: []const u8 = "" };
    const file = "src/invariants.dfl";
    const source = try r.read(fixtures ++ "/invariants/" ++ file);
    for ([_][]const u8{ "order-is-refused", "any-order-is-refused", "no-order", "names-in-a-spec" }) |spec| {
        const got = try r.run(&.{ harness, "--spec", spec, "--sut", sut }, ".");
        if (!std.meta.eql(got.term, .{ .exited = 0 })) r.wrong("{s}: {f}\n{s}", .{ spec, got.term, got.stderr });
        r.expect(spec, got.stderr, try r.arena.print("spec {s}: passed\n", .{spec}));
    }
    for ([_]Broken{
        .{ .spec = "order-is-priced", .invariant = "orders-are-refused", .form = "(kwspec:check ", .says = "  (= (kwspec:http:status raw) 502)\n" ++
            "     |\n" ++
            "     201\n" ++
            "  of the record\n    public response 201 {\"item\":\"mug\",\"qty\":3,\"total\":3750}\n" },
        .{ .spec = "order-then-error", .invariant = "orders-are-refused", .form = "(kwspec:check ", .says = "  (= (kwspec:http:status raw) 502)\n" ++
            "     |\n" ++
            "     201\n" ++
            "  of the record\n    public response 201 {\"item\":\"mug\",\"qty\":1,\"total\":1250}\n" },
        // The count is of the run, not of a window.
        .{ .spec = "four-ticks", .invariant = "no-fourth-heartbeat", .form = "(kwspec:await ", .says = "  1 records of the run match, and 0 may:\n    amqp publish amq.direct/sut.heartbeat {\"n\":4}\n" },
        // The BODY runs for every record: the first two hold.
        .{ .spec = "three-ticks", .invariant = "heartbeats-stay-below-three", .form = "(kwspec:check ", .says = "  (< (.n it) 3)\n" ++
            "     |   |\n" ++
            "     |   #S(kwspec-invariants:beat :n 3)\n" ++
            "     3\n" ++
            "  of the record\n    amqp publish amq.direct/sut.heartbeat {\"n\":3}\n" },
        // Each case is held to them: the first holds.
        .{ .spec = "some-ticks", .invariant = "heartbeats-stay-below-three", .form = "(kwspec:check ", .says = "  (< (.n it) 3)\n" ++
            "     |   |\n" ++
            "     |   #S(kwspec-invariants:beat :n 3)\n" ++
            "     3\n" ++
            "  of the record\n    amqp publish amq.direct/sut.heartbeat {\"n\":3}\n", .inputs = "  case 2 of 10\n    n = 3\n  fully minimal\n" },
        // Of two it raises the same error, but at another place.
        .{ .spec = "orders-of-glasses", .invariant = "no-glass-is-asked-for", .form = "(definvariant ", .says = "  it raised an error that is not the harness's\n", .inputs = "  case 2 of 10\n    qty = 3\n  fully minimal\n" },
        .{ .spec = "order-of-a-cup", .invariant = "no-cup-is-asked-for", .form = "(definvariant ", .says = "  it raised an error that is not the harness's\n" },
    }) |b| {
        const got = try r.run(&.{ harness, "--spec", b.spec, "--seed", "7", "--sut", sut }, ".");
        if (!std.meta.eql(got.term, .{ .exited = 1 })) r.wrong("{s}: {f}\n{s}", .{ b.spec, got.term, got.stderr });
        r.expect(b.spec, got.stderr, try r.arena.print("spec {s}: failed: invariant\n", .{b.spec}));
        const defined = std.mem.find(u8, source, try r.arena.print("(definvariant {s}\n", .{b.invariant})).?;
        const doc = std.mem.cutScalar(u8, source[std.mem.findScalarPos(u8, source, defined, '"').? + 1 ..], '"').?[0];
        r.expect(b.spec, got.stderr, try r.arena.print("  the invariant {s} does not hold, the definvariant at {s}:{d}:\n    {s}\n{s}", .{ b.invariant, file, lineOf(source, defined), doc, b.says }));
        const form = std.mem.findPos(u8, source, defined, b.form).?;
        r.expect(b.spec, got.stderr, try r.arena.print("\n  seed 7\n{s}  failed 10 of 10 re-runs\nat {s}:{d}", .{ b.inputs, file, lineOf(source, form) }));
    }
    // What only an invariant matched is matched by no form of the spec.
    const spec = "heartbeat-left";
    const got = try r.run(&.{ harness, "--spec", spec, "--sut", sut }, ".");
    if (!std.meta.eql(got.term, .{ .exited = 1 })) r.wrong("{s}: {f}\n{s}", .{ spec, got.term, got.stderr });
    r.expect(spec, got.stderr, "spec heartbeat-left: failed: closed-violation\n");

    // Of a suite, 3 comes before 1.
    const all = try r.run(&.{ harness, "--all", "--seed", "7", "--sut", sut }, ".");
    if (!std.meta.eql(all.term, .{ .exited = 3 })) r.wrong("--all: {f}\n{s}", .{ all.term, all.stderr });
    if (!std.mem.eql(u8, all.stdout, "order-is-priced\tfailed invariant\n" ++
        "order-then-error\tfailed invariant\n" ++
        "order-is-refused\tpassed\n" ++
        "no-order\tpassed\n" ++
        "sends-nowhere\tharness error\n" ++
        "names-in-a-spec\tpassed\n" ++
        "three-ticks\tfailed invariant\n" ++
        "some-ticks\tfailed invariant\n" ++
        "any-order-is-refused\tpassed\n" ++
        "four-ticks\tfailed invariant\n" ++
        "order-of-a-cup\tfailed invariant\n" ++
        "orders-of-glasses\tfailed invariant\n" ++
        "heartbeat-left\tfailed closed-violation\n" ++
        // blocked.dfl. What a spec uses may come after it.
        "before-it\tblocked by is-0\n" ++
        "before-it-through-another\tblocked by is-0\n" ++
        "through-one-that-passes\tblocked by is-0\n" ++
        "gives-0\tpassed\n" ++
        "is-0\tfailed check\n" ++
        "after-it\tblocked by is-0\n" ++
        "after-it-through-another\tblocked by is-0\n" ++
        "fails\tfailed check\n" ++
        "uses-two\tblocked by is-0, fails\n" ++
        "comes-first\tpassed\n" ++
        // Negative: what it uses passed by itself, or came to no verdict.
        "fails-only-in-the-use\tfailed precondition\n" ++
        "uses-one-without-a-verdict\tfailed check\n" ++
        "25 specs: 6 passed, 12 failed, 6 blocked, 1 harness error, 0 environment; seed 7\n")) r.wrong("--all says\n{s}{s}", .{ all.stdout, all.stderr });
    r.expect("--all", all.stderr, "harness error: the spec 'sends-nowhere': the suite has no channel nowhere\n");
    // Its own report is what it is without the others.
    r.expect("--all", all.stderr, "spec before-it: failed: precondition\n");
    try reversed(r, all.stdout, sut);
    // One that is blocked has failed, as --must-fail wants. What is between it
    // and what blocks it does not run, and need not.
    const blocked = try r.run(&.{ harness, "--must-fail", "before-it-through-another", "--must-fail", "is-0", "--seed", "7", "--sut", sut }, ".");
    if (!std.meta.eql(blocked.term, .{ .exited = 0 }) or !std.mem.eql(u8, blocked.stdout, "before-it-through-another\tblocked by is-0\n" ++
        "must-fail before-it-through-another: ok\n" ++
        "is-0\tfailed check\n" ++
        "must-fail is-0: ok\n" ++
        "2 specs: 0 passed, 1 failed, 1 blocked, 0 harness error, 0 environment; seed 7\n")) r.wrong("--must-fail of a blocked one: {f}\n{s}{s}", .{ blocked.term, blocked.stdout, blocked.stderr });
    // Negative: what did not run blocks nothing.
    const alone = try r.run(&.{ harness, "--must-fail", "before-it", "--must-fail", "fails", "--seed", "7", "--sut", sut }, ".");
    if (!std.meta.eql(alone.term, .{ .exited = 0 }) or !std.mem.eql(u8, alone.stdout, "before-it\tfailed precondition\n" ++
        "must-fail before-it: ok\n" ++
        "fails\tfailed check\n" ++
        "must-fail fails: ok\n" ++
        "2 specs: 0 passed, 2 failed, 0 blocked, 0 harness error, 0 environment; seed 7\n")) r.wrong("--must-fail without what it uses: {f}\n{s}{s}", .{ alone.term, alone.stdout, alone.stderr });
    // A spec that is wrong does not fail as --must-fail wants: 3, not 0 or 1.
    const gate = try r.run(&.{ harness, "--must-fail", "sends-nowhere", "--must-fail", "order-is-refused", "--must-fail", "order-is-priced", "--seed", "7", "--sut", sut }, ".");
    if (!std.meta.eql(gate.term, .{ .exited = 3 })) r.wrong("--must-fail: {f}\n{s}", .{ gate.term, gate.stderr });
    if (!std.mem.eql(u8, gate.stdout, "order-is-priced\tfailed invariant\n" ++
        "must-fail order-is-priced: ok\n" ++
        "order-is-refused\tpassed\n" ++
        "must-fail order-is-refused: does not fail on the unmodified app (passed)\n" ++
        "sends-nowhere\tharness error\n" ++
        "must-fail sends-nowhere: does not fail on the unmodified app (harness error)\n" ++
        "3 specs: 1 passed, 1 failed, 0 blocked, 1 harness error, 0 environment; seed 7\n")) r.wrong("--must-fail says\n{s}{s}", .{ gate.stdout, gate.stderr });
    // A docstring is on one line, whatever it has.
    const list = try r.run(&.{ harness, "--list" }, ".");
    if (!std.meta.eql(list.term, .{ .exited = 0 })) r.wrong("--list: {f}\n{s}", .{ list.term, list.stderr });
    const nowhere = std.mem.find(u8, source, "(defspec sends-nowhere ").?;
    r.expect("--list", list.stdout, try r.arena.print("\nsends-nowhere\t{s}:{d}\tIs wrong itself: a harness error.\n", .{ file, lineOf(source, nowhere) }));
}

/// Run the suite of provider/, whose specs verify contracts (§13.3). What a
/// state uses is its spec's: the CONFIG, which takes what the `verify` gives,
/// the inputs, and what blocks it.
fn provider(r: *Runner, harness: []const u8, sut: []const u8) !void {
    const all = try r.run(&.{ harness, "--all", "--seed", "7", "--sut", sut }, ".");
    if (!std.meta.eql(all.term, .{ .exited = 1 }) or !std.mem.eql(u8, all.stdout, "times-out\tfailed check\n" ++
        "verifies-on-admin\tpassed\n" ++
        "verifies-on-public\tpassed\n" ++
        "verifies-each\tpassed\n" ++
        "verifies-in-a-configured-state\tpassed\n" ++
        "verifies-in-a-state\tpassed\n" ++
        "verifies-what-is-not-exported\tpassed\n" ++
        "verifies-in-a-used\tpassed\n" ++
        "uses-what-verifies\tpassed\n" ++
        "state-shows-values\tfailed precondition\n" ++
        "inputs-of-a-state\tblocked by times-out\n" ++
        "configures-by-a-literal\tpassed\n" ++
        "configures-by-an-argument\tpassed\n" ++
        "configures-through-a-state\tpassed\n" ++
        "configures-through-a-used\tpassed\n" ++
        "15 specs: 12 passed, 2 failed, 1 blocked, 0 harness error, 0 environment; seed 7\n")) r.wrong("provider: {f}\n{s}{s}", .{ all.term, all.stdout, all.stderr });
    r.expect("state-shows-values", all.stderr, "\n  precondition failed: `upstream-asks`: check\n");
    r.expect("state-shows-values", all.stderr, ": (verify is-asked-too-much :channel public)\n  (= path \"/price\")\n     |\n     \"/prices\"\n");
    r.expect("inputs-of-a-state", all.stderr, "\n    gives-up.o = #S(kwspec-provider:shared:order :item \"\" :qty 1)\n" ++
        "    upstream-is-slow.times-out.extra = 1\n  shrunk from\n");
}

/// A harness that `--record`s in the directory of its package, `package`.
const Recorder = struct {
    r: *Runner,
    package: []const u8,
    /// Absolute, as is the harness's path.
    sut: []const u8,

    const file = "kwspec.verified";
    /// All specs, of which those that fail must: the run passes.
    const all: []const []const u8 = &.{ "--all", "--must-fail", "breaks-its-contract", "--must-fail", "fails-after-it" };

    fn path(p: Recorder, name: []const u8) ![]const u8 {
        return p.r.arena.print("{s}/{s}", .{ p.package, name });
    }

    fn write(p: Recorder, name: []const u8, text: []const u8) !void {
        try std.Io.Dir.cwd().writeFile(p.r.io, .{ .sub_path = try p.path(name), .data = text });
    }

    /// The records, "" when there is no file.
    fn records_(p: Recorder) ![]const u8 {
        return p.r.read(try p.path(file)) catch |err| if (err == error.FileNotFound) "" else err;
    }

    fn harnessOf(p: Recorder, name: []const u8) !?[]const u8 {
        const harness = try build(p.r, p.package, name, &.{}) orelse return null;
        return try std.Io.Dir.cwd().realPathFileAlloc(p.r.io, harness, p.r.arena);
    }

    /// Run `harness` with `--record`, which must exit with `status`; what it
    /// says on the standard error.
    fn run(p: Recorder, harness: []const u8, options: []const []const u8, status: u8) ![]const u8 {
        const got = try p.r.run(try std.mem.concat(p.r.arena, []const u8, &.{ &.{ harness, "--record", "--sut", p.sut }, options }), p.package);
        if (!std.meta.eql(got.term, .{ .exited = status })) p.r.wrong("--record {s}: {f}, not {d}\n{s}{s}", .{ options[0], got.term, status, got.stdout, got.stderr });
        return got.stderr;
    }

    /// The file must be `wanted`.
    fn expect(p: Recorder, when: []const u8, wanted: []const u8) !void {
        const got = try p.records_();
        if (!std.mem.eql(u8, got, wanted)) p.r.wrong("--record, {s}: " ++ file ++ " is\n{s}not\n{s}", .{ when, got, wanted });
    }

    /// What the file is with a record of each contract that expected.txt has
    /// with its identity, the lines `NAME<TAB>CONTRACT-ID`.
    fn expected(p: Recorder, lines: []const u8, day: []const u8) ![]const u8 {
        // As host/kwspec/verified.zig says it.
        const lock = try std.mem.replaceOwned(u8, p.r.arena, try p.r.read(try p.path("pkgdfl.lock")), "\r", "");
        const of_package = std.mem.cut(u8, lock, "(lockfile 4 :package ").?[1];
        const by = try blake3(p.r, try p.r.arena.print("kwspec provider 1\n{s}\n{s}\n{s}\n", .{
            try blake3(p.r, try p.r.read(p.sut)), std.mem.cutScalar(u8, of_package, ')').?[0], try blake3(p.r, lock),
        }));
        var out: std.ArrayList(u8) = .empty;
        var each = std.mem.tokenizeAny(u8, lines, "\r\n");
        while (each.next()) |line| try out.print(p.r.arena, "{s}\t{s}\tpassed\t{s}\n", .{ line, by, day });
        return out.items;
    }

    /// The identities that the records of the contract `name` have.
    fn identities(p: Recorder, name: []const u8) !std.StringArrayHashMapUnmanaged(void) {
        var out: std.StringArrayHashMapUnmanaged(void) = .empty;
        var lines = std.mem.tokenizeScalar(u8, try p.records_(), '\n');
        while (lines.next()) |line| {
            var parts = std.mem.splitScalar(u8, line, '\t');
            if (std.mem.eql(u8, std.mem.cutScalarLast(u8, parts.first(), ':').?[1], name)) try out.put(p.r.arena, parts.next().?, {});
        }
        return out;
    }
};

fn blake3(r: *Runner, text: []const u8) ![]const u8 {
    var digest: [std.crypto.hash.Blake3.digest_length]u8 = undefined;
    std.crypto.hash.Blake3.hash(text, &digest, .{});
    return r.arena.print("{x}", .{&digest});
}

/// Today, as a record has it.
fn today(r: *Runner) ![]const u8 {
    const now = std.Io.Timestamp.now(r.io, .real).toSeconds();
    const year_day = (std.time.epoch.EpochSeconds{ .secs = @intCast(now) }).getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    return r.arena.print("{d}-{d:0>2}-{d:0>2}", .{ year_day.year, month_day.month.numeric(), month_day.day_index + 1 });
}

/// Run a copy of records/ with `--record` (§13.5): expected.txt has the
/// identities of the contracts it verifies, which are the same on every
/// platform. Of the others one is broken by a spec that must fail, and one is
/// verified by such a spec alone.
fn records(r: *Runner, sut: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    const from = fixtures ++ "/records/";
    // As deep as records/, whose package.dfl names its dependencies by their
    // relative paths.
    const p: Recorder = .{ .r = r, .package = "zig/.zig-cache/records", .sut = try cwd.realPathFileAlloc(r.io, sut, r.arena) };
    try cwd.createDirPath(r.io, try p.path("shop/src"));
    try cwd.createDirPath(r.io, try p.path("src"));
    for ([_][]const u8{ "package.dfl", "pkgdfl.lock", "src/records.dfl", "shop/package.dfl", "shop/src/shop.dfl", "shop/src/units.dfl" }) |name|
        try p.write(name, try r.read(try std.mem.concat(r.arena, u8, &.{ from, name })));
    cwd.deleteFile(r.io, try p.path(Recorder.file)) catch |err| if (err != error.FileNotFound) return err;
    const lines = try r.read(from ++ "expected.txt");
    const harness = try p.harnessOf("records") orelse return r.wrong("records: no harness", .{});

    // A run that fails records nothing, though some of its specs pass.
    _ = try p.run(harness, &.{"--all"}, 1);
    try p.expect("a run that fails", "");
    const before = try today(r);
    const said = try p.run(harness, Recorder.all, 0);
    r.expect("--record", said, "\nharness: --record: 4 contracts verified\n");
    const day = if (std.mem.endsWith(u8, try p.records_(), try r.arena.print("{s}\n", .{before}))) before else try today(r);
    try p.expect("the first run", try p.expected(lines, day));

    // The records stay to the byte, their day and line ends too, in a run that
    // verifies the same, one that verifies one of them, one that fails, and
    // one that comes to no verdict.
    const older = try std.mem.replaceOwned(u8, r.arena, try p.expected(lines, "2020-02-29"), "\n", "\r\n");
    try p.write(Recorder.file, older);
    _ = try p.run(harness, Recorder.all, 0);
    try p.expect("a second run", older);
    r.expect("--record --spec", try p.run(harness, &.{ "--spec", "prices-lines" }, 0), "harness: --record: 1 contracts verified\n");
    try p.expect("one spec", older);
    _ = try p.run(harness, &.{"--all"}, 1);
    _ = try p.run(harness, &.{ "--spec", "breaks-its-contract" }, 1);
    try p.expect("a second run that fails", older);
    const nowhere = try r.run(&.{ harness, "--all", "--record", "--sut", "no-such-sut" }, p.package);
    if (!std.meta.eql(nowhere.term, .{ .exited = 3 }) or !std.mem.eql(u8, nowhere.stderr, "environment: the SUT no-such-sut cannot be read, FileNotFound\n")) r.wrong("--record without a SUT: {f}\n{s}", .{ nowhere.term, nowhere.stderr });
    try p.expect("no SUT", older);
    // Without the option nothing is recorded, and nothing said of it.
    try p.write(Recorder.file, "");
    const without = try r.run(&.{ harness, "--spec", "prices-lines", "--sut", p.sut }, p.package);
    if (!std.meta.eql(without.term, .{ .exited = 0 }) or std.mem.find(u8, without.stderr, "record") != null) r.wrong("without --record: {f}\n{s}", .{ without.term, without.stderr });
    try p.expect("without the option", "");

    // Where no record can be written no spec runs.
    for ([_]struct { package: []const u8, has: []const u8, says: []const u8 }{
        .{ .package = p.package, .has = "<<<<<<< ours\n", .says = "harness error: --record: line 1 of kwspec.verified is no record\n" },
        .{ .package = ".", .has = "", .says = "harness error: --record: the pkgdfl.lock here is that of the package kwspec, and the suite is in the module kwspec-records: run the harness in the directory of its package\n" },
        .{ .package = work, .has = "", .says = "harness error: --record: pkgdfl.lock cannot be read, FileNotFound: run the harness in the directory of its package\n" },
    }) |case| {
        try p.write(Recorder.file, case.has);
        const reports_ = try r.arena.print("{s}/{s}/record-reports", .{ try cwd.realPathFileAlloc(r.io, ".", r.arena), work });
        const got = try r.run(&.{ harness, "--all", "--record", "--sut", p.sut, "--report", reports_ }, case.package);
        if (!std.meta.eql(got.term, .{ .exited = 3 }) or got.stdout.len > 0 or !std.mem.eql(u8, got.stderr, case.says)) r.wrong("--record in {s}: {f}\n{s}{s}not\n{s}", .{ case.package, got.term, got.stdout, got.stderr, case.says });
        const gate, _ = try reports(r, reports_);
        if (!std.mem.eql(u8, gate, case.says)) r.wrong("--record in {s}: gate.txt is\n{s}", .{ case.package, gate });
        try p.expect("what cannot be added to", case.has);
    }
    if (cwd.access(r.io, Recorder.file, .{})) r.wrong("--record writes to the directory of another package", .{}) else |_| {}

    // The pin of a package that has a contract's types is in its identity,
    // also when an alias is all that the contract names of it, and in no
    // other's, though it has a binding spelled as that alias; of one at a
    // path the lock has none. The lock is read as the harness runs.
    const lock = try r.read(from ++ "pkgdfl.lock");
    const at_path = "(package kwspec-shop :registry local :path \"shop\")";
    if (std.mem.find(u8, lock, at_path) == null) return r.wrong("{s}pkgdfl.lock has no {s}", .{ from, at_path });
    try p.write(Recorder.file, older);
    for ([_][]const u8{ "aaaa", "bbbb" }) |hash| {
        const pinned = try r.arena.print("(package kwspec-shop :registry shop :version \"0.1.0\" :fetcher (copy \"1\" \"e0\") :args (\"shop\") :hash \"{s}\")", .{hash});
        try p.write("pkgdfl.lock", try std.mem.replaceOwned(u8, r.arena, lock, at_path, pinned));
        _ = try p.run(harness, Recorder.all, 0);
    }
    for ([_][]const u8{ "prices-a-line", "refuses-what-is-no-line", "refuses-in-any-words", "refuses-in-its-own-words" }, [_]usize{ 3, 3, 3, 1 }) |name, count| {
        const got = try p.identities(name);
        if (got.count() != count) r.wrong("--record with other pins: {s} has {d} identities, not {d}, in\n{s}", .{ name, got.count(), count, try p.records_() });
    }
    // Each lock makes another provider, whose records are beside the first's.
    if (std.mem.countScalar(u8, try p.records_(), '\n') != 12) r.wrong("--record with other pins: not 12 records in\n{s}", .{try p.records_()});

    // A new form of the one, of another a new definition that its type
    // reaches, through a function, in the package at a path, and of a third
    // one that its PREDICATE calls, which has a name as kwspec's functions of
    // it do: new identities, in the place of the old ones.
    try p.write("pkgdfl.lock", lock);
    try p.write(Recorder.file, older);
    for ([_][3][]const u8{
        .{ "src/records.dfl", "(= (.error it) \"body\")", "(> (length (.error it)) 3)" },
        .{ "src/records.dfl", "  42)", "  43)" },
        .{ "src/records.dfl", "%types) 42)", "%types) 43)" },
        .{ "shop/src/units.dfl", "most u32 50", "most u32 40" },
    }) |change| {
        const text = try r.read(try p.path(change[0]));
        if (std.mem.count(u8, text, change[1]) != 1) return r.wrong("{s} has not one {s}", .{ change[0], change[1] });
        try p.write(change[0], try std.mem.replaceOwned(u8, r.arena, text, change[1], change[2]));
    }
    const changed = try p.harnessOf("records") orelse return r.wrong("records: no harness of the changed copy", .{});
    _ = try p.run(changed, Recorder.all, 0);
    const after = try p.records_();
    if (std.mem.countScalar(u8, after, '\n') != 4 or std.mem.count(u8, after, "\t2020-02-29\n") != 1) r.wrong("--record of changed contracts:\n{s}", .{after});
    var old = std.mem.tokenizeAny(u8, older, "\r\n");
    while (old.next()) |line| {
        const kept = std.mem.startsWith(u8, line, "kwspec-records:refuses-in-its-own-words\t");
        if ((std.mem.find(u8, after, line) != null) != kept) r.wrong("--record of changed contracts: {s}\nis {s}there:\n{s}", .{ line, if (kept) "not " else "", after });
    }
}

/// Run the suite of invariants/ with the specs of its blocked.dfl from the last
/// to the first: each user of a spec that came before it comes after it, and
/// the other way round. Each spec must end as in `forward`, what `--all` said
/// of the file as it is, and there must be as many of each.
fn reversed(r: *Runner, forward: []const u8, sut: []const u8) !void {
    // As deep as invariants/, whose package.dfl names its dependencies by
    // their relative paths.
    const package = "zig/.zig-cache/reversed";
    const from = fixtures ++ "/invariants/";
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(r.io, package ++ "/src");
    for ([_][]const u8{ "package.dfl", "pkgdfl.lock", "src/invariants.dfl" }) |file|
        try cwd.writeFile(r.io, .{ .sub_path = try r.arena.print("{s}/{s}", .{ package, file }), .data = try r.read(try r.arena.print("{s}{s}", .{ from, file })) });

    const source = try r.read(from ++ "src/blocked.dfl");
    const first = std.mem.find(u8, source, "(defspec ").?;
    const end = std.mem.findPos(u8, source, first, "(export ").?;
    var text: std.ArrayList(u8) = .empty;
    var names: std.ArrayList([]const u8) = .empty;
    try text.appendSlice(r.arena, source[0..first]);
    var forms = std.mem.splitBackwardsSequence(u8, source[first..end], "(defspec ");
    while (forms.next()) |form| {
        if (form.len == 0) continue;
        try text.print(r.arena, "(defspec {s}", .{form});
        try names.append(r.arena, std.mem.cutScalar(u8, form, ' ').?[0]);
    }
    try text.appendSlice(r.arena, source[end..]);
    try cwd.writeFile(r.io, .{ .sub_path = package ++ "/src/blocked.dfl", .data = text.items });

    // The lines of `forward`, those of the file's specs in their new order.
    var wanted: std.ArrayList(u8) = .empty;
    var moved: usize = 0;
    var lines = std.mem.tokenizeScalar(u8, forward, '\n');
    while (lines.next()) |line| {
        const of_file = for (names.items) |name| {
            if (isLineOf(line, name)) break true;
        } else false;
        if (!of_file) {
            try wanted.print(r.arena, "{s}\n", .{line});
            continue;
        }
        var again = std.mem.tokenizeScalar(u8, forward, '\n');
        while (again.next()) |other| if (isLineOf(other, names.items[moved])) try wanted.print(r.arena, "{s}\n", .{other});
        moved += 1;
    }
    if (moved < 2) return r.wrong("reversed: --all has {d} specs of blocked.dfl", .{moved});

    const harness = try build(r, package, "invariants", &.{}) orelse return r.wrong("reversed: no harness", .{});
    const got = try r.run(&.{ harness, "--all", "--seed", "7", "--sut", sut }, ".");
    if (!std.meta.eql(got.term, .{ .exited = 3 }) or !std.mem.eql(u8, got.stdout, wanted.items))
        r.wrong("reversed: {f}, and --all says\n{s}not\n{s}\n{s}", .{ got.term, got.stdout, wanted.items, got.stderr });
}

/// Whether `line`, of the summary of a suite run, is that of `spec`.
fn isLineOf(line: []const u8, spec: []const u8) bool {
    return std.mem.startsWith(u8, line, spec) and line.len > spec.len and line[spec.len] == '\t';
}

/// The two files that `--report` writes to `dir`.
fn reports(r: *Runner, dir: []const u8) ![2][]const u8 {
    return .{ try r.read(try r.arena.print("{s}/gate.txt", .{dir})), try r.read(try r.arena.print("{s}/implementer.txt", .{dir})) };
}

/// What `--report` writes of the suite of audiences/, and of copies of it with
/// other options (KWSPEC design §2.3): the gate gets all that the harness says,
/// and the implementer no more than the options let him.
fn audiences(r: *Runner, sut: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    const from = fixtures ++ "/audiences/";
    const source = try r.read(from ++ "src/audiences.dfl");
    const option = "  :integration\n";
    if (std.mem.count(u8, source, option) != 1) return r.wrong("audiences: not one line `{s}`", .{option});

    // What is shown of the failure: nothing, how many, its report, or all that
    // is not of the spec without a verdict.
    const Shown = union(enum) { none, count: []const u8, report, all };
    for ([_]struct { options: []const u8, shown: Shown }{
        .{ .options = option, .shown = .report },
        .{ .options = "  :report-integration count\n  :integration\n", .shown = .{ .count = "integration" } },
        .{ .options = "  :integration\n  :report-integration none\n", .shown = .none },
        .{ .options = "", .shown = .all },
        .{ .options = "  :holdout\n  :report-holdout none\n", .shown = .none },
        // D-aud: the rules of a hold-out suite.
        .{ .options = "  :holdout\n  :integration\n  :report-integration full\n", .shown = .{ .count = "hold-out" } },
    }, 0..) |case, i| {
        const package = if (i == 0) fixtures ++ "/audiences" else copied: {
            // As deep as audiences/, whose package.dfl names its dependencies
            // by their relative paths.
            const package = try r.arena.print("zig/.zig-cache/audiences-{d}", .{i});
            try cwd.createDirPath(r.io, try r.arena.print("{s}/src", .{package}));
            for ([_][]const u8{ "package.dfl", "pkgdfl.lock" }) |file|
                try cwd.writeFile(r.io, .{ .sub_path = try r.arena.print("{s}/{s}", .{ package, file }), .data = try r.read(try r.arena.print("{s}{s}", .{ from, file })) });
            const before, const after = std.mem.cut(u8, source, option).?;
            try cwd.writeFile(r.io, .{ .sub_path = try r.arena.print("{s}/src/audiences.dfl", .{package}), .data = try std.mem.concat(r.arena, u8, &.{ before, case.options, after }) });
            break :copied package;
        };
        const name = try r.arena.print("audiences with\n{s}", .{case.options});
        const harness = try build(r, package, "audiences", &.{}) orelse return r.wrong("{s}: no harness", .{name});

        // The directory is made, with the one it is in.
        const dir = try r.arena.print("{s}/reports-{d}/all", .{ work, i });
        const all = try r.run(&.{ harness, "--all", "--seed", "7", "--sut", sut, "--report", dir }, ".");
        const totals = "3 specs: 1 passed, 1 failed, 0 blocked, 1 harness error, 0 environment; seed 7\n";
        if (!std.meta.eql(all.term, .{ .exited = 3 }) or !std.mem.eql(u8, all.stdout, "holds\tpassed\nsends-nowhere\tharness error\nbelow-100\tfailed check\n" ++ totals))
            r.wrong("{s}: {f}\n{s}{s}", .{ name, all.term, all.stdout, all.stderr });
        const passed = "spec holds: passed\n";
        const mistake = std.mem.find(u8, all.stderr, "harness error: the spec 'sends-nowhere': ") orelse all.stderr.len;
        const progress = std.mem.find(u8, all.stderr, "harness: the spec 'below-100' failed in its case ") orelse all.stderr.len;
        const failure = std.mem.find(u8, all.stderr, "spec below-100: failed: check\n  Fails from 100 on.\n") orelse all.stderr.len;
        if (mistake != passed.len or progress <= mistake or failure <= progress or failure == all.stderr.len) return r.wrong("{s}: not what each spec says:\n{s}", .{ name, all.stderr });
        r.expect(name, all.stderr[mistake..progress], "    secret = ");
        const failed = all.stderr[failure..];
        // How often it ran again goes by `:integration`, whoever is shown what.
        r.expect(name, failed, if (std.mem.find(u8, case.options, option) != null)
            "\n  not shrunk (integration suite)\n  failed 2 of 2 re-runs\n"
        else
            "\n  fully minimal\n  failed 10 of 10 re-runs\n");

        const gate, const implementer = try reports(r, dir);
        if (!std.mem.eql(u8, gate, try std.mem.concat(r.arena, u8, &.{
            passed,                         "holds\tpassed\n",
            all.stderr[mistake..progress],  "sends-nowhere\tharness error\n",
            all.stderr[progress..],         "below-100\tfailed check\n",
            totals,
        }))) r.wrong("{s}: gate.txt is\n{s}", .{ name, gate });
        const wanted = switch (case.shown) {
            .none => "",
            .count => |suite| try r.arena.print("1 of 3 {s} specs failed\n", .{suite}),
            .report => failed,
            .all => try std.mem.concat(r.arena, u8, &.{
                passed,                 "holds\tpassed\n",
                all.stderr[progress..], "below-100\tfailed check\n",
                "2 specs: 1 passed, 1 failed, 0 blocked, 0 harness error, 0 environment; seed 7\n",
            }),
        };
        if (!std.mem.eql(u8, implementer, wanted)) r.wrong("{s}: implementer.txt is\n{s}not\n{s}", .{ name, implementer, wanted });

        // In place of what is there. Of a SUT that is not there no spec has a
        // verdict: one that ran alone, or all.
        for ([_]struct { argv: []const []const u8, exit: u8, says: []const u8, wanted: []const u8 }{
            .{ .argv = &.{ "--spec", "holds", "--sut", sut }, .exit = 0, .says = passed, .wanted = switch (case.shown) {
                .none, .report => "",
                .count => |suite| try r.arena.print("0 of 1 {s} specs failed\n", .{suite}),
                .all => passed,
            } },
            .{ .argv = &.{ "--spec", "below-100", "--sut", sut }, .exit = 1, .says = failed, .wanted = switch (case.shown) {
                .none => "",
                .count => |suite| try r.arena.print("1 of 1 {s} specs failed\n", .{suite}),
                .report => failed,
                .all => all.stderr[progress..],
            } },
            .{ .argv = &.{ "--spec", "sends-nowhere", "--sut", sut }, .exit = 3, .says = all.stderr[mistake..progress], .wanted = switch (case.shown) {
                .none, .report, .all => "",
                .count => |suite| try r.arena.print("0 of 1 {s} specs failed\n", .{suite}),
            } },
            .{ .argv = &.{ "--all", "--sut", "no-such-sut" }, .exit = 3, .says = "environment: the spec 'below-100': ", .wanted = switch (case.shown) {
                .none, .report => "",
                .count => |suite| try r.arena.print("0 of 3 {s} specs failed\n", .{suite}),
                .all => "0 specs: 0 passed, 0 failed, 0 blocked, 0 harness error, 0 environment; seed 7\n",
            } },
            // The lines of the gate for new specs are as those of the specs.
            .{ .argv = &.{ "--must-fail", "holds", "--must-fail", "sends-nowhere", "--sut", sut }, .exit = 3, .says = "must-fail sends-nowhere: does not fail on the unmodified app (harness error)\n", .wanted = switch (case.shown) {
                .none, .report => "",
                .count => |suite| try r.arena.print("0 of 2 {s} specs failed\n", .{suite}),
                .all => passed ++ "holds\tpassed\nmust-fail holds: does not fail on the unmodified app (passed)\n" ++
                    "1 specs: 1 passed, 0 failed, 0 blocked, 0 harness error, 0 environment; seed 7\n",
            } },
        }) |run| {
            const got = try r.run(try std.mem.concat(r.arena, []const u8, &.{ &.{ harness, "--seed", "7", "--report", dir }, run.argv }), ".");
            const said, const shown = try reports(r, dir);
            if (!std.meta.eql(got.term, .{ .exited = run.exit }) or said.len != got.stdout.len + got.stderr.len) r.wrong("{s}: {s} {s}: {f}, and gate.txt is\n{s}not of\n{s}{s}", .{ name, run.argv[0], run.argv[1], got.term, said, got.stdout, got.stderr });
            r.expect(name, said, run.says);
            if (!std.mem.eql(u8, shown, run.wanted)) r.wrong("{s}: {s} {s}: implementer.txt is\n{s}not\n{s}", .{ name, run.argv[0], run.argv[1], shown, run.wanted });
        }
        if (i > 0) continue;

        // Negative: without the option nothing is written, and it says the same.
        const none = work ++ "/without-reports";
        try cwd.createDirPath(r.io, none);
        const without = try r.run(&.{ try cwd.realPathFileAlloc(r.io, harness, r.arena), "--all", "--seed", "7", "--sut", sut }, none);
        if (!std.meta.eql(without.term, all.term) or !std.mem.eql(u8, without.stdout, all.stdout) or !std.mem.eql(u8, without.stderr, all.stderr))
            r.wrong("{s}: without --report {f}\n{s}{s}", .{ name, without.term, without.stdout, without.stderr });
        var left = try cwd.openDir(r.io, none, .{ .iterate = true });
        defer left.close(r.io);
        var files = left.iterate();
        while (try files.next(r.io)) |file| r.wrong("{s}: without --report there is a {s}", .{ name, file.name });

        // Where no directory can be made no spec runs, and nothing is said of
        // the SUT. A wrong call leaves the files as they are.
        const nowhere = work ++ "/diff.txt";
        try cwd.writeFile(r.io, .{ .sub_path = nowhere, .data = "" });
        const refusal = try r.run(&.{ harness, "--all", "--sut", sut, "--report", nowhere ++ "/x" }, ".");
        if (!std.meta.eql(refusal.term, .{ .exited = 3 }) or refusal.stdout.len > 0 or std.mem.countScalar(u8, refusal.stderr, '\n') != 1 or
            !std.mem.startsWith(u8, refusal.stderr, "harness error: the reports cannot be written to " ++ nowhere ++ "/x: "))
            r.wrong("{s}: --report below a file: {f}\n{s}{s}", .{ name, refusal.term, refusal.stdout, refusal.stderr });
        const earlier = try reports(r, dir);
        for ([_][]const []const u8{ &.{ "--report", "" }, &.{"--report="}, &.{ "--report", dir, "--spec", "holds" }, &.{ "--report", dir, "--must-fail", "nope" } }) |wrong_argv| {
            const got = try r.run(try std.mem.concat(r.arena, []const u8, &.{ &.{ harness, "--all", "--sut", sut }, wrong_argv }), ".");
            if (!std.meta.eql(got.term, .{ .exited = 2 }) or got.stdout.len > 0) r.wrong("{s}: a wrong call: {f}\n{s}{s}", .{ name, got.term, got.stdout, got.stderr });
        }
        for (earlier, try reports(r, dir)) |before, after| if (!std.mem.eql(u8, before, after)) r.wrong("{s}: a wrong call writes\n{s}", .{ name, after });
    }
}

/// An optimized harness does not know where an error was raised, in a body or
/// in an invariant's: it tries no smaller input, and says of no run again that
/// it failed the same way. Of a form that failed it knows, as any other does.
fn optimized(r: *Runner, sut: []const u8) !void {
    const options = &.{ "--optimize", "release-safe" };
    const main_harness = try build(r, fixtures, "fixtures", options) orelse return r.wrong("no optimized harness", .{});
    const invariants_harness = try build(r, fixtures ++ "/invariants", "invariants", options) orelse return r.wrong("no optimized harness", .{});
    const unknown = "  not fully minimal: no smaller input was tried, as it is not known where the error was raised\n" ++
        "  raised an error in 10 of 10 re-runs, not known to be the same one\n";
    for ([_]struct { harness: []const u8, spec: []const u8, says: []const u8 }{
        .{ .harness = main_harness, .spec = "shrinks-at-one-raise", .says = "  case 2 of 12\n    n = 255\n" ++ unknown },
        .{ .harness = main_harness, .spec = "shrinks-at-one-call", .says = "  case 2 of 12\n    n = 255\n" ++ unknown },
        .{ .harness = main_harness, .spec = "shrinks-in-a-use", .says = "  case 2 of 12\n    uses-raise.n = 255\n" ++ unknown },
        .{ .harness = invariants_harness, .spec = "orders-of-glasses", .says = "  case 2 of 12\n    qty = 3\n" ++ unknown },
        .{ .harness = main_harness, .spec = "shrinks-in-functions", .says = "  case 2 of 12\n    n = 100\n  shrunk from\n    n = 255\n  fully minimal\n  failed 10 of 10 re-runs\n" },
    }) |case| {
        const got = try r.run(&.{ case.harness, "--spec", case.spec, "--seed", "7", "--cases", "12", "--sut", sut }, ".");
        if (!std.meta.eql(got.term, .{ .exited = 1 })) r.wrong("optimized {s}: {f}\n{s}", .{ case.spec, got.term, got.stderr });
        r.expect(case.spec, got.stderr, case.says);
    }
}

/// The line of the byte `at` of `source`.
fn lineOf(source: []const u8, at: usize) usize {
    return std.mem.countScalar(u8, source[0..at], '\n') + 1;
}

/// The inputs of the specs of src/generated.dfl and src/shrunk.dfl: for a seed
/// those of generated.txt and shrunk.txt, on every platform.
fn generated(r: *Runner, harness: []const u8, sut: []const u8) !void {
    try inputs(r, harness, sut, fixtures ++ "/generated.txt", &.{ "numbers", "floats", "texts", "patterns", "long-patterns", "widths", "parts", "lists", "either-way", "no-payload", "unions", "variants-in-lists", "variants-without-room", "pairs-in-a-list", "what-it-takes" }, &.{ "config-raises", "no-inputs", "no-such-length", "names-no-channel" }, 3);
    try inputs(r, harness, sut, fixtures ++ "/shrunk.txt", &.{}, &.{
        "shrinks-in-its-trait",     "shrinks-integers",       "shrinks-floats",     "shrinks-strings",        "shrinks-members",       "shrinks-a-list",
        "shrinks-to-an-empty-list", "shrinks-a-refined-list", "shrinks-structs",    "shrinks-parts-in-parts", "shrinks-what-it-takes", "shrinks-to-its-config",
        "shrinks-without-end",      "shrinks-words",          "shrinks-in-a-macro", "shrinks-in-functions",
        "shrinks-one-error",        "shrinks-at-one-raise",   "shrinks-at-one-call", "shrinks-in-one-call",   "shrinks-a-depth",
        "shrinks-in-deep-calls",    "shrinks-no-deeper-calls", "shrinks-beside-deeper-calls", "shrinks-beside-deep-calls",
        "shrinks-in-a-use",         "shrinks-at-one-use",     "shrinks-at-a-check-of-a-use",
        "shrinks-in-a-variant",    "shrinks-to-a-variant-before", "shrinks-to-the-first-variant", "shrinks-to-no-other-failure",
        "shrinks-a-refined-union", "shrinks-unions-in-parts", "shrinks-a-union-in-itself", "shrinks-to-no-elements",
        "shrinks-to-a-variant-of-its-kind", "shrinks-unions-in-each-other",
    }, 1);

    // Each variant of a union has its turn.
    var variants = [_]struct { name: []const u8, seen: bool = false }{ .{ .name = "cash " }, .{ .name = "card " } };
    for (1..21) |seed| {
        const got = try r.run(&.{ harness, "--spec", "either-way", "--seed", try r.arena.print("{d}", .{seed}), "--cases", "1", "--sut", sut }, ".");
        if (!std.meta.eql(got.term, .{ .exited = 0 })) r.wrong("either-way: {f}\n{s}", .{ got.term, got.stderr });
        for (&variants) |*variant| variant.seen = variant.seen or std.mem.startsWith(u8, got.stderr, variant.name);
    }
    for (variants) |variant| if (!variant.seen) r.wrong("either-way: no seed from 1 to 20 gives a {s}", .{variant.name});

    // From a number the search goes to an earlier variant that must hold
    // another of its kind, and to none in that.
    const spec = "shrinks-to-a-variant-of-its-kind";
    const shrunk = try r.run(&.{ harness, "--spec", spec, "--seed", "4", "--cases", "1", "--sut", sut }, ".");
    if (!std.meta.eql(shrunk.term, .{ .exited = 1 })) r.wrong("{s}: {f}\n{s}", .{ spec, shrunk.term, shrunk.stderr });
    if (!std.mem.startsWith(u8, shrunk.stderr, "0\n")) r.wrong("{s} does not start from a number:\n{s}", .{ spec, shrunk.stderr });
    r.expect(spec, shrunk.stderr, " again 10 times\n(empty-or-more)\n(one-or-more (empty-or-more))\n");
    r.expect(spec, shrunk.stderr, "    sum = (nil)\n  shrunk from\n    sum = 0\n  fully minimal\n  failed 10 of 10 re-runs\n");

    // Without --seed each run has its own, and as many cases as the
    // suite's :cases says.
    var seeds: [2][]const u8 = undefined;
    for (&seeds) |*seed| {
        const got = try r.run(&.{ harness, "--spec", "numbers", "--sut", sut }, ".");
        const said = "spec numbers: passed\n  cases 4, seed ";
        const at = std.mem.find(u8, got.stderr, said) orelse return r.wrong("numbers: no \"{s}\" in\n{s}", .{ said, got.stderr });
        seed.* = got.stderr[at + said.len ..];
    }
    if (std.mem.eql(u8, seeds[0], seeds[1])) r.wrong("two runs without --seed have the seed {s}", .{seeds[0]});

    for ([_][2][]const u8{ .{ "--seed", "x" }, .{ "--seed", "18446744073709551616" }, .{ "--cases", "0" }, .{ "--cases", "-1" } }) |option| {
        const got = try r.run(&.{ harness, "--spec", "numbers", option[0], option[1], "--sut", sut }, ".");
        if (!std.meta.eql(got.term, .{ .exited = 2 })) r.wrong("{s} {s}: {f}\n{s}", .{ option[0], option[1], got.term, got.stderr });
        r.expect(option[0], got.stderr, try r.arena.print("harness: {s} wants ", .{option[0]}));
    }
}

/// Hold what the specs `pass` and then `others` of `harness`, which exit with
/// `status`, say for the seed 7 to the file `expected`.
fn inputs(r: *Runner, harness: []const u8, sut: []const u8, expected: []const u8, pass: []const []const u8, others: []const []const u8, status: u8) !void {
    var all: std.ArrayList(u8) = .empty;
    for ([_][]const []const u8{ pass, others }, [_]u8{ 0, status }) |list, wanted| for (list) |spec| {
        const got = try r.run(&.{ harness, "--spec", spec, "--seed", "7", "--cases", "12", "--sut", sut }, ".");
        if (!std.meta.eql(got.term, .{ .exited = wanted })) r.wrong("{s}: {f}\n{s}", .{ spec, got.term, got.stderr });
        try all.appendSlice(r.arena, got.stderr);
    };
    const out = try r.arena.print("{s}/{s}-{s}", .{ work, std.fs.path.basename(std.fs.path.dirname(expected).?), std.fs.path.basename(expected) });
    try std.Io.Dir.cwd().writeFile(r.io, .{ .sub_path = out, .data = all.items });
    if (!std.mem.eql(u8, all.items, try r.read(expected)))
        r.wrong("the generated inputs in {s} are not those of {s}", .{ out, expected });
}

/// The package whose specs take the versions of schemas. Its harness links the
/// Zettel that kw-core builds with.
fn schemas(r: *Runner, sut: []const u8) !void {
    const package = "test/schema-fixtures";
    var harness: []const u8 = "";
    for ([_][]const u8{ "lock", "build" }) |command| {
        const got = try r.run(&.{ r.dfl, command }, package);
        if (!got.term.success()) return r.wrong("dfl {s} of {s} fails:\n{s}", .{ command, package, got.stderr });
        const said = "executable 'schemas' (";
        const at = std.mem.find(u8, got.stderr, said) orelse continue;
        const dir = std.mem.cutScalar(u8, got.stderr[at + said.len ..], ')').?[0];
        harness = try r.arena.print("{s}/{s}/zig-out/bin/schemas{s}", .{ package, dir, @import("builtin").target.exeFileExt() });
    }
    try inputs(r, harness, sut, package ++ "/generated.txt", &.{ "versions", "holders", "contents" }, &.{"below-50"}, 1);
    // Its one spec that fails must, and the others pass: the gate is open.
    const gate = try r.run(&.{ harness, "--all", "--must-fail", "below-50", "--seed", "7", "--sut", sut }, ".");
    if (!std.meta.eql(gate.term, .{ .exited = 0 }) or std.mem.count(u8, gate.stdout, "\tpassed\n") != 3) r.wrong("--all --must-fail: {f}\n{s}{s}", .{ gate.term, gate.stdout, gate.stderr });
    r.expect("--all --must-fail", gate.stdout, "\nmust-fail below-50: ok\n");
}

/// The package that has a suite of its own and depends on the visible spec
/// package, not for its data alone: that one's suite is a second.
fn secondSuite(r: *Runner) !void {
    const got = try r.run(&.{ r.dfl, "build" }, fixtures ++ "/second-suite");
    if (got.term.success()) return r.wrong("second-suite builds", .{});
    r.expect("second-suite", got.stderr, "sut-specs/specs/suite.dfl:");
    r.expect("second-suite", got.stderr, "error: a second defsuite in the program: 'kwspec-sut' — ");
    r.expect("second-suite", got.stderr, "its first, 'second-suite', is at src/suite.dfl:");
    r.expect("second-suite", got.stderr, "refusing to emit: 1 error(s) reported above");
}

/// The calls of the program's functions in the Zig of `checks/once.dfl`'s
/// spec are those it writes: a `check` repeats none for its report. The host
/// is told where the file has each subexpression, on its own line.
fn once(r: *Runner) !void {
    const out = work ++ "/once.zig";
    const file = fixtures ++ "/checks/once.dfl";
    const got = try r.compile(&.{ "-o", out }, file);
    if (!got.term.success()) return r.wrong("{s} does not compile:\n{s}{s}", .{ file, got.stdout, got.stderr });
    const all = try r.read(out);
    const start = std.mem.find(u8, all, "fn calledOnce(") orelse return r.wrong("{s} has no calledOnce", .{out});
    const body = all[start .. std.mem.findPos(u8, all, start, "\n        }\n") orelse all.len];
    for ([_]struct { call: []const u8, times: usize }{ .{ .call = ".fOf(", .times = 1 }, .{ .call = ".gOf(", .times = 2 } }) |want| {
        const times = std.mem.count(u8, body, want.call);
        if (times != want.times) r.wrong("{s}: {d} calls {s}...), not {d}, in\n{s}", .{ file, times, want.call, want.times, body });
    }
    const source = try r.read(file);
    const spec = std.mem.find(u8, source, "(defspec places ").?;
    // As the file has it, where in the expression's one line, and the text.
    for ([_]struct { written: []const u8, at: usize, text: []const u8 }{
        .{ .written = "(f-of\n", .at = 3, .text = "(f-of (logand x 3))" },
        .{ .written = "(logand x 3)", .at = 9, .text = "(logand x 3)" },
        .{ .written = "x 3)", .at = 17, .text = "x" },
        .{ .written = "(g-of x)", .at = 23, .text = "(g-of x)" },
    }) |want| {
        const written = std.mem.findPos(u8, source, spec, want.written).?;
        const line = std.mem.countScalar(u8, source[0..written], '\n') + 1;
        const column = written - std.mem.findScalarLast(u8, source[0..written], '\n').?;
        r.expect("the places of a check", all, try r.arena.print("{d}, \"{s}:{d}:{d}\", \"{s}\", ", .{ want.at, file, line, column, want.text }));
    }
}

/// A defspec adds nothing to the defun a spec was before there was one: the
/// Zig of the program's own module is the same. (Outside it, a CONFIG brings
/// the encoders of its values.)
fn lowering(r: *Runner) !void {
    var emitted: [2][]const u8 = undefined;
    for ([_][]const u8{ "defspec", "defun" }, &emitted) |name, *zig| {
        const out = try r.arena.print("{s}/{s}.zig", .{ work, name });
        const file = try r.arena.print("{s}/lowering/{s}.dfl", .{ fixtures, name });
        const got = try r.compile(&.{ "-o", out }, file);
        if (!got.term.success()) return r.wrong("{s} does not compile:\n{s}{s}", .{ file, got.stdout, got.stderr });
        const all = try r.read(out);
        const start = std.mem.find(u8, all, "\npub const kwspec_fixtures = struct {") orelse
            return r.wrong("lowering: {s} has no module of the fixtures", .{out});
        const end = std.mem.findPos(u8, all, start + 1, "\n};") orelse all.len;
        // The sites of the forms name the file, and have what tells two of
        // one place and text apart: a body in a `kwspec:body` has other
        // columns, those in a `check` too, and one with a threaded form
        // written out other numbers.
        var parts = std.mem.splitSequence(u8, try withoutNumbers(r, all[start..end]), try r.arena.print("{s}.dfl:", .{name}));
        var same: std.ArrayList(u8) = .empty;
        try same.appendSlice(r.arena, parts.first());
        while (parts.next()) |part| {
            const line = std.mem.findNone(u8, part, "0123456789") orelse part.len;
            const column = if (std.mem.startsWith(u8, part[line..], ":")) std.mem.findNonePos(u8, part, line + 1, "0123456789") orelse part.len else line;
            try same.print(r.arena, "FILE:{s}{s}", .{ part[0..line], part[if (column > line + 1) column else line..] });
        }
        zig.* = same.items;
    }
    if (std.mem.find(u8, emitted[0], "FILE:") == null) r.wrong("lowering: the emitted Zig has no form of the specs", .{});
    if (!std.mem.eql(u8, emitted[0], emitted[1])) r.wrong("lowering: the Zig of defspec.dfl is not that of defun.dfl (both are in {s})", .{work});
}

/// `zig` without the columns and the numbers in the sites of its forms:
/// `\n9 form%1` is `\n form%`.
fn withoutNumbers(r: *Runner, zig: []const u8) ![]const u8 {
    const digits = "0123456789";
    var out: std.ArrayList(u8) = .empty;
    var parts = std.mem.splitSequence(u8, zig, " form%");
    var part = parts.first();
    while (parts.next()) |next| {
        try out.print(r.arena, "{s} form%", .{std.mem.trimEnd(u8, part, digits)});
        part = std.mem.trimStart(u8, next, digits);
    }
    try out.appendSlice(r.arena, part);
    return out.items;
}

/// Each form that waits is given the `on`s that come after it in its body or
/// in one around it (channels.zig), as later/later.dfl marks them.
fn laterOns(r: *Runner) !void {
    const file = fixtures ++ "/later/later.dfl";
    const out = work ++ "/later.zig";
    const got = try r.compile(&.{ "-o", out }, file);
    if (!got.term.success()) return r.wrong("{s} does not compile:\n{s}{s}", .{ file, got.stdout, got.stderr });
    const zig = try r.read(out);
    var source: std.ArrayList([]const u8) = .empty;
    var split = std.mem.splitScalar(u8, try r.read(file), '\n');
    while (split.next()) |line| try source.append(r.arena, std.mem.trimEnd(u8, line, "\r"));
    var forms: usize = 0;
    for (source.items, 1..) |line, number| {
        _, const names = std.mem.cut(u8, line, ";later:") orelse continue;
        forms += 1;
        // The argument after the form's site, as Zig writes a string.
        var wanted: std.ArrayList(u8) = .empty;
        var marks_of = std.mem.tokenizeScalar(u8, names, ' ');
        while (marks_of.next()) |mark| {
            const on_line, const on = for (source.items, 1..) |on, at| {
                const named = std.mem.cut(u8, on, ";on: ") orelse continue;
                if (std.mem.eql(u8, named[1], mark)) break .{ at, on };
            } else return r.wrong("{s}: no `;on: {s}`", .{ file, mark });
            const after = std.mem.cut(u8, on, "(kwspec:on ").?[1];
            try wanted.print(r.arena, "{s} {s}:{d}\\n", .{ std.mem.cutScalar(u8, after, ' ').?[0], file, on_line });
        }
        const site = try r.arena.print("\"{s}:{d}: (", .{ file, number });
        var at = (std.mem.find(u8, zig, site) orelse {
            r.wrong("{s}:{d}: the Zig has no such form", .{ file, number });
            continue;
        }) + 1;
        while (zig[at] != '"') at += if (zig[at] == '\\') 2 else 1;
        const given = try r.arena.print("\", \"{s}\",", .{wanted.items});
        if (!std.mem.startsWith(u8, zig[at..], given)) r.wrong("{s}:{d}: the form is not given \"{s}\" but {s}", .{ file, number, wanted.items, zig[at..@min(zig.len, at + 300)] });
    }
    if (forms == 0) r.wrong("{s}: marks no form", .{file});
}

/// What `~S`, `kwspec:cut` and `kwspec:diff` make of values.
fn differences(r: *Runner) !void {
    const dir = fixtures ++ "/diff";
    const names = fixtures ++ "/names";
    const alone = try r.compile(&.{"--check"}, names);
    if (!alone.term.success()) r.wrong("{s} does not compile:\n{s}{s}", .{ names, alone.stdout, alone.stderr });
    const exe = try r.arena.print("{s}/diff{s}", .{ work, @import("builtin").target.exeFileExt() });
    const made = try r.run(try std.mem.concat(r.arena, []const u8, &.{ r.compiler, &.{ "--exe", exe, "src", names, dir } }), ".");
    if (!made.term.success()) return r.wrong("{s} does not compile:\n{s}{s}", .{ dir, made.stdout, made.stderr });
    const got = try r.run(&.{exe}, ".");
    if (!got.term.success()) r.wrong("{s}: {f}\n{s}", .{ dir, got.term, got.stderr });
    var lines = std.mem.splitScalar(u8, got.stdout, '\n');
    var wanted = std.mem.splitScalar(u8, try r.read(dir ++ "/expected.txt"), '\n');
    var number: usize = 1;
    while (true) : (number += 1) {
        const line = lines.next();
        const want = wanted.next();
        if (line == null and want == null) return;
        if (line == null or want == null or !std.mem.eql(u8, line.?, want.?))
            return r.wrong("{s}: line {d} is\n{s}\nnot, as expected.txt has it,\n{s}", .{ dir, number, line orelse "missing", want orelse "missing" });
    }
}

/// The identity of the contract of identity/ is the BLAKE3 hash of
/// expected.txt, whether its lines end in LF or in CR LF.
fn identity(r: *Runner) !void {
    const dir = fixtures ++ "/identity";
    const printed = std.mem.trimEnd(u8, try r.read(dir ++ "/expected.txt"), "\r\n");
    var digest: [std.crypto.hash.Blake3.digest_length]u8 = undefined;
    std.crypto.hash.Blake3.hash(printed, &digest, .{});
    const wanted = try r.arena.print("\"{x}\"", .{&digest});
    const source = try std.mem.replaceOwned(u8, r.arena, try r.read(dir ++ "/contract.dfl"), "\r\n", "\n");
    for ([_][]const u8{ "\n", "\r\n" }, [_][]const u8{ "lf", "crlf" }) |end, name| {
        const file = try r.arena.print("{s}/identity-{s}.dfl", .{ work, name });
        const out = try r.arena.print("{s}/identity-{s}.zig", .{ work, name });
        try std.Io.Dir.cwd().writeFile(r.io, .{ .sub_path = file, .data = try std.mem.replaceOwned(u8, r.arena, source, "\n", end) });
        const got = try r.compile(&.{ "-o", out, dir ++ "/macros.dfl" }, file);
        if (!got.term.success()) {
            r.wrong("{s}: {f}\n{s}", .{ file, got.term, got.stderr });
            continue;
        }
        if (std.mem.find(u8, try r.read(out), wanted) == null) r.wrong("{s}: its contract's identity is not {s}, the hash of {s}/expected.txt", .{ file, wanted, dir });
    }
}

/// An error a comment `;! TEXT` says its line has.
const Marked = struct { file: []const u8, line: usize, text: []const u8, found: bool = false };

/// Check each program of refused/; how many there are.
fn refused(r: *Runner) !usize {
    const top = fixtures ++ "/refused";
    var dir = try std.Io.Dir.cwd().openDir(r.io, top, .{ .iterate = true });
    defer dir.close(r.io);
    var count: usize = 0;
    var programs = dir.iterate();
    while (try programs.next(r.io)) |entry| : (count += 1) {
        const path = try r.arena.print("{s}/{s}", .{ top, entry.name });
        var marked: std.ArrayList(Marked) = .empty;
        if (entry.kind == .directory) {
            var files = try dir.openDir(r.io, entry.name, .{ .iterate = true });
            defer files.close(r.io);
            var it = files.iterate();
            while (try it.next(r.io)) |file| try marks(r, try r.arena.print("{s}/{s}", .{ path, file.name }), &marked);
        } else try marks(r, path, &marked);
        if (marked.items.len == 0) r.wrong("{s}: says no error it has", .{path});

        const off = try r.compile(&.{ "--check", "--cache=off" }, path);
        if (!std.meta.eql(off.term, .{ .exited = 1 })) r.wrong("{s}: {f}", .{ path, off.term });
        const text = try std.mem.concat(r.arena, u8, &.{ off.stdout, off.stderr });
        var lines = std.mem.tokenizeAny(u8, text, "\r\n");
        while (lines.next()) |line| if (std.mem.find(u8, line, ": error: ") != null) {
            for (marked.items) |*m| {
                const at = try r.arena.print("{s}:{d}: error: ", .{ m.file, m.line });
                if (m.found or std.mem.cutPrefix(u8, line, at) == null or std.mem.find(u8, line, m.text) == null) continue;
                m.found = true;
                break;
            } else r.wrong("{s}: an error no comment says: {s}", .{ path, line });
        };
        for (marked.items) |m| if (!m.found) r.wrong("{s}: no error \"{s}\" at {s}:{d} in\n{s}", .{ path, m.text, m.file, m.line, text });

        const caches = [_][]const u8{ "--cache=on", "--cache-dir", work ++ "/cache", "--global-cache-dir", work ++ "/global" };
        for ([_][]const u8{ "empty", "filled" }) |state| {
            const on = try r.compile(&(.{"--check"} ++ caches), path);
            if (!std.meta.eql(on.term, off.term) or !std.mem.eql(u8, on.stdout, off.stdout) or !std.mem.eql(u8, on.stderr, off.stderr))
                r.wrong("{s}: with the analysis cache, {s}:\n{s}{s}\nwithout it:\n{s}", .{ path, state, on.stdout, on.stderr, text });
        }
    }
    return count;
}

/// Add what the comments `;! TEXT` of the file at `path` say to `out`; a
/// line may have several.
fn marks(r: *Runner, path: []const u8, out: *std.ArrayList(Marked)) !void {
    var lines = std.mem.splitScalar(u8, try r.read(path), '\n');
    var number: usize = 1;
    while (lines.next()) |line| : (number += 1) {
        var texts = std.mem.splitSequence(u8, line, ";! ");
        _ = texts.next();
        while (texts.next()) |text| try out.append(r.arena, .{
            .file = std.fs.path.basename(path),
            .line = number,
            .text = std.mem.trimEnd(u8, text, " \r"),
        });
    }
}
