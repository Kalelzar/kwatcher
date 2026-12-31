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

//! Runs the specs of test/sut-specs against the SUT and checks what became of
//! each:
//!
//!   specs_test DFL SUT     (in the package's directory)
//!
//! - every spec of `passing` passes, three times over;
//! - every spec of `failing` exits with 1, and its report names the spec, the
//!   kind of failure, the places of its defspec and of the form, and the
//!   values involved, and that it failed each of the ten times it ran again;
//! - a spec with arguments runs for ten cases, or as many as `--cases` says,
//!   until one fails, whose inputs are in the report, and the smallest found
//!   that fail the same way;
//! - `--list` names every spec there is, each in one of the lists here, and
//!   where it is; `--all` runs them all in that order, and each ends as its
//!   list says, with the report it has when it runs alone; one that failed is
//!   `blocked` there when a spec it uses failed too;
//! - `--must-fail` wants each spec it names to fail, of whatever kind, and
//!   with `--all` every other to pass; one that comes to no verdict is no
//!   failure (`gate`);
//! - a harness asked for no spec, for one there is not, or given no SUT, exits
//!   with 2;
//! - one given a SUT that is not there or does not start exits with 3, and
//!   says of no spec that it failed;
//! - one whose SUT closes the control channel and goes on running exits with
//!   1, and its report says so; that SUT is this program (`closesControl`),
//!   which also binds two keys on an exchange of its own, and a message to one
//!   is not delivered, as a fanout exchange would give it to both;
//! - a predicate that reaches `io` (KWSPEC design §3.2) and an `await-all`
//!   written wrong do not compile, and the errors are where the mistakes are;
//! - the `run-specs` of each spec package, which its `contents` calls, names
//!   with `--must-fail` the specs that fail here, and no other (`mustFail`);
//! - `dfl test` alone in each package of `beside` runs its suite (`dflTest`);
//! - the hold-out and integration packages of `beside` build, and `--all` of
//!   each runs the specs of its own and no other; that of the integration one
//!   which fails is made no smaller and runs twice more (design §7.4), and its
//!   report says where requests go; `--report` writes for the implementer what
//!   such a suite lets him see, and of the visible suite all that it writes for
//!   the gate. Those of the integration one with a live argument never have its
//!   value in what they say, and without one come to no verdict (`live`);
//! - `--all` of the package `passed_on` passes but for the spec that says a
//!   delayed price is free, whose report names the fault; a request the SUT
//!   makes of its upstream, which this program is then (`Upstream`), gets there
//!   as the SUT made it, and without an upstream there a spec exits with 3;
//! - what `--capture` writes of test/capture-specs, whose SUT is this program
//!   too (`asksIdp`), has no credential in it and is the same each time, and
//!   an exchange that may have one is refused (`captures`);
//! - a copy of the package `replayed` answers with what `--capture` wrote of
//!   `passed_on`: a build after a fixture's line in the index is gone fails, one
//!   after it is captured again does not, and with a file that is not that of
//!   the index, whichever of the two has changed, no spec runs (`replays`);
//! - the discovery package gets a document of the internet over TLS, or says
//!   that it is not reached (`discovery`).

const std = @import("std");

/// The package of the specs.
const package = "test/sut-specs";

/// The spec packages beside `package`, a suite each: what `--all --seed 7`
/// writes, whose specs are all that `--list` names, and what its standard
/// error has. `implementer` is what `--report` writes for him: all of it, but
/// for `more`, where a report follows with what no two runs have the same.
const beside = [_]struct { package: []const u8, exit: u8, ran: []const u8, says: []const []const u8, implementer: []const u8, more: bool = false }{
    .{
        .package = "test/holdout-specs",
        .exit = 1,
        .ran = "the-first-beat-is-numbered-0\tfailed check\n" ++
            "a-quote-is-multiplied\tpassed\n" ++
            "a-next-order-is-priced-once\tpassed\n" ++
            "3 specs: 2 passed, 1 failed, 0 blocked, 0 harness error, 0 environment; seed 7\n",
        .says = &.{
            "harness: the spec 'the-first-beat-is-numbered-0' failed: running it again 10 times\n",
            "spec the-first-beat-is-numbered-0: failed: check\n  Expects the first heartbeat to be numbered 0, and the SUT numbers it 1.\n  defspec at specs/heartbeat.dfl:",
            "\n  seed 7\n  failed 10 of 10 re-runs\nat specs/heartbeat.dfl:",
            "  (= (.n it) 0)\n",
        },
        .implementer = "1 of 3 hold-out specs failed\n",
    },
    .{
        .package = "test/integration-specs",
        .exit = 1,
        .ran = "qty-below-100\tfailed check\n" ++
            "a-live-argument-reaches-the-sut\tpassed\n" ++
            "a-live-argument-is-not-shown\tfailed await-violation\n" ++
            "a-live-argument-in-a-crash\tfailed crash\n" ++
            "a-live-argument-with-no-price\tfailed blocked-send\n" ++
            "a-live-argument-in-a-check\tfailed check\n" ++
            "uses-a-live-argument\tblocked by a-live-argument-in-a-check\n" ++
            "an-order-of-any-quantity-is-priced\tpassed\n" ++
            "8 specs: 2 passed, 5 failed, 1 blocked, 0 harness error, 0 environment; seed 7\n",
        // `qty-below-100` is that of `package`, which `failing` has shrunk
        // and run ten times again: here it starts the SUT for its 2 cases,
        // and twice more.
        .says = &.{
            "harness: the spec 'qty-below-100' failed in its case 2 of 5, seed 7: running it again 2 times\n",
            "\n  seed 7\n  passthrough of http-client to http://127.0.0.1:47193\n  case 2 of 5\n    qty = 4294967295\n  not shrunk (integration suite)\n  failed 2 of 2 re-runs\nat specs/failing.dfl:",
            "spec an-order-of-any-quantity-is-priced: passed\n  cases 5, seed 7\n",
            // A live argument: beside a generated one, which is as without it.
            "spec a-live-argument-reaches-the-sut: passed\n  cases 5, seed 7\n",
            "\n  case 1 of 5\n    qty = 1\n    rt = <redacted rt>\n  not shrunk (integration suite)\n  failed 2 of 2 re-runs\nat specs/live.dfl:",
            // In a record, as JSON, longer than a report shows a body.
            " may:\n    amqp publish amq.direct/orders.priced {\"item\":\"<redacted rt>\",\"qty\":1,\"total\":1250}\n",
            // In what the SUT logs, and in a URL.
            "\nwarning(kwspec_sut): no price for '<redacted rt>': UnexpectedStatus\n",
            "\n  http-client request GET http://upstream.test/price?item=<redacted rt> waited ",
            // In the values of a check, and where they differ.
            "  #S(kwspec-spec-library:orders:priced-order :item \"item=<redacted rt>\" :qty 1 :total 2)\n",
            "    .item: \"<redacted rt>\" ≠ \"item=<redacted rt>\"\n",
            "\n    a-live-argument-in-a-check.rt = <redacted a-live-argument-in-a-check.rt>\n",
        },
        // The report and no more: neither the progress nor the summary.
        .implementer = "spec qty-below-100: failed: check\n" ++
            "  Says that a u32 is below 100.\n" ++
            "  defspec at specs/failing.dfl:24\n" ++
            "  seed 7\n" ++
            "  passthrough of http-client to http://127.0.0.1:47193\n" ++
            "  case 2 of 5\n" ++
            "    qty = 4294967295\n" ++
            "  not shrunk (integration suite)\n" ++
            "  failed 2 of 2 re-runs\n" ++
            "at specs/failing.dfl:26: (check (< qty 100))\n" ++
            "  (< qty 100)\n" ++
            "     |\n" ++
            "     4294967295\n" ++
            "spec a-live-argument-is-not-shown: failed: await-violation\n",
        .more = true,
    },
};

const passing = [_][]const u8{
    "order-is-priced",
    "any-order-is-priced",
    "upstream-failure-is-502",
    "upstream-recovers",
    "each-await-has-its-window",
    "order-effects-in-any-order",
    "a-clause-has-its-own-it",
    "an-await-has-its-own-it",
    "a-handler-ends-with-its-body",
    "a-handler-ends-with-its-let",
    "a-handler-ends-with-its-when",
    "a-handler-ends-with-its-iteration",
    "a-threaded-handler-ends-with-its-iteration",
    "a-threaded-handler-in-no-loop",
    "a-threaded-form-with-an-ex-of-its-own",
    "a-threaded-form-with-an-ex-of-any-type",
    "a-threaded-ex-made-of-the-executor",
    "a-handler-ends-with-its-clause",
    "a-handler-ends-with-its-branch",
    "each-handler-ends-with-its-own-form",
    "a-handler-that-is-a-value",
    "tick-publishes-one-heartbeat",
    "quote-is-answered",
    "any-quote-is-answered",
    "quote-with-no-price-is-not-answered",
    "quote-of-a-text",
    "low-stock-is-published",
    "enough-stock-is-not-published",
    "priced",
    "uses-priced",
    "uses-priced-of-any",
    "hands-on-what-is-at-the-top",
    "used-handlers-last-to-the-end",
    "hands-on-what-has-arguments",
    "used-in-a-step",
    "used-in-a-called",
    "goes-on-with-the-responses",
    "takes-what-it-is-given",
    "uses-what-uses",
    "uses-one-of-another-module",
    "sets-what-another-module-says",
    "sets-what-is-generated",
    "uses-one-that-uses-another-module",
    "uses-one-its-module-does-not-export",
    "uses-a-spec-by-its-bare-name",
    "gives-its-own-it",
    "gives-what-it-narrows",
    "gives-in-a-clause",
    "keeps-the-price-contract",
    "keeps-the-price-contract-for-an-order",
    "keeps-the-refusal-contract",
    "asks-as-the-contract-says",
    "is-quoted-anew",
    "is-quoted-what-the-spec-says",
    "keeps-the-quote-contract",
    "keeps-the-quote-contract-for-an-order",
    "is-told-of-a-low-stock",
    "is-told-what-the-spec-says",
};
/// Those that are there for others to use. Only the suite run runs them by
/// themselves, and `summary` is what it says of each.
const used = [_]struct { spec: []const u8, summary: []const u8 }{
    .{ .spec = "installs-some", .summary = "passed" },
    .{ .spec = "installs-for", .summary = "passed" },
    .{ .spec = "hands-on-one", .summary = "passed" },
    .{ .spec = "fails-once", .summary = "passed" },
    .{ .spec = "returns-early", .summary = "passed" },
    .{ .spec = "used-in-a-used", .summary = "passed" },
    .{ .spec = "gives-up", .summary = "passed" },
    .{ .spec = "below-20", .summary = "failed check" },
    .{ .spec = "uses-below-20", .summary = "blocked by below-20" },
    .{ .spec = "waits-longer", .summary = "passed" },
    .{ .spec = "waits", .summary = "passed" },
    .{ .spec = "awaits-an-order", .summary = "failed await-timeout" },
    .{ .spec = "closes-amqp", .summary = "passed" },
};
/// Those of `passing` that have inputs, their own, a used spec's or a
/// contract's.
const generated = [_][]const u8{
    "any-order-is-priced",
    "any-quote-is-answered",
    "priced",
    "uses-priced-of-any",
    "uses-one-of-another-module",
    "sets-what-another-module-says",
    "sets-what-is-generated",
    "uses-one-that-uses-another-module",
    "uses-one-its-module-does-not-export",
    "gives-its-own-it",
    "gives-what-it-narrows",
    "gives-in-a-clause",
    "keeps-the-price-contract",
    "keeps-the-price-contract-for-an-order",
    "keeps-the-refusal-contract",
    "asks-as-the-contract-says",
    "keeps-the-quote-contract",
};
const rounds = 3;

const Failing = struct {
    spec: []const u8,
    kind: []const u8,
    /// How the form reported starts in specs/failing.dfl: the first after
    /// the spec's `defspec`.
    form: []const u8,
    says: []const []const u8,
    /// The channel of the `on` after `form`, which the report names with its
    /// place; no report names another `on`.
    later: ?[]const u8 = null,
    /// The used spec or the state that `form` is in, not the spec that runs,
    /// and how its `use` or `verify` starts there, the first of that text.
    in: ?[]const u8 = null,
    use: ?[]const u8 = null,
    /// The spec it uses, directly or not, that fails by itself: what a suite
    /// run says instead of `kind` (KWSPEC design §14.3).
    blocked_by: ?[]const u8 = null,
};

const failing = [_]Failing{
    .{ .spec = "qty-below-100", .kind = "check", .form = "(check ", .says = &.{
        "harness: the spec 'qty-below-100' failed in its case 2 of 10, seed 7: looking for smaller inputs",
        "\n  seed 7\n  case 2 of 10\n    qty = 100\n  shrunk from\n    qty = 4294967295\n  fully minimal\n",
        "\n  (< qty 100)\n     |\n     100\n",
    } },
    // 0, the first smaller quantity that is tried, fails as an await does.
    .{ .spec = "none-of-0", .kind = "check", .form = "(check ", .says = &.{
        "\n  case 1 of 10\n    qty = -100\n  shrunk from\n    qty = -2147483648\n  fully minimal\n",
        "\n  (> qty -100)\n     |\n     -100\n",
    } },
    // The first of the two checks on the line is the one that fails from 100 on.
    .{ .spec = "checks-of-a-line", .kind = "check", .form = "(check ", .says = &.{
        "\n  case 2 of 10\n    n = 100\n  shrunk from\n    n = 255\n  fully minimal\n",
    } },
    .{ .spec = "undecodable", .kind = "await-timeout", .form = "(await ", .says = &.{
        "after 2000 ms 0 of 1 records match on amqp\n" ++
            "  1 record on amqp did not decode as shipped-order:\n" ++
            "    amqp publish amq.direct/orders.priced {\"item\":\"mug\",\"qty\":3,\"total\":3750}\n" ++
            "      missing-slot at $.carrier\n" ++
            "  0 other records on amqp in the window\n",
    } },
    // Negative: a record that decodes and fails the predicate is an other
    // one, with nothing between these lines.
    .{ .spec = "refused-as-decoded", .kind = "await-timeout", .form = "(await ", .says = &.{
        "after 2000 ms 0 of 1 records match on amqp\n" ++
            "  1 other records on amqp in the window:\n" ++
            "    amqp publish amq.direct/orders.priced {\"item\":\"mug\",\"qty\":3,\"total\":3750}\n",
    } },
    .{ .spec = "wrong-total", .kind = "check", .form = "(check ", .says = &.{
        "  (= (.total it) 9999)\n" ++
            "     |       |\n" ++
            "     |       #S(kwspec-spec-library:orders:priced-order :item \"mug\" :qty 3 :total 3750)\n" ++
            "     3750\n",
    } },
    .{ .spec = "wrong-item", .kind = "check", .form = "(check ", .says = &.{
        "  (= (.item it) \"cup\")\n" ++
            "     |      |\n" ++
            "     |      #S(kwspec-spec-library:orders:priced-order :item \"mug\" :qty 3 :total 3750)\n" ++
            "     \"mug\"\n",
    } },
    // `=` of two structs shows the slots in which they differ (`kwspec:diff`).
    .{ .spec = "wrong-order", .kind = "check", .form = "(check ", .says = &.{
        "  (= it (make-priced-order :item \"mug\" :qty 2 :total 2500))\n",
        "  the two differ:\n" ++
            "    .qty: 3 ≠ 2\n" ++
            "    .total: 3750 ≠ 2500\n",
    } },
    // It names the request no handler answered (§6.5), which is why. A
    // record has no printed form.
    .{ .spec = "wrong-status", .kind = "check", .form = "(check ", .says = &.{
        "  (= (kwspec:http:status raw) 201)\n" ++
            "     |\n" ++
            "     502\n" ++
            "  http-client request GET http://upstream.test/price?item=mug waited ",
        " ms with no handler\n",
    } },
    // Its timeout_ms is (* 3 100): the SUT gives up after 300 ms, as with "300".
    .{ .spec = "unmatched-request", .kind = "closed-violation", .form = "(closed ", .says = &.{
        "1 records on http-client were matched by no on and no await",
        "http-client request GET http://upstream.test/price?item=mug",
    } },
    .{ .spec = "blocked", .kind = "blocked-send", .form = "(send ", .says = &.{
        "no response in 10000 ms",
        "http-client request GET http://upstream.test/price?item=mug waited ",
        " ms with no handler",
    } },
    // Its handler comes after the send; the one before it takes another path.
    .{ .spec = "late-handler", .kind = "blocked-send", .form = "(send ", .later = "http-client", .says = &.{
        "no response in 10000 ms",
        "http-client request GET http://upstream.test/price?item=mug waited ",
        " ms with no handler\n  an `on` for http-client comes after this form, at ",
    } },
    // The same of an await and of an await-all that time out.
    .{ .spec = "late-handler-await", .kind = "await-timeout", .form = "(await ", .later = "http-client", .says = &.{
        "after 700 ms 0 of 1 records match on amqp",
        " ms with no handler\n" ++
            "  an `on` for http-client comes after this form, at ",
    } },
    .{ .spec = "late-handler-await-all", .kind = "await-timeout", .form = "(await-all ", .later = "http-client", .says = &.{
        "after 700 ms 0 of 1 clauses are met",
        " ms with no handler\n" ++
            "  an `on` for http-client comes after this form, at ",
    } },
    // Negative: the `on` below the await is in the other branch of an `if`.
    .{ .spec = "other-branch-handler", .kind = "await-timeout", .form = "(await ", .says = &.{
        "after 700 ms 0 of 1 records match on amqp",
        "http-client request GET http://upstream.test/price?item=mug waited ",
    } },
    .{ .spec = "never-published", .kind = "await-timeout", .form = "(await ", .says = &.{
        "after 700 ms 0 of 1 records match on amqp",
        "amqp publish amq.direct/sut.heartbeat {\"n\":1}",
    } },
    // The harness's own messages that no consumer took.
    .{ .spec = "undelivered", .kind = "await-timeout", .form = "(await ", .says = &.{
        "after 700 ms 0 of 1 records match on amqp\n  0 other records on amqp in the window\n" ++
            "  amqp deliver amq.direct/orders.qoute {\"item\":\"mug\",\"qty\":3} waited ",
        " ms with no consumer bound for it\n",
    } },
    .{ .spec = "replied-to-nowhere", .kind = "await-timeout", .form = "(await ", .says = &.{
        "  amqp deliver amq.direct {} waited ",
        " ms with no reply-to in the publish it answers\n",
    } },
    .{ .spec = "published-after-all", .kind = "await-violation", .form = "(await ", .says = &.{
        "1 records match, and 0 may",
        "amqp publish amq.direct/orders.priced {\"item\":\"mug\",\"qty\":3,\"total\":3750}",
    } },
    .{ .spec = "one-clause-unmet", .kind = "await-timeout", .form = "(await-all ", .says = &.{
        "after 2000 ms 1 of 2 clauses are met\n" ++
            "  met: (exactly-once amqp priced-order (priced-p raw)): 1 of 1 records match on amqp\n" ++
            "    amqp publish amq.direct/orders.priced {\"item\":\"mug\",\"qty\":3,\"total\":3750}\n" ++
            "  0 other records on amqp in the window\n" ++
            "  unmet: (some amqp (kwspec:amqp:publish-p raw \"amq.direct\" \"sut.heartbeat\")): 0 of 1 records match on amqp\n" ++
            "  1 other records on amqp in the window:\n" ++
            "    amqp publish amq.direct/orders.priced {\"item\":\"mug\",\"qty\":3,\"total\":3750}\n",
    } },
    .{ .spec = "one-clause-violated", .kind = "await-violation", .form = "(await-all ", .says = &.{
        "  (none amqp (priced-p raw)): 1 records match, and 0 may:\n" ++
            "    amqp publish amq.direct/orders.priced {\"item\":\"mug\",\"qty\":3,\"total\":3750}\n",
    } },
    // The second order's record; the first holds.
    .{ .spec = "breaks-an-invariant", .kind = "invariant", .form = "(check ", .says = &.{
        "  the invariant orders-are-small does not hold, the definvariant at specs/failing.dfl:",
        ":\n    No priced order is of 60 or more.\n" ++
            "  (< (.qty it) 60)\n" ++
            "     |     |\n" ++
            "     |     #S(kwspec-spec-library:orders:priced-order :item \"mug\" :qty 60 :total 75000)\n" ++
            "     60\n" ++
            "  of the record\n" ++
            "    amqp publish amq.direct/orders.priced {\"item\":\"mug\",\"qty\":60,\"total\":75000}\n",
    } },
    // A used spec's failure (§14.3), with the form that failed there.
    .{ .spec = "precondition-fails", .kind = "precondition", .form = "(check ", .in = "below-20", .use = "(use below-20 :qty 30)", .blocked_by = "below-20", .says = &.{
        "\n  precondition failed: `below-20`: check\n",
        "\n  (< qty 20)\n     |\n     30\n",
    } },
    // What the second `use` does not give is an input, and made smaller; the
    // one of the first is not.
    .{ .spec = "precondition-of-a-generated", .kind = "precondition", .form = "(check ", .in = "below-20", .use = "(use below-20)", .blocked_by = "below-20", .says = &.{
        "\n  case 1 of 10\n    qty = 1\n    below-20.qty = 20\n  shrunk from\n    qty = 1\n    below-20.qty = 50\n  fully minimal\n",
        "\n  precondition failed: `below-20`: check\n",
    } },
    // D17: the outermost used spec, and those it is in.
    .{ .spec = "precondition-in-a-used", .kind = "precondition", .form = "(check ", .in = "below-20", .use = "(use uses-below-20 :qty 7)", .blocked_by = "below-20", .says = &.{
        "\n    uses-below-20.below-20.qty = 20\n  shrunk from\n    uses-below-20.below-20.qty = 50\n",
        "\n  precondition failed: `uses-below-20` (in `below-20`): check\n",
    } },
    // What a `use` gives a CONFIG takes no input from the spec: 255 is none
    // that it is for.
    .{ .spec = "configures-for-any", .kind = "check", .form = "(check ", .says = &.{
        "\n    n = 10\n  shrunk from\n    n = 255\n  fully minimal\n",
        "\n  (< n 10)\n     |\n     10\n",
    } },
    // What it gives a CONFIG divides by an input, and has a value for 0 too:
    // the harness gets to the check.
    .{ .spec = "configures-by-a-quotient", .kind = "check", .form = "(check ", .says = &.{
        "\n    n = 0\n",
        "\n  (> n 0)\n     |\n     0\n",
    } },
    .{ .spec = "precondition-times-out", .kind = "precondition", .form = "(await ", .in = "awaits-an-order", .use = "(use awaits-an-order)", .blocked_by = "awaits-an-order", .says = &.{
        "\n  precondition failed: `awaits-an-order`: await-timeout\n",
        "\n  after 300 ms 0 of 1 records match on amqp\n",
    } },
    // D17: a used spec's `closed` is of the whole run, and so no precondition.
    .{ .spec = "closed-by-a-used", .kind = "closed-violation", .form = "(closed ", .in = "closes-amqp", .says = &.{
        "\n  1 records on amqp were matched by no on and no await:\n    amqp publish amq.direct/sut.heartbeat ",
    } },
    // Negative: before and after a `use` a failure is the spec's own. A suite
    // run says `blocked` of any that uses a spec that failed.
    .{ .spec = "fails-after-a-use", .kind = "check", .form = "(check ", .blocked_by = "below-20", .says = &.{} },
    .{ .spec = "fails-in-what-it-gives", .kind = "check", .form = "(check ", .blocked_by = "below-20", .says = &.{} },
    // A `verify` (§13.3) shows the contract's response, as written, and the
    // SUT's.
    .{ .spec = "breaks-a-contract", .kind = "check", .form = "(verify ", .says = &.{
        "\n    gives-a-discount.o = #S(kwspec-spec-library:contracts:order-request :item \"\" :qty 1)\n  shrunk from\n",
        "\n  the response is not that of the contract `gives-a-discount`:\n" ++
            "    (response http (http:status 201) priced-order (< (.total it) 1250))\n" ++
            "  it is\n" ++
            "    public response 201 {\"item\":\"\",\"qty\":1,\"total\":1250}\n",
    } },
    .{ .spec = "breaks-a-contract-by-its-type", .kind = "check", .form = "(verify ", .says = &.{
        "\n  the response is not that of the contract `says-who-ships`:\n" ++
            "    (response http (http:status 201) shipped-order)\n" ++
            "  it is\n" ++
            "    public response 201 {\"item\":\"mug\",\"qty\":3,\"total\":3750}\n" ++
            "      it did not decode as shipped-order: missing-slot at $.carrier\n",
    } },
    .{ .spec = "breaks-a-contract-by-its-status", .kind = "check", .form = "(verify ", .says = &.{
        "\n  the response is not that of the contract `takes-an-order`:\n" ++
            "    (response http (http:status 202) string)\n" ++
            "  it is\n" ++
            "    public response 502 {\"error\":\"upstream\"}\n" ++
            "  http-client request GET http://upstream.test/price?item=mug waited ",
    } },
    .{ .spec = "leaves-a-contract-unanswered", .kind = "await-timeout", .form = "(verify ", .later = "http-client", .says = &.{
        "\n  no response in 10000 ms, and the contract `takes-an-order` has one:\n" ++
            "    (response http (http:status 202) string)\n" ++
            "  http-client request GET http://upstream.test/price?item=mug waited ",
    } },
    // A state's failure is that of a used spec, and no contract is named.
    .{ .spec = "is-not-in-the-state", .kind = "precondition", .form = "(await ", .in = "upstream-was-asked", .use = "(verify asks-first)", .says = &.{
        "\n  precondition failed: `upstream-was-asked`: await-timeout\n",
        "\n  after 300 ms 0 of 1 records match on http-client\n",
    } },
    // What an `(on CHANNEL (contract NAME))` answers (§13.3) is of the seed
    // alone, and new for each request.
    .{ .spec = "says-what-a-contract-answered", .kind = "check", .form = "(check ", .says = &.{
        "\n  (= (length totals) 0)\n     |       |\n     |       (2064618665 4294967295 1 2147483647)\n     4\n",
    } },
    // A request that is not the contract's has no answer, as without it.
    .{ .spec = "asks-what-the-contract-has-not", .kind = "check", .form = "(check ", .says = &.{
        "\n     502\n  http-client request GET http://upstream.test/price?item=cup waited ",
        " ms with no handler\n",
    } },
    // Over the broker the response is a publish.
    .{ .spec = "breaks-a-contract-over-the-broker", .kind = "check", .form = "(verify ", .says = &.{
        "\n    quotes-a-discount.back = \"a\"\n  shrunk from\n",
        "\n  the response is not that of the contract `quotes-a-discount`:\n" ++
            "    (response amqp priced-order (< (.total it) 1250))\n" ++
            "  it is\n" ++
            "    amqp publish amq.direct/a {\"item\":\"\",\"qty\":1,\"total\":1250}\n",
    } },
    .{ .spec = "leaves-a-message-unanswered", .kind = "await-timeout", .form = "(verify ", .says = &.{
        "\n  no response in 10000 ms, and the contract `quotes-without-a-price` has one:\n" ++
            "    (response amqp string)\n" ++
            "  it is a publish to amq.direct/quotes.back in the message's trace\n" ++
            "  0 other records on amqp in the window\n",
    } },
    .{ .spec = "crash", .kind = "crash", .form = "(await (some ", .says = &.{
        "the SUT ended while this form ran",
        "its last KWEV record: event ",
        "its last KWRC record: amqp publish amq.direct/sut.heartbeat {\"n\":1}",
        "info(server): [0] Starting",
    } },
    .{ .spec = "crash-at-startup", .kind = "crash", .form = "(send ", .says = &.{
        "the SUT ended while this form ran: exit status 1",
        "error: InvalidCharacter",
    } },
    .{ .spec = "undelivered-to-its-own-exchange", .kind = "await-timeout", .form = "(await ", .says = &.{
        "  amqp deliver orders/sales.invoice {} waited ",
        " ms with no consumer bound for it\n",
    } },
};

/// A file of test/ext-fixtures/refused that must not compile, here without
/// kwspec's extension; ext_test.zig compiles it with it.
const Fixture = struct {
    name: []const u8,
    errors: []const struct {
        /// The first text of the file on the error's line; null: any line.
        at: ?[]const u8 = null,
        says: []const u8,
    },
};

const refused = "argument type mismatch for 'clause of kwspec:refused' — expected ";

const fixtures = [_]Fixture{
    // `effect_outside_bound`, as `dfl --check` words it.
    .{ .name = "impure-predicate-defun", .errors = &.{
        .{ .says = "effect outside its with-effects bound in 'kwspec:fixtures:impure-predicate:impure'" },
        .{ .says = "effect outside its with-effects bound in 'kwspec:fixtures:impure-predicate:impure-clause'" },
        .{ .says = "loud-p has io, but the with-effects around it allows alloc" },
    } },
    .{ .name = "await-all-clauses", .errors = &.{
        .{ .at = "(named-none ", .says = refused ++ "kwspec:some-or-exactly-once-clause" },
        .{ .at = "((named-count ", .says = refused ++ "kwspec:some-or-exactly-once-clause" },
        .{ .at = "(most ", .says = refused ++ "kwspec:host:quantifier" },
        .{ .at = "(named-most ", .says = refused ++ "kwspec:host:quantifier" },
        .{ .at = "(count amqp", .says = refused ++ "kwspec:host:quantifier" },
        .{ .at = "(exactly-once amqp)", .says = refused ++ "kwspec:await-all-clause" },
    } },
    .{ .name = "await-all-empty", .errors = &.{
        .{ .at = "() ;!", .says = "expected a form, found the empty list" },
    } },
};

const usage = "usage: harness (--spec NAME | --all | --list | [--all] (--must-fail NAME)...) [--sut PATH] [--seed S] [--cases N] [--report DIR] [--capture DIR] [--record] [--secret-config FILE]\n";

const Runner = struct {
    arena: std.mem.Allocator,
    io: std.Io,
    failures: usize = 0,

    fn run(r: *Runner, argv: []const []const u8) !std.process.RunResult {
        return r.runIn(".", argv);
    }

    fn runIn(r: *Runner, dir: []const u8, argv: []const []const u8) !std.process.RunResult {
        return std.process.run(r.arena, r.io, .{ .argv = argv, .cwd = .{ .path = dir } });
    }

    fn wrong(r: *Runner, comptime fmt: []const u8, args: anytype) void {
        r.failures += 1;
        std.debug.print("specs_test: " ++ fmt ++ "\n", args);
    }

    fn expect(r: *Runner, name: []const u8, text: []const u8, wanted: []const u8) void {
        if (std.mem.find(u8, text, wanted) == null) r.wrong("{s}: no \"{s}\" in\n{s}", .{ name, wanted, text });
    }

    /// The line of the byte `at` of `source`.
    fn lineOf(source: []const u8, at: usize) usize {
        return std.mem.countScalar(u8, source[0..at], '\n') + 1;
    }
};

/// What the summary of a suite run says of `spec`, by the lists above; null
/// when none has it.
fn summaryOf(arena: std.mem.Allocator, spec: []const u8) !?[]const u8 {
    for (passing) |name| if (std.mem.eql(u8, name, spec)) return "passed";
    for (failing) |f| if (std.mem.eql(u8, f.spec, spec)) return if (f.blocked_by) |by| try arena.print("blocked by {s}", .{by}) else try arena.print("failed {s}", .{f.kind});
    for (used) |u| if (std.mem.eql(u8, u.spec, spec)) return u.summary;
    return null;
}

/// Whether a defspec of `spec` starts on the line `number` of `source`,
/// wherever on it and however its parts are spaced.
fn isDefspecAt(source: []const u8, spec: []const u8, number: []const u8) bool {
    var lines = std.mem.splitScalar(u8, source, '\n');
    const n = std.fmt.parseInt(usize, number, 10) catch return false;
    if (n == 0) return false;
    for (1..n) |_| _ = lines.next() orelse return false;
    const text = lines.rest();
    for (text[0 .. std.mem.findScalar(u8, text, '\n') orelse text.len], 1..) |c, after| {
        if (c != '(') continue;
        const head, const rest = word(text[after..]);
        if (!std.mem.eql(u8, head, "defspec") and !std.mem.endsWith(u8, head, ":defspec")) continue;
        if (std.mem.eql(u8, word(rest)[0], spec)) return true;
    }
    return false;
}

/// The first word of `text`, after blanks and comments, and what follows it.
fn word(text: []const u8) struct { []const u8, []const u8 } {
    var i: usize = 0;
    while (i < text.len) switch (text[i]) {
        ' ', '\t', '\r', '\n' => i += 1,
        ';' => i = std.mem.findScalarPos(u8, text, i, '\n') orelse text.len,
        '#' => i = if (std.mem.findPos(u8, text, i, "|#")) |end| end + 2 else text.len,
        else => break,
    };
    const end = std.mem.findAnyPos(u8, text, i, " \t\r\n()[]\";") orelse text.len;
    return .{ text[i..end], text[end..] };
}

/// The specs `--list` names, in its order. Each is in one of the lists above
/// and each of those is there, once, with its place. What `--list` makes of a
/// docstring is for ext_test.zig, which has one it knows.
fn listed(r: *Runner, harness: []const u8) ![]const []const u8 {
    const got = try r.run(&.{ harness, "--list" });
    if (!std.meta.eql(got.term, .{ .exited = 0 }) or got.stderr.len > 0) r.wrong("--list: {f}\n{s}", .{ got.term, got.stderr });
    var names: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.tokenizeScalar(u8, got.stdout, '\n');
    while (lines.next()) |line| {
        var parts = std.mem.splitScalar(u8, line, '\t');
        const name = parts.first();
        const site = parts.next() orelse "";
        if (parts.next() == null or parts.next() != null) r.wrong("--list: not a name, a place and a docstring: {s}", .{line});
        for (names.items) |other| if (std.mem.eql(u8, name, other)) r.wrong("--list names {s} twice", .{name});
        try names.append(r.arena, name);
        if (try summaryOf(r.arena, name) == null) r.wrong("{s} ({s}) is in no list of specs_test.zig", .{ name, site });
        const file = std.mem.cutScalar(u8, site, ':') orelse .{ site, "" };
        const source = std.Io.Dir.cwd().readFileAlloc(r.io, try r.arena.print("{s}/{s}", .{ package, file[0] }), r.arena, .unlimited) catch "";
        if (!isDefspecAt(source, name, file[1])) r.wrong("--list: not the place of {s}: {s}", .{ name, line });
    }
    const wanted = passing.len + failing.len + used.len;
    if (names.items.len != wanted) r.wrong("--list has {d} specs, and the lists of specs_test.zig {d}:\n{s}", .{ names.items.len, wanted, got.stdout });
    return names.items;
}

/// The harness of the spec package in `dir`, which `dfl build harness` makes,
/// or null when it does not build. It says where the executable is; its
/// directory is named by a hash.
fn build(r: *Runner, dfl: []const u8, dir: []const u8) !?[]const u8 {
    const built = try std.process.run(r.arena, r.io, .{ .argv = &.{ dfl, "build", "harness" }, .cwd = .{ .path = dir } });
    const said = "executable 'harness' (";
    const at = std.mem.find(u8, built.stderr, said);
    if (!built.term.success() or at == null) {
        std.debug.print("specs_test: dfl build of {s} fails:\n{s}\n", .{ dir, built.stderr });
        return null;
    }
    const cache = std.mem.cutScalar(u8, built.stderr[at.? + said.len ..], ')').?[0];
    return try r.arena.print("{s}/{s}/zig-out/bin/harness{s}", .{ dir, cache, @import("builtin").target.exeFileExt() });
}

/// Where the test has the harness write its reports.
const work = "zig/.zig-cache/specs_test";

/// The two files `--report` wrote to `work`. The gate's has all that the
/// harness said, `got`: each line of the one stream and of the other, in its
/// order.
fn reports(r: *Runner, name: []const u8, got: std.process.RunResult) !struct { gate: []const u8, implementer: []const u8 } {
    const cwd = std.Io.Dir.cwd();
    const gate_txt = try cwd.readFileAlloc(r.io, work ++ "/gate.txt", r.arena, .unlimited);
    var out = got.stdout;
    var err = got.stderr;
    var at: usize = 0;
    while (std.mem.findScalarPos(u8, gate_txt, at, '\n')) |end| : (at = end + 1) {
        const line = gate_txt[at .. end + 1];
        const from = if (std.mem.startsWith(u8, out, line)) &out else if (std.mem.startsWith(u8, err, line)) &err else {
            r.wrong("{s}: neither stream has next the line of gate.txt \"{s}\"", .{ name, line });
            break;
        };
        from.* = from.*[line.len..];
    } else if (at < gate_txt.len or out.len > 0 or err.len > 0) r.wrong("{s}: gate.txt ends before\n{s}{s}", .{ name, out, err });
    return .{ .gate = gate_txt, .implementer = try cwd.readFileAlloc(r.io, work ++ "/implementer.txt", r.arena, .unlimited) };
}

/// Runs the suite of a package of `beside`: `--list` names the specs that
/// `--all` runs, those of `ran` and no other.
fn suiteBeside(r: *Runner, harness: []const u8, sut: []const u8, b: @TypeOf(beside[0])) !void {
    const list = try r.run(&.{ harness, "--list" });
    if (!std.meta.eql(list.term, .{ .exited = 0 })) r.wrong("{s} --list: {f}\n{s}", .{ b.package, list.term, list.stderr });
    var listed_lines = std.mem.tokenizeScalar(u8, list.stdout, '\n');
    var ran_lines = std.mem.tokenizeScalar(u8, b.ran, '\n');
    while (ran_lines.next()) |line| {
        // The totals have no tab, and no spec.
        const name, _ = std.mem.cutScalar(u8, line, '\t') orelse break;
        const got = std.mem.sliceTo(listed_lines.next() orelse "", '\t');
        if (!std.mem.eql(u8, got, name)) r.wrong("{s} --list: not {s} but \"{s}\"\n{s}", .{ b.package, name, got, list.stdout });
    }
    if (listed_lines.next() != null) r.wrong("{s} --list names more than its specs:\n{s}", .{ b.package, list.stdout });

    const got = try r.run(&.{ harness, "--all", "--seed", "7", "--sut", sut, "--report", work });
    if (!std.meta.eql(got.term, .{ .exited = b.exit }) or !std.mem.eql(u8, got.stdout, b.ran))
        r.wrong("{s} --all: {f}\n{s}{s}", .{ b.package, got.term, got.stdout, got.stderr });
    for (b.says) |text| r.expect(b.package, got.stderr, text);
    const written = try reports(r, b.package, got);
    if (!std.mem.startsWith(u8, written.implementer, b.implementer) or (!b.more and written.implementer.len > b.implementer.len)) r.wrong("{s}: implementer.txt is\n{s}not\n{s}", .{ b.package, written.implementer, b.implementer });
    noSecret(r, b.package, got, written.gate, written.implementer);
    if (std.mem.find(u8, got.stderr, "shrunk from") != null and std.mem.find(u8, got.stderr, "(integration suite)") != null) r.wrong("{s}: made something smaller:\n{s}", .{ b.package, got.stderr });
}

/// What each value of test/integration-specs/specs/live.dfl has, several times.
const secret = "s3cr3t";

/// The live arguments of the integration suite (design §10.3), whose harness
/// is `harness`: their values are in nothing that it writes, and it asks for
/// them before it starts a SUT.
fn live(r: *Runner, harness: []const u8, sut: []const u8) !void {
    const reaches = "a-live-argument-reaches-the-sut";
    const no_value = "environment: the spec '" ++ reaches ++ "': token made no value for the live argument rt of its case 1 of 5, seed 7\n";
    for ([_]struct { argv: []const []const u8, exit: u8, out: []const u8 = "", err: []const u8, implementer: bool = false }{
        .{ .argv = &.{ "--spec", reaches, "--sut", sut }, .exit = 0, .err = "spec " ++ reaches ++ ": passed\n  cases 5, seed 7\n" },
        .{ .argv = &.{ "--spec", reaches, "--sut", sut, "--secret-config", "store.json" }, .exit = 0, .err = "spec " ++ reaches ++ ": passed\n  cases 5, seed 7\n" },
        // The FILE is what the function goes by, and the SUT is not started.
        .{ .argv = &.{ "--spec", reaches, "--sut", sut, "--secret-config", "down" }, .exit = 3, .err = no_value },
        .{ .argv = &.{ "--spec", reaches, "--sut", "no-such-sut", "--secret-config", "down" }, .exit = 3, .err = no_value },
        .{
            .argv = &.{ "--must-fail", reaches, "--sut", sut, "--secret-config", "down" },
            .exit = 3,
            .out = reaches ++ "\tenvironment\nmust-fail " ++ reaches ++ ": does not fail on the unmodified app (environment)\n" ++
                "1 specs: 0 passed, 0 failed, 0 blocked, 0 harness error, 1 environment; seed 7\n",
            .err = no_value,
        },
        .{ .argv = &.{ "--spec", "a-live-argument-in-a-crash", "--sut", sut }, .exit = 1, .err = "", .implementer = true },
    }) |case| {
        const got = try r.run(try std.mem.concat(r.arena, []const u8, &.{ &.{ harness, "--seed", "7", "--report", work }, case.argv }));
        if (!std.meta.eql(got.term, .{ .exited = case.exit }) or !std.mem.eql(u8, got.stdout, case.out) or (case.err.len > 0 and !std.mem.eql(u8, got.stderr, case.err)))
            r.wrong("{s} {s}: {f}\n{s}{s}", .{ case.argv[1], case.argv[case.argv.len - 1], got.term, got.stdout, got.stderr });
        const written = try reports(r, case.argv[1], got);
        if (case.implementer != (std.mem.count(u8, written.implementer, "<redacted rt>") == 2)) r.wrong("{s}: implementer.txt is\n{s}", .{ case.argv[1], written.implementer });
        noSecret(r, case.argv[1], got, written.gate, written.implementer);
    }
    const empty = try r.run(&.{ harness, "--spec", reaches, "--sut", sut, "--secret-config", "" });
    if (!std.meta.eql(empty.term, .{ .exited = 2 }) or !std.mem.eql(u8, empty.stderr, usage)) r.wrong("an empty --secret-config: {f}\n{s}", .{ empty.term, empty.stderr });
}

fn noSecret(r: *Runner, name: []const u8, got: std.process.RunResult, gate_txt: []const u8, implementer: []const u8) void {
    for ([_][]const u8{ got.stdout, got.stderr, gate_txt, implementer }) |text| {
        if (std.mem.find(u8, text, secret) != null) r.wrong("{s}: there is a secret in\n{s}", .{ name, text });
    }
}

/// `dfl test` alone, in the package of `b`, runs its suite. The package takes
/// the SUT from `zig-out/bin` at the top of the repo, whatever `-Dsut` says:
/// with one there it passes, and without one no spec comes to a verdict.
fn dflTest(r: *Runner, dfl: []const u8, b: @TypeOf(beside[0])) !void {
    const sut = for ([_][]const u8{ "../../zig-out/bin/kwspec-sut.exe", "../../zig-out/bin/kwspec-sut" }) |path| {
        std.Io.Dir.cwd().access(r.io, path, .{}) catch continue;
        break true;
    } else false;
    const specs = std.mem.count(u8, b.ran, "\t");
    const totals = if (sut)
        try r.arena.print("{d} specs: {d} passed, {d} failed, {d} blocked, 0 harness error, 0 environment", .{ specs, std.mem.count(u8, b.ran, "\tpassed\n"), std.mem.count(u8, b.ran, "\tfailed "), std.mem.count(u8, b.ran, "\tblocked ") })
    else
        try r.arena.print("{0d} specs: 0 passed, 0 failed, 0 blocked, 0 harness error, {0d} environment", .{specs});
    const got = try std.process.run(r.arena, r.io, .{ .argv = &.{ dfl, "test" }, .cwd = .{ .path = b.package } });
    if (!std.meta.eql(got.term, .{ .exited = if (sut) 0 else 1 })) r.wrong("dfl test of {s}: {f}\n{s}", .{ b.package, got.term, got.stderr });
    r.expect(b.package, got.stderr, totals);
}

/// Runs the suite once; what it says on its standard error.
fn suite(r: *Runner, harness: []const u8, sut: []const u8, specs: []const []const u8) ![]const u8 {
    const got = try r.run(&.{ harness, "--all", "--seed", "7", "--sut", sut, "--report", work });
    if (!std.meta.eql(got.term, .{ .exited = 1 })) r.wrong("--all: {f}", .{got.term});
    const written = try reports(r, "--all", got);
    if (!std.mem.eql(u8, written.gate, written.implementer)) r.wrong("--all: gate.txt and implementer.txt differ:\n{s}", .{written.implementer});
    var passes: usize = 0;
    var blocks: usize = 0;
    var lines = std.mem.splitScalar(u8, got.stdout, '\n');
    for (specs) |spec| {
        const summary = try summaryOf(r.arena, spec) orelse continue;
        if (std.mem.eql(u8, summary, "passed")) passes += 1;
        if (std.mem.startsWith(u8, summary, "blocked by ")) blocks += 1;
        const wanted = try r.arena.print("{s}\t{s}", .{ spec, summary });
        const line = lines.next() orelse "";
        if (!std.mem.eql(u8, line, wanted)) r.wrong("--all: not \"{s}\" but \"{s}\"", .{ wanted, line });
    }
    const totals = try r.arena.print("{d} specs: {d} passed, {d} failed, {d} blocked, 0 harness error, 0 environment; seed 7\n", .{ specs.len, passes, specs.len - passes - blocks, blocks });
    if (!std.mem.eql(u8, lines.rest(), totals)) r.wrong("--all: not \"{s}\" at the end but \"{s}\"", .{ totals, lines.rest() });
    if (r.failures > 0) std.debug.print("specs_test: --all says\n{s}{s}", .{ got.stdout, got.stderr });
    return got.stderr;
}

/// The gate for new specs (design §2.2): runs `named` with `--must-fail`,
/// and wants the exit status `status` and that the specs of `runs` ran, in
/// this order, each once, and ended as `summary` says.
fn gate(r: *Runner, harness: []const u8, sut: []const u8, named: []const []const u8, status: u8, runs: []const struct { spec: []const u8, summary: []const u8 }) !void {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(r.arena, &.{ harness, "--seed", "7", "--sut", sut });
    for (named) |spec| try argv.appendSlice(r.arena, &.{ "--must-fail", spec });
    const got = try r.run(argv.items);

    var wanted: std.ArrayList(u8) = .empty;
    var counts: struct { passed: usize = 0, failed: usize = 0, blocked: usize = 0, environment: usize = 0 } = .{};
    for (runs) |one| {
        try wanted.print(r.arena, "{s}\t{s}\n", .{ one.spec, one.summary });
        const blocked = std.mem.startsWith(u8, one.summary, "blocked by ");
        const failed = blocked or std.mem.startsWith(u8, one.summary, "failed ");
        if (blocked) counts.blocked += 1 else if (failed) counts.failed += 1 else if (std.mem.eql(u8, one.summary, "passed")) counts.passed += 1 else counts.environment += 1;
        for (named) |spec| {
            if (!std.mem.eql(u8, spec, one.spec)) continue;
            if (failed)
                try wanted.print(r.arena, "must-fail {s}: ok\n", .{spec})
            else
                try wanted.print(r.arena, "must-fail {s}: does not fail on the unmodified app ({s})\n", .{ spec, one.summary });
            break;
        }
    }
    try wanted.print(r.arena, "{d} specs: {d} passed, {d} failed, {d} blocked, 0 harness error, {d} environment; seed 7\n", .{ runs.len, counts.passed, counts.failed, counts.blocked, counts.environment });
    if (!std.meta.eql(got.term, .{ .exited = status }) or !std.mem.eql(u8, got.stdout, wanted.items))
        r.wrong("--must-fail: {f}, not {d}, and\n{s}not\n{s}\n{s}", .{ got.term, status, got.stdout, wanted.items, got.stderr });
}

/// Of the report of `spec` in `text`, the lines up to that of the form which
/// failed: its inputs too, and nothing that another run says otherwise.
fn reportOf(arena: std.mem.Allocator, text: []const u8, spec: []const u8) ![]const u8 {
    const start = std.mem.find(u8, text, try arena.print("spec {s}: failed: ", .{spec})) orelse return "";
    const at = std.mem.findPos(u8, text, start, "\nat ") orelse return "";
    return text[start .. std.mem.findScalarPos(u8, text, at + 1, '\n') orelse text.len];
}

/// The end a SUT writes to of the channel `fds` names.
fn writesTo(fds: []const u8) !std.Io.File {
    const fd = try std.fmt.parseInt(usize, fds[std.mem.findScalar(u8, fds, ',').? + 1 ..], 10);
    return .{
        .handle = if (@import("builtin").target.os.tag == .windows) @ptrFromInt(fd) else @intCast(fd),
        .flags = .{ .nonblocking = false },
    };
}

/// As the SUT of a harness, whose control and AMQP channels `control` and
/// `amqp` name: binds `sales.*` on the exchange `orders`, closes the end it
/// would answer control calls on, and nothing else, and outlives the 10
/// seconds a `send` waits.
fn closesControl(io: std.Io, control: []const u8, amqp: []const u8) !u8 {
    var buffer: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    // The one in doubt first: the harness may deliver before it reads the other.
    try w.writeAll("KWRC" ++ .{4} ++ @as([8]u8, @splat(0)) ++ .{ 4, 0 } ++ "amqp");
    try bind(&w, "audit");
    try bind(&w, "sales.invoice");
    try (try writesTo(amqp)).writeStreamingAll(io, w.buffered());
    (try writesTo(control)).close(io);
    try io.sleep(.fromSeconds(30), .awake);
    return 0;
}

/// Writes the `bind` of a consumer to `key` of the exchange orders, as KWRC v4
/// (`kw-core`'s KWRC.md).
fn bind(w: *std.Io.Writer, key: []const u8) !void {
    const start = w.end;
    // The length, the op, and a correlation id.
    try w.writeInt(u32, 0, .little);
    try w.writeAll(&(.{ 5, 0, 32 } ++ @as([32]u8, @splat(1))));
    // The queue, the routing key, the exchange, the channel, the consumer's tag.
    for ([_]?[]const u8{ null, key, "orders", null, key }) |field| if (field) |text| {
        try w.writeInt(u32, @intCast(text.len), .little);
        try w.writeAll(text);
    } else try w.writeByte(0);
    std.mem.writeInt(u32, w.buffer[start..][0..4], @intCast(w.end - start - 4), .little);
    try w.writeInt(u32, std.hash.crc.@"CRC-32/ISCSI".hash(w.buffer[start..w.end]), .little);
}

/// The `contents` of the package in `dir`, which `dfl test` runs, is
/// `run-specs`, which gives `--must-fail` for each of `named` and for no other
/// spec.
fn mustFail(r: *Runner, dir: []const u8, named: []const []const u8) !void {
    const file = try std.Io.Dir.cwd().readFileAlloc(r.io, try r.arena.print("{s}/package.dfl", .{dir}), r.arena, .unlimited);
    r.expect(dir, file, "(contents (run-specs)))");
    const times = std.mem.count(u8, file, "\"--must-fail\" \"");
    if (times != named.len) r.wrong("{s}/package.dfl: {d} --must-fail, not {d}", .{ dir, times, named.len });
    for (named) |spec| r.expect(dir, file, try r.arena.print("\"--must-fail\" \"{s}\"", .{spec}));
}

/// The spec package of those that pass a request on. Not one of `beside`: its
/// upstream is this program (`Upstream`), so its `contents` runs no test.
const passed_on: @TypeOf(beside[0]) = .{
    .package = "test/passthrough-specs",
    .exit = 1,
    .ran = "a-real-price-is-taken\tpassed\n" ++
        "a-redirect-is-the-suts\tpassed\n" ++
        "a-real-failure-is-passed-on\tpassed\n" ++
        "one-is-real-and-one-is-not\tpassed\n" ++
        "the-second-is-real\tpassed\n" ++
        "a-slow-price-is-taken\tpassed\n" ++
        "a-price-too-late-is-502\tpassed\n" ++
        "a-delayed-price-is-not-free\tfailed check\n" ++
        "8 specs: 7 passed, 1 failed, 0 blocked, 0 harness error, 0 environment; seed 7\n",
    .says = &.{},
    .implementer = "spec a-delayed-price-is-not-free: failed: check\n" ++
        "  Says that a slow price costs nothing, which it does not.\n" ++
        "  defspec at specs/passthrough.dfl:115\n" ++
        "  seed 7\n" ++
        "  passthrough of http-client to http://127.0.0.1:47193\n" ++
        "  fault on http-client: delay 300 ms\n" ++
        "  failed 2 of 2 re-runs\n" ++
        "at specs/passthrough.dfl:119: (check (= (kwspec:http:status raw) 200))\n" ++
        "  (= (kwspec:http:status raw) 200)\n" ++
        "     |\n" ++
        "     201\n",
};

/// The upstream of `passed_on` and of test/capture-specs/, whose suites have
/// its port.
const Upstream = struct {
    const port = 47193;

    arena: std.mem.Allocator,
    io: std.Io,
    listener: std.Io.net.Server,
    /// The heads of the requests, in the order they came.
    got: std.ArrayList([]const u8) = .empty,

    fn serve(up: *Upstream) void {
        while (true) {
            const conn = up.listener.accept(up.io) catch return;
            defer conn.close(up.io);
            up.answer(conn) catch |err| std.debug.print("specs_test: the upstream: {t}\n", .{err});
        }
    }

    /// Only a request for a token has a body, which is not looked at.
    fn answer(up: *Upstream, conn: std.Io.net.Stream) !void {
        var buffer: [4096]u8 = undefined;
        var reader = conn.reader(up.io, &buffer);
        var head: std.ArrayList(u8) = .empty;
        while (!std.mem.endsWith(u8, head.items, "\r\n\r\n")) try head.appendSlice(up.arena, try reader.interface.takeDelimiterInclusive('\n'));
        try up.got.append(up.arena, head.items);
        var writer = conn.writer(up.io, &.{});
        if (std.mem.startsWith(u8, head.items, "GET /price?item=moved ")) {
            try writer.interface.writeAll("HTTP/1.1 302 Found\r\nLocation: /price?item=mug\r\nContent-Length: 0\r\n\r\n");
        } else if (std.mem.startsWith(u8, head.items, "GET /price?item=broken ")) {
            try writer.interface.writeAll("HTTP/1.1 103 Early Hints\r\nLink: </price>\r\n\r\nHTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\n\r\n");
        } else if (for (idp) |page| {
            if (std.mem.startsWith(u8, head.items, page.request)) break page;
        } else null) |page| {
            const length = "content-length: ";
            if (std.ascii.findIgnoreCase(head.items, length)) |at| {
                const end = std.mem.findScalarPos(u8, head.items, at, '\r').?;
                try reader.interface.discardAll(try std.fmt.parseInt(usize, head.items[at + length.len .. end], 10));
            }
            // No two responses have the same date.
            try writer.interface.print("HTTP/1.1 200 OK\r\nDate: {d}\r\nSet-Cookie: sid=" ++ secret ++ "\r\nContent-Type: {s}\r\nContent-Length: {d}\r\n\r\n{s}", .{ up.got.items.len, page.type, page.body.len, page.body });
        } else {
            // When it answers, on the clock of the specs' `std:time:now`.
            try writer.interface.print("HTTP/1.1 200 OK\r\nX-Upstream: real\r\nX-Answered-At: {d}\r\nContent-Type: application/json\r\nTransfer-Encoding: chunked\r\n\r\nd\r\n{{\"price\":200}}\r\n0\r\n\r\n", .{std.Io.Timestamp.now(up.io, .real).toMilliseconds()});
        }
    }
};

/// What the upstream of test/capture-specs/ answers.
const idp = [_]struct { request: []const u8, type: []const u8 = "application/json", body: []const u8 }{
    .{ .request = "GET /.well-known/openid-configuration ", .body = "{\"issuer\": \"http://idp.test\"}\n" },
    .{ .request = "POST /token ", .body = "{\"access_token\":\"" ++ secret ++ "-at\",\"token_type\":\"Bearer\",\"expires_in\":300,\"refresh_token\":\"" ++ secret ++ "-rt\"}" },
    .{ .request = "GET /me ", .body = "{\"name\":\"ann\"}" },
    .{ .request = "GET /userinfo?access_token=" ++ secret ++ "-", .body = "{\"name\":\"" ++ secret ++ "\"}" },
    .{ .request = "GET /page ", .type = "text/html", .body = "<p>" ++ secret ++ "</p>" },
};

/// As the SUT of test/capture-specs/, whose http-client has the channel `fds`:
/// sends the request that its config has, and one for /answered once there is a
/// response to it.
fn asksIdp(io: std.Io, arena: std.mem.Allocator, fds: []const u8) !u8 {
    const Config = struct { method: []const u8, url: []const u8, body: []const u8, authorization: []const u8, @"api-key": []const u8 };
    // The harness names it after the executable, which zig/build.zig names.
    const config = try std.json.parseFromSliceLeaky(Config, arena, try std.Io.Dir.cwd().readFileAlloc(io, "specs_test.json", arena, .unlimited), .{ .ignore_unknown_fields = true });
    const to = try writesTo(fds);
    var from = to;
    const fd = try std.fmt.parseInt(usize, fds[0..std.mem.findScalar(u8, fds, ',').?], 10);
    from.handle = if (@import("builtin").target.os.tag == .windows) @ptrFromInt(fd) else @intCast(fd);

    var buffer: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    try w.writeAll("KWRC" ++ .{4} ++ @as([8]u8, @splat(0)) ++ .{ 11, 0 } ++ "http-client");
    try ask(&w, config.method, config.url, config.body, &.{ .{ "authorization", config.authorization, 0 }, .{ "x-api-key", config.@"api-key", 1 } });
    try to.writeStreamingAll(io, w.buffered());

    var reading: [4096]u8 = undefined;
    var reader = from.readerStreaming(io, &reading);
    const r = &reader.interface;
    // The recording's header, then the response and its CRC.
    try r.discardAll(4 + 1 + 8);
    try r.discardAll(try r.takeInt(u16, .little));
    try r.discardAll(try r.takeInt(u32, .little) + 4);
    w = .fixed(&buffer);
    try ask(&w, "GET", "http://idp.test/answered", "", &.{});
    try to.writeStreamingAll(io, w.buffered());
    try io.sleep(.fromSeconds(30), .awake);
    return 0;
}

/// Writes a `request` of the driver http-client, with those of `headers` that
/// have a value: a name, that, and 1 for one that is secret.
fn ask(w: *std.Io.Writer, method: []const u8, url: []const u8, body: []const u8, headers: []const struct { []const u8, []const u8, u8 }) !void {
    const start = w.end;
    try w.writeInt(u32, 0, .little);
    try w.writeAll(&(.{ 1, 0, 32 } ++ @as([32]u8, @splat(1))));
    try string(w, method);
    try string(w, url);
    var count: u32 = @intFromBool(body.len > 0);
    for (headers) |h| count += @intFromBool(h[1].len > 0);
    try w.writeInt(u32, count, .little);
    var secrets: std.ArrayList(u8) = .empty;
    var marks: [8]u8 = undefined;
    secrets = .initBuffer(&marks);
    for (headers) |h| if (h[1].len > 0) {
        try string(w, h[0]);
        try w.writeByte(0);
        try string(w, h[1]);
        secrets.appendAssumeCapacity(h[2]);
    };
    if (body.len > 0) {
        try string(w, "content-type");
        try w.writeByte(0);
        try string(w, "application/x-www-form-urlencoded");
        secrets.appendAssumeCapacity(0);
        try w.writeByte(1);
        try string(w, body);
    } else try w.writeByte(0);
    try string(w, "route");
    try string(w, secrets.items);
    std.mem.writeInt(u32, w.buffer[start..][0..4], @intCast(w.end - start - 4), .little);
    try w.writeInt(u32, std.hash.crc.@"CRC-32/ISCSI".hash(w.buffer[start..w.end]), .little);
}

fn string(w: *std.Io.Writer, text: []const u8) !void {
    try w.writeInt(u32, @intCast(text.len), .little);
    try w.writeAll(text);
}

/// Every file under `path` with what it has, by name.
fn filesUnder(r: *Runner, path: []const u8) ![]const u8 {
    var dir = try std.Io.Dir.cwd().openDir(r.io, path, .{ .iterate = true });
    defer dir.close(r.io);
    var files: std.ArrayList([]const u8) = .empty;
    var walker = try dir.walk(r.arena);
    while (try walker.next(r.io)) |entry| if (entry.kind != .directory) {
        const name = try r.arena.dupe(u8, entry.path);
        std.mem.replaceScalar(u8, name, '\\', '/');
        try files.append(r.arena, try r.arena.print("{s}: {s}\n", .{ name, try entry.dir.readFileAlloc(r.io, entry.basename, r.arena, .unlimited) }));
    };
    std.mem.sortUnstable([]const u8, files.items, {}, struct {
        fn before(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.before);
    return std.mem.concat(r.arena, u8, files.items);
}

/// KWRC's fingerprint of `value`; in JSON its quotes are escaped.
fn fingerprint(r: *Runner, value: []const u8, quote: []const u8) ![]const u8 {
    return r.arena.print(".{{.len={d},.blake3={s}{s}{s}}}", .{ value.len, quote, try blake3(r, value), quote });
}

fn blake3(r: *Runner, bytes: []const u8) ![]const u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.Blake3.hash(bytes, &digest, .{});
    return r.arena.print("{x}", .{&digest});
}

/// The number of the line of `text` that has the first `part`.
fn lineOf(text: []const u8, part: []const u8) usize {
    return std.mem.countScalar(u8, text[0..std.mem.find(u8, text, part).?], '\n') + 1;
}

/// Runs test/capture-specs/, whose SUT is this program (`asksIdp`), and its
/// upstream too: what `--capture` writes, and that no credential is in it.
fn captures(r: *Runner, harness: []const u8, real_harness: []const u8, sut: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    const dir = work ++ "/captures";
    try cwd.deleteTree(r.io, dir);
    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(Upstream.port) };
    var up: Upstream = .{ .arena = r.arena, .io = r.io, .listener = try address.listen(r.io, .{ .reuse_address = true }) };
    defer up.listener.deinit(r.io);
    var serving = try r.io.concurrent(Upstream.serve, .{&up});
    defer serving.cancel(r.io);
    const self = try std.process.executablePathAlloc(r.io, r.arena);

    // Without the option nothing is refused, and nothing written.
    const without = try r.run(&.{ harness, "--all", "--seed", "7", "--sut", self });
    if (!std.meta.eql(without.term, .{ .exited = 0 })) r.wrong("--all without --capture: {f}\n{s}{s}", .{ without.term, without.stdout, without.stderr });
    if (cwd.access(r.io, dir, .{})) r.wrong("without --capture there is {s}", .{dir}) else |_| {}

    const ran = "the-discovery-document-is-captured\tpassed\n" ++
        "a-refresh-is-captured\tpassed\n" ++
        "the-user-is-captured\tpassed\n" ++
        "a-refresh-without-redact\tharness error\n" ++
        "a-page-with-redact\tharness error\n" ++
        "a-query-without-redact\tharness error\n" ++
        "6 specs: 3 passed, 0 failed, 0 blocked, 3 harness error, 0 environment; seed 7\n";
    const specs = try cwd.readFileAlloc(r.io, "test/capture-specs/specs/captures.dfl", r.arena, .unlimited);
    var first: []const u8 = "";
    for ([_][]const u8{ dir ++ "/1", dir ++ "/2", dir ++ "/1" }) |to| {
        const got = try r.run(&.{ harness, "--all", "--seed", "7", "--sut", self, "--report", work, "--capture", to });
        if (!std.meta.eql(got.term, .{ .exited = 3 }) or !std.mem.eql(u8, got.stdout, ran)) r.wrong("--capture: {f}\n{s}{s}", .{ got.term, got.stdout, got.stderr });
        r.expect("--capture", got.stderr, "harness error: the spec 'a-refresh-without-redact': the exchange 'idp/refused' is not captured: its request carries a credential, the field refresh_token of its body, and the `passthrough` has no `:redact`\nat specs/captures.dfl:");
        r.expect("--capture", got.stderr, "harness error: the spec 'a-page-with-redact': the exchange 'page' is not captured: its request carries a credential, the header x-api-key, and the body of its response is neither JSON nor a form, in which `:redact` finds no field\nat specs/captures.dfl:");
        // Neither the text of a form nor the inputs, which have the credential.
        r.expect("--capture", got.stderr, try r.arena.print(
            \\harness error: the spec 'a-query-without-redact': the exchange 'userinfo' is not captured: its request carries a credential, the field access_token of its URL, and the `passthrough` has no `:redact`
            \\  case 1 of 5
            \\  seed 7
            \\at specs/captures.dfl:{d}
            \\
        , .{lineOf(specs, "(on idp (and ")}));
        const written = try reports(r, "--capture", got);
        noSecret(r, "--capture", got, written.gate, written.implementer);
        const files = try filesUnder(r, to);
        if (first.len == 0) first = files;
        if (!std.mem.eql(u8, files, first)) r.wrong("--capture writes to {s}\n{f}\nand did write\n{f}", .{ to, std.ascii.hexEscape(files, .lower), std.ascii.hexEscape(first, .lower) });
    }
    if (std.mem.find(u8, first, secret) != null) r.wrong("there is a secret in the captures\n{f}", .{std.ascii.hexEscape(first, .lower)});
    if (std.mem.count(u8, first, "KWRC" ++ .{4}) != 3) r.wrong("there are not 3 captures but\n{f}", .{std.ascii.hexEscape(first, .lower)});

    var index: std.ArrayList(u8) = .empty;
    for ([_][]const u8{ "idp/discovery", "idp/token", "me" }) |name| {
        const bytes = try cwd.readFileAlloc(r.io, try r.arena.print("{s}/1/{s}.kwrc", .{ dir, name }), r.arena, .unlimited);
        try index.print(r.arena, "{s}\t{s}\n", .{ name, try blake3(r, bytes) });
    }
    const written = try cwd.readFileAlloc(r.io, dir ++ "/1/kwspec.fixtures", r.arena, .unlimited);
    if (!std.mem.eql(u8, written, index.items)) r.wrong("kwspec.fixtures is\n{s}not\n{s}", .{ written, index.items });

    for ([_][]const u8{
        idp[0].body,
        try r.arena.print("{{\"access_token\":\"{s}\",\"token_type\":\"Bearer\",\"expires_in\":300,\"refresh_token\":\"{s}\"}}", .{ try fingerprint(r, secret ++ "-at", "\\\""), try fingerprint(r, secret ++ "-rt", "\\\"") }),
        try fingerprint(r, "Bearer " ++ secret, "\""),
        try fingerprint(r, secret ++ "-key", "\""),
        try fingerprint(r, "sid=" ++ secret, "\""),
        idp[2].body,
        "grant_type=refresh_token&refresh_token=.",
    }) |text| r.expect("the captures", first, text);

    // The real http-client's request, in the same way.
    const priced = try r.run(&.{ real_harness, "--spec", "a-real-price-is-taken", "--seed", "7", "--sut", sut, "--capture", dir ++ "/real" });
    if (!std.meta.eql(priced.term, .{ .exited = 0 })) r.wrong("--capture of a price: {f}\n{s}", .{ priced.term, priced.stderr });
    const price = try cwd.readFileAlloc(r.io, dir ++ "/real/prices/mug.kwrc", r.arena, .unlimited);
    for ([_][]const u8{ "http://upstream.test/price?item=mug", "x-correlation-id", "{\"price\":200}" }) |text| r.expect("mug.kwrc", price, text);

    // Where nothing can be written no spec runs.
    const before = up.got.items.len;
    const nowhere = try r.run(&.{ harness, "--all", "--seed", "7", "--sut", self, "--capture", dir ++ "/1/me.kwrc" });
    if (!std.meta.eql(nowhere.term, .{ .exited = 3 }) or nowhere.stdout.len > 0 or up.got.items.len != before) r.wrong("--capture to a file: {f}\n{s}{s}", .{ nowhere.term, nowhere.stdout, nowhere.stderr });
    r.expect("--capture to a file", nowhere.stderr, "harness error: the captures cannot be written to " ++ dir ++ "/1/me.kwrc: ");
    const empty = try r.run(&.{ harness, "--all", "--sut", self, "--capture", "" });
    if (!std.meta.eql(empty.term, .{ .exited = 2 }) or !std.mem.eql(u8, empty.stderr, usage)) r.wrong("an empty --capture: {f}\n{s}", .{ empty.term, empty.stderr });
}

/// The spec package whose upstream answers with fixtures. Not one of `beside`:
/// its harness runs in its own directory, where they are.
const replayed: @TypeOf(beside[0]) = .{
    .package = "test/replay-specs",
    .exit = 0,
    .ran = "a-recorded-price-is-taken\tpassed\n" ++
        "a-recorded-price-is-the-second\tpassed\n" ++
        "a-function-answers-with-it\tpassed\n" ++
        "a-contract-answers-between-two\tpassed\n" ++
        "4 specs: 4 passed, 0 failed, 0 blocked, 0 harness error, 0 environment; seed 7\n",
    .says = &.{},
    .implementer = "",
};

/// Builds and runs a copy of the package `replayed`, whose fixture and index
/// it changes, and captures them again with `real_harness`, that of
/// `passed_on`.
fn replays(r: *Runner, dfl: []const u8, real_harness: []const u8, sut_path: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    const sut = try cwd.realPathFileAlloc(r.io, sut_path, r.arena);
    const copy = "zig/.zig-cache/replay";
    const dir = copy ++ "/fixtures";
    const mug = dir ++ "/prices/mug.kwrc";
    const index = dir ++ "/kwspec.fixtures";
    try cwd.deleteTree(r.io, dir);
    for ([_][]const u8{ "specs", "fixtures/prices" }) |path| try cwd.createDirPath(r.io, try r.arena.print("{s}/{s}", .{ copy, path }));
    for ([_][]const u8{ "package.dfl", "pkgdfl.lock", "specs/suite.dfl", "specs/replay.dfl", "fixtures/prices/mug.kwrc" }) |file| {
        var data = try cwd.readFileAlloc(r.io, try r.arena.print("{s}/{s}", .{ replayed.package, file }), r.arena, .unlimited);
        // It is one directory deeper than the package, whose dependencies are
        // at relative paths.
        if (std.mem.startsWith(u8, file, "p")) {
            data = try std.mem.replaceOwned(u8, r.arena, data, "\"../..", "\"../../..");
            data = try std.mem.replaceOwned(u8, r.arena, data, "\"../spec-library", "\"../../../test/spec-library");
        }
        try cwd.writeFile(r.io, .{ .sub_path = try r.arena.print("{s}/{s}", .{ copy, file }), .data = data });
    }
    const checked_in = try cwd.readFileAlloc(r.io, replayed.package ++ "/fixtures/kwspec.fixtures", r.arena, .unlimited);
    // As a checkout on Windows may have it.
    try cwd.writeFile(r.io, .{ .sub_path = index, .data = try std.mem.replaceOwned(u8, r.arena, try std.mem.replaceOwned(u8, r.arena, checked_in, "\r", ""), "\n", "\r\n") });

    const Suite = struct {
        r: *Runner,
        sut: []const u8,

        /// Runs `harness` in `where`; it has to end as `replayed` does.
        fn passes(s: @This(), name: []const u8, harness: []const u8) !void {
            const got = try s.run(copy, harness, &.{});
            if (!std.meta.eql(got.term, .{ .exited = replayed.exit }) or !std.mem.eql(u8, got.stdout, replayed.ran)) s.r.wrong("{s}: {f}\n{s}{s}", .{ name, got.term, got.stdout, got.stderr });
        }

        /// The same, but no spec runs, and it says no more than `why`.
        fn refuses(s: @This(), name: []const u8, where: []const u8, harness: []const u8, why: []const u8) !void {
            const got = try s.run(where, harness, &.{ "--report", try std.Io.Dir.cwd().realPathFileAlloc(s.r.io, work, s.r.arena) });
            const wanted = try s.r.arena.print("harness error: the fixture fixtures/prices/mug.kwrc {s}\n", .{why});
            if (!std.meta.eql(got.term, .{ .exited = 3 }) or got.stdout.len > 0 or !std.mem.eql(u8, got.stderr, wanted)) s.r.wrong("{s}: {f}\n{s}{s}not\n{s}", .{ name, got.term, got.stdout, got.stderr, wanted });
            const written = try reports(s.r, name, got);
            if (written.implementer.len > 0) s.r.wrong("{s}: implementer.txt is\n{s}", .{ name, written.implementer });
        }

        fn run(s: @This(), where: []const u8, harness: []const u8, more: []const []const u8) !std.process.RunResult {
            const exe = try std.Io.Dir.cwd().realPathFileAlloc(s.r.io, harness, s.r.arena);
            return s.r.runIn(where, try std.mem.concat(s.r.arena, []const u8, &.{ &.{ exe, "--all", "--seed", "7", "--sut", s.sut }, more }));
        }
    };
    const s: Suite = .{ .r = r, .sut = sut };
    const no_line = "has no line in fixtures/kwspec.fixtures";

    const first = try build(r, dfl, copy) orelse return r.wrong("the copy of {s} does not build", .{replayed.package});
    try s.passes("the fixtures as they are checked in", first);
    try s.refuses("in another directory", ".", first, no_line ++ ", which cannot be read: FileNotFound");

    // The sources are as they were, and the program is no longer right.
    const source = try cwd.readFileAlloc(r.io, copy ++ "/specs/replay.dfl", r.arena, .unlimited);
    for ([_]?[]const u8{ null, "prices/mug.kwrc\t\nprices/mu\nprices/mug\t0123\nprices/mugs\t" ++ @as([64]u8, @splat('0')) ++ "\n" }) |text| {
        if (text) |t| try cwd.writeFile(r.io, .{ .sub_path = index, .data = t }) else try cwd.deleteFile(r.io, index);
        // Nor does the harness that was built before start a SUT.
        try s.refuses("no line in the index", copy, first, if (text == null) no_line ++ ", which cannot be read: FileNotFound" else no_line);
        const got = try r.runIn(copy, &.{ dfl, "build", "harness" });
        if (got.term.success()) r.wrong("it builds without a line in the index", .{});
        var at: usize = 0;
        var times: usize = 0;
        while (std.mem.findPos(u8, source, at, "(respond-recorded ")) |found| : (at = found + 1) {
            times += 1;
            r.expect("without a line in the index", got.stderr, try r.arena.print("replay.dfl:{d}: error: there is no fixture 'fixtures/prices/mug.kwrc' — {s}: a `(passthrough :capture \"prices/mug\")` in ", .{ Runner.lineOf(source, found), if (text == null) "the package has no fixtures/kwspec.fixtures" else "fixtures/kwspec.fixtures has no line for it" }));
        }
        // And no other: the compiler counts them.
        if (times != 6 or std.mem.find(u8, got.stderr, ": 6 error(s)") == null) r.wrong("without a line in the index:\n{s}", .{got.stderr});
    }

    // Captured again it is another file, as the upstream says when it answers.
    const original = try cwd.readFileAlloc(r.io, mug, r.arena, .unlimited);
    {
        const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(Upstream.port) };
        var up: Upstream = .{ .arena = r.arena, .io = r.io, .listener = try address.listen(r.io, .{ .reuse_address = true }) };
        defer up.listener.deinit(r.io);
        var serving = try r.io.concurrent(Upstream.serve, .{&up});
        defer serving.cancel(r.io);
        const got = try r.run(&.{ real_harness, "--spec", "a-real-price-is-taken", "--seed", "7", "--sut", sut, "--capture", dir });
        if (!std.meta.eql(got.term, .{ .exited = 0 })) r.wrong("--capture of a price: {f}\n{s}", .{ got.term, got.stderr });
    }
    const captured = try cwd.readFileAlloc(r.io, mug, r.arena, .unlimited);
    const hash = try blake3(r, captured);
    const line = try cwd.readFileAlloc(r.io, index, r.arena, .unlimited);
    if (!std.mem.eql(u8, line, try r.arena.print("prices/mug\t{s}\n", .{hash})) or std.mem.find(u8, checked_in, hash) != null) r.wrong("captured again, the index is\n{s}", .{line});
    const before = std.mem.trimEnd(u8, checked_in["prices/mug\t".len..], "\r\n");
    const changed = "is not the one that fixtures/kwspec.fixtures has a line for: its BLAKE3 is {s}, not {s}";
    // The harness goes by the two files as they are now: with the index alone
    // of the capture, and with the fixture alone, no spec runs; with both it
    // answers with what was captured, though it was built before.
    try cwd.writeFile(r.io, .{ .sub_path = mug, .data = original });
    try s.refuses("the index of another capture", copy, first, try r.arena.print(changed, .{ before, hash }));
    try cwd.writeFile(r.io, .{ .sub_path = mug, .data = captured });
    try cwd.writeFile(r.io, .{ .sub_path = index, .data = checked_in });
    try s.refuses("the fixture of another capture", copy, first, try r.arena.print(changed, .{ hash, before }));
    try cwd.writeFile(r.io, .{ .sub_path = index, .data = line });
    try s.passes("the harness that was built before the capture", first);
    const second = try build(r, dfl, copy) orelse return r.wrong("the copy of {s} does not build with what is captured", .{replayed.package});
    try s.passes("the fixture captured again", second);

    // The index is stale.
    const edited = try std.mem.replaceOwned(u8, r.arena, captured, "{\"price\":200}", "{\"price\":100}");
    try cwd.writeFile(r.io, .{ .sub_path = mug, .data = edited });
    const third = try build(r, dfl, copy) orelse return r.wrong("the copy of {s} does not build with a fixture that was edited", .{replayed.package});
    try s.refuses("the fixture edited", copy, third, try r.arena.print(changed, .{ try blake3(r, edited), hash }));
    try cwd.deleteFile(r.io, mug);
    try s.refuses("the fixture deleted", copy, third, "cannot be read: FileNotFound");
    const list = try r.runIn(copy, &.{ try cwd.realPathFileAlloc(r.io, third, r.arena), "--list" });
    if (!std.meta.eql(list.term, .{ .exited = 0 }) or std.mem.countScalar(u8, list.stdout, '\n') != 4) r.wrong("--list without the fixture: {f}\n{s}{s}", .{ list.term, list.stdout, list.stderr });

    // Of another driver, with its line.
    const other = "KWRC" ++ .{4} ++ @as([8]u8, @splat(0)) ++ .{ 4, 0 } ++ "amqp";
    try cwd.writeFile(r.io, .{ .sub_path = mug, .data = other });
    try cwd.writeFile(r.io, .{ .sub_path = index, .data = try r.arena.print("prices/mug\t{s}\n", .{try blake3(r, other)}) });
    const fourth = try build(r, dfl, copy) orelse return r.wrong("the copy of {s} does not build with a recording of amqp", .{replayed.package});
    try s.refuses("a recording of amqp", copy, fourth, "is a recording of the driver amqp, and `respond-recorded` answers with one of http-client");
}

/// Runs the suite of `passed_on` with its upstream, and then a spec without
/// one.
fn passthrough(r: *Runner, harness: []const u8, sut: []const u8) !void {
    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(Upstream.port) };
    {
        var up: Upstream = .{ .arena = r.arena, .io = r.io, .listener = try address.listen(r.io, .{ .reuse_address = true }) };
        defer up.listener.deinit(r.io);
        var serving = try r.io.concurrent(Upstream.serve, .{&up});
        defer serving.cancel(r.io);
        try suiteBeside(r, harness, sut, passed_on);

        // One for each request passed on, and none for the redirect.
        // The last three are those of the spec that fails and runs twice more.
        const wanted = [_][]const u8{ "mug", "moved", "broken", "mug", "mug", "mug", "mug", "mug", "mug", "mug", "mug" };
        if (up.got.items.len != wanted.len) r.wrong("the upstream got {d} requests, not {d}", .{ up.got.items.len, wanted.len });
        for (up.got.items[0..@min(up.got.items.len, wanted.len)], wanted) |head, item| {
            const start = try r.arena.print("GET /price?item={s} HTTP/1.1\r\nhost: 127.0.0.1:{d}\r\nconnection: close\r\n", .{ item, Upstream.port });
            if (!std.mem.startsWith(u8, head, start)) r.wrong("the upstream got not \"{s}\" but\n{s}", .{ start, head });
            r.expect("the upstream", head, "x-correlation-id: ");
            for ([_][]const u8{ "accept-encoding", "user-agent", "upstream.test" }) |other| {
                if (std.ascii.findIgnoreCase(head, other) != null) r.wrong("the upstream got a \"{s}\" in\n{s}", .{ other, head });
            }
        }
    }
    const spec = "a-real-price-is-taken";
    const got = try r.run(&.{ harness, "--spec", spec, "--seed", "7", "--sut", sut });
    if (!std.meta.eql(got.term, .{ .exited = 3 })) r.wrong("{s} without its upstream: {f}\n{s}", .{ spec, got.term, got.stderr });
    r.expect("without its upstream", got.stderr, try r.arena.print("environment: the spec '{s}': the upstream http://127.0.0.1:{d} cannot be reached, or failed: ConnectionRefused\n" ++
        "  http-client request GET http://upstream.test/price?item=mug was forwarded to it\nat specs/passthrough.dfl:", .{ spec, Upstream.port }));
    if (std.mem.find(u8, got.stderr, ": failed: ") != null) r.wrong("{s} without its upstream has a verdict:\n{s}", .{ spec, got.stderr });
}

/// The spec of test/discovery-specs/.
const discovery_spec = "the-discovery-document-is-real";

/// Runs test/discovery-specs/, whose upstream is on the internet. That it is
/// not reached from here is no failure: the harness has to say so. So only the
/// harness itself shows that the document is had over TLS, not this program.
fn discovery(r: *Runner, harness: []const u8, sut: []const u8) !void {
    const got = try r.run(&.{ harness, "--spec", discovery_spec, "--seed", "7", "--sut", sut });
    if (std.meta.eql(got.term, .{ .exited = 0 })) return;
    std.debug.print("specs_test: {s}: {f}\n{s}", .{ discovery_spec, got.term, got.stderr });
    if (!discoveryUnreached(got.term, got.stderr)) r.wrong("{s} neither passes nor says that its upstream is not reached", .{discovery_spec});
}

/// Whether the harness of `discovery` says that the upstream is not reached: it
/// failed, or was not connected when a form gave up (`passBack` and
/// `upstreamsReached` in host/kwspec/run.zig).
fn discoveryUnreached(term: std.process.Child.Term, stderr: []const u8) bool {
    return std.meta.eql(term, .{ .exited = 3 }) and
        std.mem.startsWith(u8, stderr, "environment: the spec '" ++ discovery_spec ++ "': the upstream https://auth.kalelzar.xyz cannot be reached");
}

test discoveryUnreached {
    const the_spec = "the spec '" ++ discovery_spec ++ "': ";
    const upstream = the_spec ++ "the upstream https://auth.kalelzar.xyz ";
    for ([_]struct { bool, u8, []const u8 }{
        .{ true, 3, "environment: " ++ upstream ++ "cannot be reached, or failed: ConnectionRefused\n" },
        .{ true, 3, "environment: " ++ upstream ++ "cannot be reached: it is not connected after 9500 ms\n" },
        .{ false, 3, "environment: " ++ the_spec ++ "the SUT no-such-sut cannot be started: FileNotFound\n" },
        .{ false, 3, "harness error: " ++ upstream ++ "cannot be reached\n" },
        .{ false, 3, "" },
        .{ false, 1, "spec " ++ discovery_spec ++ ": failed: blocked-send\n" },
        .{ false, 1, "environment: " ++ upstream ++ "cannot be reached, or failed: ConnectionRefused\n" },
    }) |case| {
        const wanted, const status, const stderr = case;
        try std.testing.expectEqual(wanted, discoveryUnreached(.{ .exited = status }, stderr));
    }
}

pub fn main(init: std.process.Init) !u8 {
    if (init.environ_map.get("KW_TEST_CLIENT_IDP")) |fds| return asksIdp(init.io, init.arena.allocator(), fds);
    if (init.environ_map.get("KW_TEST_CONTROL")) |fds| return closesControl(init.io, fds, init.environ_map.get("KW_TEST_CLIENT_AMQP").?);
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 3) {
        std.debug.print("usage: specs_test DFL SUT\n", .{});
        return 2;
    }
    var r: Runner = .{ .arena = arena, .io = init.io };
    const dfl = args[1];
    const sut = args[2];

    var fails: std.ArrayList([]const u8) = .empty;
    for (failing) |f| try fails.append(arena, f.spec);
    for (used) |u| if (!std.mem.eql(u8, u.summary, "passed")) try fails.append(arena, u.spec);
    try mustFail(&r, package, fails.items);
    for (beside) |b| {
        var named: std.ArrayList([]const u8) = .empty;
        var lines = std.mem.tokenizeScalar(u8, b.ran, '\n');
        while (lines.next()) |line| {
            // The line of the totals has no tab.
            const name, const summary = std.mem.cutScalar(u8, line, '\t') orelse continue;
            if (!std.mem.eql(u8, summary, "passed")) try named.append(arena, name);
        }
        try mustFail(&r, b.package, named.items);
    }

    try mustFail(&r, replayed.package, &.{});

    const harness = try build(&r, dfl, package) orelse return 1;
    for (beside) |b| {
        const built = try build(&r, dfl, b.package) orelse return 1;
        try suiteBeside(&r, built, sut, b);
        if (std.mem.eql(u8, b.package, "test/integration-specs")) try live(&r, built, sut);
        try dflTest(&r, dfl, b);
    }
    const passing_on = try build(&r, dfl, passed_on.package) orelse return 1;
    try passthrough(&r, passing_on, sut);
    try captures(&r, try build(&r, dfl, "test/capture-specs") orelse return 1, passing_on, sut);
    try replays(&r, dfl, passing_on, sut);
    try dflTest(&r, dfl, replayed);
    try discovery(&r, try build(&r, dfl, "test/discovery-specs") orelse return 1, sut);

    const specs = try listed(&r, harness);
    const together = try suite(&r, harness, sut, specs);

    for (0..rounds) |_| for (passing) |spec| {
        const got = try r.run(&.{ harness, "--spec", spec, "--sut", sut });
        if (!std.meta.eql(got.term, .{ .exited = 0 })) r.wrong("{s}: {f}\n{s}", .{ spec, got.term, got.stderr });
        r.expect(spec, got.stderr, try arena.print("spec {s}: passed\n", .{spec}));
        // Nothing is said of the cases of a spec that has none.
        const has_cases = for (generated) |g| {
            if (std.mem.eql(u8, g, spec)) break true;
        } else false;
        if (has_cases != (std.mem.find(u8, got.stderr, "\n  cases 10, seed ") != null)) r.wrong("{s}: how many cases?\n{s}", .{ spec, got.stderr });
    };

    // The case that fails is the second.
    const one = try r.run(&.{ harness, "--spec", "qty-below-100", "--cases", "1", "--seed", "7", "--sut", sut });
    if (!std.meta.eql(one.term, .{ .exited = 0 })) r.wrong("--cases 1: {f}\n{s}", .{ one.term, one.stderr });
    r.expect("--cases 1", one.stderr, "spec qty-below-100: passed\n  cases 1, seed 7\n");

    const source = try std.Io.Dir.cwd().readFileAlloc(init.io, package ++ "/specs/failing.dfl", arena, .unlimited);
    // One after the other, though each runs eleven times and three wait 10
    // seconds each time: harnesses side by side may pick the same free port.
    for (failing) |f| {
        const got = try r.run(&.{ harness, "--spec", f.spec, "--seed", "7", "--sut", sut });
        if (!std.meta.eql(got.term, .{ .exited = 1 })) r.wrong("{s}: {f}\n{s}", .{ f.spec, got.term, got.stderr });
        r.expect(f.spec, got.stderr, try arena.print("spec {s}: failed: {s}\n", .{ f.spec, f.kind }));
        r.expect(f.spec, got.stderr, "\n  seed 7\n");
        // No spec before it changes what it does.
        const alone = try reportOf(arena, got.stderr, f.spec);
        const with_others = try reportOf(arena, together, f.spec);
        if (alone.len == 0 or !std.mem.eql(u8, alone, with_others)) r.wrong("{s}: alone it says\n{s}\nand of --all\n{s}", .{ f.spec, alone, with_others });
        const defspec = std.mem.find(u8, source, try arena.print("(defspec {s} ", .{f.spec})).?;
        r.expect(f.spec, got.stderr, try arena.print("\n  defspec at specs/failing.dfl:{d}\n", .{Runner.lineOf(source, defspec)}));
        const around = if (f.in) |in| std.mem.find(u8, source, try arena.print("(defspec {s} ", .{in})) orelse std.mem.find(u8, source, try arena.print("(defstate ({s}", .{in})).? else defspec;
        const form = std.mem.findPos(u8, source, around, f.form).?;
        r.expect(f.spec, got.stderr, try arena.print("\n  failed 10 of 10 re-runs\nat specs/failing.dfl:{d}: {s}", .{ Runner.lineOf(source, form), f.form }));
        for (f.says) |text| r.expect(f.spec, got.stderr, text);
        if (f.use) |use| {
            const line = Runner.lineOf(source, std.mem.findPos(u8, source, defspec, use).?);
            r.expect(f.spec, got.stderr, try arena.print("\n  used at specs/failing.dfl:{d}: {s}\n", .{ line, use }));
        } else if (std.mem.find(u8, got.stderr, "precondition") != null and std.mem.find(u8, f.spec, "precondition") == null)
            r.wrong("{s}: a precondition is told of in\n{s}", .{ f.spec, got.stderr });
        const named = std.mem.count(u8, got.stderr, "comes after this form");
        if (named != @intFromBool(f.later != null)) r.wrong("{s}: {d} `on`s are named as coming after in\n{s}", .{ f.spec, named, got.stderr });
        if (f.later) |channel| {
            const after = std.mem.findPos(u8, source, form + 1, "(on ").?;
            r.expect(f.spec, got.stderr, try arena.print("\n  an `on` for {s} comes after this form, at specs/failing.dfl:{d}\n", .{ channel, Runner.lineOf(source, after) }));
        }
    }

    // D8, C3: no `--spec` or no `--sut` is usage.
    for ([_]struct { argv: []const []const u8, says: []const u8 }{
        .{ .argv = &.{ harness, "--spec", "nope", "--sut", sut }, .says = "harness: no spec is named 'nope'\n" },
        .{ .argv = &.{ harness, "--sut", sut }, .says = usage },
        .{ .argv = &.{harness}, .says = usage },
        .{ .argv = &.{ harness, "--spec", "order-is-priced" }, .says = usage },
        .{ .argv = &.{ harness, "--spec", "order-is-priced", "--sut" }, .says = usage },
        .{ .argv = &.{ harness, "--spec", "order-is-priced", "--sat", sut }, .says = usage },
        .{ .argv = &.{ harness, "--spec", "nope" }, .says = "harness: no spec is named 'nope'\n" },
        .{ .argv = &.{ harness, "--all" }, .says = usage },
        .{ .argv = &.{ harness, "--all", "--spec", "order-is-priced", "--sut", sut }, .says = usage },
        .{ .argv = &.{ harness, "--all", "--list", "--sut", sut }, .says = usage },
        .{ .argv = &.{ harness, "--list", "--spec", "order-is-priced" }, .says = usage },
        // An empty NAME is no missing `--spec`.
        .{ .argv = &.{ harness, "--spec", "", "--sut", sut }, .says = usage },
        .{ .argv = &.{ harness, "--all", "--spec", "", "--sut", "no-such-sut" }, .says = usage },
        .{ .argv = &.{ harness, "--all", "--spec=", "--sut", "no-such-sut" }, .says = usage },
        .{ .argv = &.{ harness, "--list", "--spec", "" }, .says = usage },
        .{ .argv = &.{ harness, "--list", "--spec=" }, .says = usage },
        .{ .argv = &.{ harness, "--all", "--seed", "x", "--sut", sut }, .says = "harness: --seed wants a number from 0 " },
        // Whichever of its NAMEs it is, and with --all too: no spec runs.
        .{ .argv = &.{ harness, "--must-fail", "nope", "--sut", sut }, .says = "harness: no spec is named 'nope'\n" },
        .{ .argv = &.{ harness, "--must-fail", "nope", "--must-fail", "wrong-total", "--sut", sut }, .says = "harness: no spec is named 'nope'\n" },
        .{ .argv = &.{ harness, "--all", "--must-fail", "wrong-total", "--must-fail", "nope", "--sut", sut }, .says = "harness: no spec is named 'nope'\n" },
        .{ .argv = &.{ harness, "--must-fail", "wrong-total" }, .says = usage },
        .{ .argv = &.{ harness, "--all", "--sut", sut, "--report" }, .says = usage },
        .{ .argv = &.{ harness, "--report", work, "--sut", sut }, .says = usage },
        .{ .argv = &.{ harness, "--sut", sut, "--must-fail" }, .says = usage },
        .{ .argv = &.{ harness, "--must-fail=", "--must-fail", "wrong-total", "--sut", sut }, .says = usage },
        .{ .argv = &.{ harness, "--must-fail", "wrong-total", "--spec", "order-is-priced", "--sut", sut }, .says = usage },
        .{ .argv = &.{ harness, "--must-fail", "wrong-total", "--list" }, .says = usage },
        // It has no live argument.
        .{ .argv = &.{ harness, "--spec", "order-is-priced", "--sut", sut, "--secret-config", "x" }, .says = "harness: --secret-config is for a suite with a kwspec:live argument, and this one has none\n" },
        .{ .argv = &.{ harness, "--all", "--sut", sut, "--secret-config", "" }, .says = usage },
        // It has no upstream.
        .{ .argv = &.{ harness, "--spec", "order-is-priced", "--sut", sut, "--capture", work }, .says = "harness: --capture is for an :integration suite, and this one is none\n" },
        // What follows another option is its value.
        .{ .argv = &.{ harness, "--sut", "--must-fail" }, .says = usage },
    }) |case| {
        const got = try r.run(case.argv);
        if (!std.meta.eql(got.term, .{ .exited = 2 }) or got.stdout.len > 0) r.wrong("no such spec: {f}\n{s}{s}", .{ got.term, got.stdout, got.stderr });
        r.expect("no such spec", got.stderr, case.says);
    }

    // Nobody but who runs the harness can fix these: no verdict, no report
    // and no second run. The package file is there and is no executable.
    for ([_][]const u8{ "no-such-sut", package ++ "/package.dfl" }) |missing| {
        for ([_]struct { []const u8, []const u8 }{ .{ "order-is-priced", "" }, .{ "priced", "  case 1 of 10\n    qty = 1\n  seed 7\n" } }) |case| {
            const spec, const inputs = case;
            const got = try r.run(&.{ harness, "--spec", spec, "--seed", "7", "--sut", missing });
            if (!std.meta.eql(got.term, .{ .exited = 3 })) r.wrong("{s} of the SUT {s}: {f}\n{s}", .{ spec, missing, got.term, got.stderr });
            const start = try arena.print("environment: the spec '{s}': the SUT {s} cannot be started: ", .{ spec, missing });
            // Between them is the system's name for why.
            const why = std.mem.findScalar(u8, got.stderr, '\n') orelse 0;
            if (!std.mem.startsWith(u8, got.stderr, start) or why <= start.len or !std.mem.eql(u8, got.stderr[why..], try arena.print("\n{s}at the start of the SUT\n", .{inputs})))
                r.wrong("{s}: not \"{s}...\\n{s}at the start of the SUT\\n\" but\n{s}", .{ spec, start, inputs, got.stderr });
        }
    }

    // Each spec of a suite is tried, whatever became of the one before.
    {
        const got = try r.run(&.{ harness, "--all", "--seed", "7", "--sut", "no-such-sut" });
        var wanted: std.ArrayList(u8) = .empty;
        for (specs) |spec| try wanted.print(arena, "{s}\tenvironment\n", .{spec});
        try wanted.print(arena, "{0d} specs: 0 passed, 0 failed, 0 blocked, 0 harness error, {0d} environment; seed 7\n", .{specs.len});
        if (!std.meta.eql(got.term, .{ .exited = 3 }) or !std.mem.eql(u8, got.stdout, wanted.items)) r.wrong("--all without a SUT: {f}\n{s}", .{ got.term, got.stdout });
        const times = std.mem.count(u8, got.stderr, "the SUT no-such-sut cannot be started: ");
        if (times != specs.len) r.wrong("--all without a SUT: {d} specs say so, not {d}", .{ times, specs.len });
    }

    // D-gate. The specs run in the order of the suite, each once.
    try gate(&r, harness, sut, &.{"wrong-total"}, 0, &.{.{ .spec = "wrong-total", .summary = "failed check" }});
    try gate(&r, harness, sut, &.{"order-is-priced"}, 1, &.{.{ .spec = "order-is-priced", .summary = "passed" }});
    try gate(&r, harness, sut, &.{ "order-is-priced", "wrong-total", "order-is-priced" }, 1, &.{
        .{ .spec = "wrong-total", .summary = "failed check" },
        .{ .spec = "order-is-priced", .summary = "passed" },
    });
    // Nothing is known of the application.
    try gate(&r, harness, "no-such-sut", &.{"wrong-total"}, 3, &.{.{ .spec = "wrong-total", .summary = "environment" }});
    // Every other kind that `failing` has counts, but that `blocked-send`,
    // which takes two minutes, is left to the unit test of `exitStatus`. What
    // the spec uses does not run by itself, and so does not block it.
    for (failing, 0..) |f, i| {
        const known = for (failing[0..i]) |before| {
            if (std.mem.eql(u8, before.kind, f.kind)) break true;
        } else std.mem.eql(u8, f.kind, "check") or std.mem.eql(u8, f.kind, "blocked-send");
        if (!known) try gate(&r, harness, sut, &.{f.spec}, 0, &.{.{ .spec = f.spec, .summary = try arena.print("failed {s}", .{f.kind}) }});
    }
    // One that is blocked has failed too, though what it uses itself, and is
    // between it and what blocks it, does not run.
    try gate(&r, harness, sut, &.{ "precondition-in-a-used", "below-20" }, 0, &.{
        .{ .spec = "below-20", .summary = "failed check" },
        .{ .spec = "precondition-in-a-used", .summary = "blocked by below-20" },
    });
    // With --all a spec that is not named must pass. Of a SUT that exits at
    // once, which `dfl` without arguments is, every spec fails.
    {
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(arena, &.{ harness, "--all", "--seed", "7", "--sut", dfl });
        const unnamed = "order-is-priced";
        for (specs) |spec| if (!std.mem.eql(u8, spec, unnamed)) try argv.appendSlice(arena, &.{ "--must-fail", spec });
        const got = try r.run(argv.items);
        const oks = std.mem.count(u8, got.stdout, ": ok\n");
        if (!std.meta.eql(got.term, .{ .exited = 1 }) or oks != specs.len - 1 or std.mem.count(u8, got.stdout, "must-fail ") != oks)
            r.wrong("--all --must-fail of all but {s}: {f}\n{s}", .{ unnamed, got.term, got.stdout });
        r.expect("--all --must-fail", got.stdout, unnamed ++ "\tfailed crash\n");
        r.expect("--all --must-fail", got.stdout, "\nprecondition-fails\tblocked by below-20\nmust-fail precondition-fails: ok\n");
    }

    // D-env: the SUT runs on, so it is no `crash`, and can answer no more, so
    // it is no `blocked-send`.
    {
        const name = "a closed control channel";
        const spec = "tick-publishes-one-heartbeat";
        const text = try std.Io.Dir.cwd().readFileAlloc(init.io, package ++ "/specs/heartbeat.dfl", arena, .unlimited);
        const send = std.mem.findPos(u8, text, std.mem.find(u8, text, "(defspec " ++ spec ++ " ").?, "(send ").?;
        const self = try std.process.executablePathAlloc(init.io, arena);
        const got = try r.run(&.{ harness, "--spec", spec, "--seed", "7", "--sut", self });
        if (!std.meta.eql(got.term, .{ .exited = 1 })) r.wrong("{s}: {f}\n{s}", .{ name, got.term, got.stderr });
        r.expect(name, got.stderr, "spec " ++ spec ++ ": failed: transport\n");
        r.expect(name, got.stderr, try arena.print("\n  failed 10 of 10 re-runs\nat specs/heartbeat.dfl:{d}: (send cron (kwspec:cron:tick \"heartbeat\"))\n" ++
            "  the SUT closed the control channel and did not answer tick:heartbeat of cron\n", .{Runner.lineOf(text, send)}));
        try gate(&r, harness, self, &.{spec}, 0, &.{.{ .spec = spec, .summary = "failed transport" }});

        const doubted = "undelivered-to-its-own-exchange";
        const sent = try r.run(&.{ harness, "--spec", doubted, "--seed", "7", "--sut", self });
        if (!std.meta.eql(sent.term, .{ .exited = 1 })) r.wrong("{s} with another key: {f}\n{s}", .{ doubted, sent.term, sent.stderr });
        for ([_][]const u8{
            "spec " ++ doubted ++ ": failed: await-timeout\n",
            "  amqp deliver orders/sales.invoice {} waited ",
            " ms with the binding audit, which may take it too: the type of the exchange orders is not known\n",
        }) |line| r.expect(doubted ++ " with another key", sent.stderr, line);
    }

    for (fixtures) |f| {
        const path = try arena.print("test/ext-fixtures/refused/{s}.dfl", .{f.name});
        const got = try r.run(&.{
            dfl,                          "--check",                 "--library",           "src/kwspec.dfl",
            "src/kwspec/amqp.dfl",        "src/kwspec/cron.dfl",     "src/kwspec/host.dfl", "src/kwspec/http.dfl",
            "src/kwspec/http-client.dfl", "src/kwspec/contract.dfl", path,
        });
        if (!std.meta.eql(got.term, .{ .exited = 1 })) r.wrong("{s}: {f}\n{s}", .{ f.name, got.term, got.stderr });
        const output = try std.mem.concat(arena, u8, &.{ got.stdout, got.stderr });
        const text = try std.Io.Dir.cwd().readFileAlloc(init.io, path, arena, .unlimited);
        for (f.errors) |e| {
            const at_line = e.at orelse {
                r.expect(f.name, output, e.says);
                continue;
            };
            const line = Runner.lineOf(text, std.mem.find(u8, text, at_line).?);
            r.expect(f.name, output, try arena.print("{s}.dfl:{d}: error: ", .{ f.name, line }));
            const said_at = std.mem.find(u8, output, try arena.print("{s}.dfl:{d}: error: ", .{ f.name, line })) orelse continue;
            r.expect(f.name, output[said_at .. std.mem.findScalarPos(u8, output, said_at, '\n') orelse output.len], e.says);
        }
    }

    if (r.failures > 0) {
        std.debug.print("specs_test: {d} failures\n", .{r.failures});
        return 1;
    }
    std.debug.print("specs_test: {d} specs passed {d} times, {d} failed as they must, those and {d} more did in a suite run, {d} suites beside it ran theirs, and {d} fixtures did not compile\n", .{ passing.len, rounds, failing.len, used.len, beside.len, fixtures.len });
    return 0;
}
