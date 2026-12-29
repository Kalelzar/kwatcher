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

//! The system under test of KWSPEC's phase 2a spike: `POST /orders` asks an
//! upstream for the item's price and publishes the priced order; a cron job
//! publishes a heartbeat. Over the broker it answers a request for a quote on
//! its `reply_to`, and asks for the stock of an item. `README.md` has the
//! behaviour, and what a harness needs to drive the `-Dtest-client` build.

const std = @import("std");
const core = @import("kw-core");
const kwatcher = @import("kwatcher");
const amqp = @import("kw-amqp");
const http = @import("kw-http");
const cron = @import("kw-cron");
const client = @import("kw-http-client");

const log = std.log.scoped(.kwspec_sut);

pub const std_options: std.Options = .{ .log_level = .info };

pub const Config = struct {
    server: kwatcher.server.Config = .{},
    driver: struct {
        public: http.Config = .{},
        upstream: client.Config,
        amqp: core.config.BaseConfig,
    },
    /// Consumer threads. An order holds one while the upstream answers.
    workers: u8 = 2,
};

/// A config that starts the app; printed when there is none.
pub const sample_config = @embedFile("kwspec-sut.example.json");

const Order = struct { item: Strict([]const u8, .string), qty: Strict(u32, .number) };
const Price = struct { price: Strict(u64, .number) };
/// `total` holds any `u32` quantity times any `u64` price.
const PricedOrder = struct { item: []const u8, qty: u32, total: u96 };
const Refusal = struct { @"error": []const u8 };

/// What the broker's messages to the app hold.
const QuoteRequest = core.schema.Schema(1, "kwspec-sut.quote-request", struct { item: []const u8, qty: u32 });
const Stock = core.schema.Schema(1, "kwspec-sut.stock", struct { item: []const u8, left: u32 });

const StockRequest = struct { item: []const u8 };
const LowStock = struct { item: []const u8, left: u32 };
/// Fewer than these are left when the stock is low.
const low_stock = 5;

/// A `T` that is a JSON `token` on the wire; a number is an integer in
/// digits. std.json alone also reads a number from a string, a string from an
/// array of bytes, and an integer from a fraction or exponent, which it
/// rounds to an `f128` first.
fn Strict(comptime T: type, comptime token: std.json.TokenType) type {
    return struct {
        value: T,

        pub fn jsonParse(arena: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) std.json.ParseError(@TypeOf(source.*))!@This() {
            if (try source.peekNextTokenType() != token) return error.UnexpectedToken;
            if (token != .number) return .{ .value = try std.json.innerParse(T, arena, source, options) };
            return switch (try source.nextAllocMax(arena, .alloc_if_needed, options.max_value_len.?)) {
                inline .number, .allocated_number => |digits| .{ .value = try std.fmt.parseInt(T, digits, 10) },
                else => unreachable, // peeked above
            };
        }
    };
}

/// Nothing in the routes' templates is filled in from a context.
const RouteContext = struct {};

const PublicRoutes = struct {
    pub fn @"POST /orders @createOrder"(ctx: http.data.Request(null), inj: *core.deps.DepCtx) !OrderResponse {
        // Parsed here, not by the driver (`Request(Order)`): its default
        // error handler answers a bad body with a 500.
        const order = std.json.parseFromSliceLeaky(Order, ctx.response.arena, ctx.request.body() orelse "", .{}) catch
            return .{ .value = .{ .bad_request = .{ .@"error" = "body" } } };

        const total = priceOf(order.item.value, order.qty.value, inj) catch |err| {
            log.warn("no price for '{s}': {t}", .{ order.item.value, err });
            return .{ .value = .{ .bad_gateway = .{ .@"error" = "upstream" } } };
        };

        const priced: PricedOrder = .{ .item = order.item.value, .qty = order.qty.value, .total = total };
        const broker = try inj.require(Scheduler(.amqp));
        try broker.publishOwned(.{ .priced = .{priced} }, .{ .inj = inj });
        return .{ .value = .{ .created = priced } };
    }
};

/// What `qty` of `item` cost at the upstream's price.
fn priceOf(item: []const u8, qty: u32, inj: *core.deps.DepCtx) !u96 {
    const upstream = try inj.require(Scheduler(.upstream));
    const answer = try upstream.invoke(.price, .{ .query = .{ .item = item } }, .{ .inj = inj });
    return @as(u96, qty) * answer.success;
}

/// `http.data.Json` with this app's error body instead of `ProblemDetails`.
const OrderResponse = struct {
    value: http.data.ApiResult(PricedOrder, Refusal, .{ .created, .bad_request, .bad_gateway }),

    pub fn write(self: *const OrderResponse, _: std.Io, writer: *std.Io.Writer, res: *http.Response) !void {
        res.content_type = .JSON;
        res.status = @backingInt(std.meta.activeTag(self.value));
        switch (self.value) {
            inline else => |body| try std.json.fmt(body, .{}).format(writer),
        }
    }
};

const UpstreamRoutes = struct {
    pub const @"GET /price @price" = struct {
        pub const Ctx = struct { query: struct { item: []const u8 } };

        pub fn request(_: Ctx) void {}

        pub fn success(ctx: struct { body: Price }) u64 {
            return ctx.body.price.value;
        }

        /// Claimed so the real transport doesn't follow it: a redirect is
        /// not a 2xx, in either build.
        pub fn redirect() error{UnexpectedStatus}!void {
            return error.UnexpectedStatus;
        }
    };
};

const AmqpRoutes = struct {
    pub fn @"publish:priced amq.direct/orders.priced"(ctx: struct { PricedOrder }) PricedOrder {
        return ctx[0];
    }

    pub fn @"publish:heartbeat amq.direct/sut.heartbeat"(ctx: struct { u64 }) struct { n: u64 } {
        return .{ .n = ctx[0] };
    }

    /// Published to the request's `reply_to`. One that can't be priced is
    /// rejected, and gets no answer.
    pub fn @"reply:quote amq.direct/orders.quote"(request: QuoteRequest, inj: *core.deps.DepCtx) !PricedOrder {
        return .{ .item = request.item, .qty = request.qty, .total = try priceOf(request.item, request.qty, inj) };
    }

    pub fn @"publish:stock-ask amq.direct/stock.ask"(ctx: struct { []const u8 }) core.schema.Message(StockRequest) {
        return .{ .schema = .{ .item = ctx[0] }, .options = .{ .reply_to = "sut.stock" } };
    }

    /// The answer to `stock-ask`.
    pub fn @"consume:stock amq.direct/sut.stock"(stock: Stock, inj: *core.deps.DepCtx) !void {
        if (stock.left >= low_stock) return;
        const broker = try inj.require(Scheduler(.amqp));
        try broker.publishOwned(.{ .@"stock-low" = .{LowStock{ .item = stock.item, .left = stock.left }} }, .{ .inj = inj });
    }

    pub fn @"publish:stock-low amq.direct/stock.low"(ctx: struct { LowStock }) LowStock {
        return ctx[0];
    }
};

const CronRoutes = struct {
    pub fn @"heartbeat 0 * * * * *"(beats: *Beats, inj: *core.deps.DepCtx) !void {
        const n = beats.count.fetchAdd(1, .monotonic) + 1;
        const broker = try inj.require(Scheduler(.amqp));
        try broker.publishOwned(.{ .heartbeat = .{n} }, .{ .inj = inj });
    }

    pub fn @"stock_check 0 0 * * * *"(inj: *core.deps.DepCtx) !void {
        const broker = try inj.require(Scheduler(.amqp));
        try broker.publishOwned(.{ .@"stock-ask" = .{"mug"} }, .{ .inj = inj });
    }
};

/// Heartbeats since the app started.
const Beats = struct { count: std.atomic.Value(u64) = .init(0) };

const client_info: core.schema.Client.V1 = .{ .name = "kwspec-sut", .version = "0.1.0" };

/// The mounts' keys name their test clients' fds: `KW_TEST_CLIENT_UPSTREAM`,
/// `KW_TEST_CLIENT_AMQP`, `KW_TEST_CLIENT_CRON`.
const drivers = core.DriverRegistry.new()
    .client(client_info)
    .registerHandler(http.Driver.new(.public)
        .config("driver.public")
        .listen(true)
        .jobs(1)
        .routes(http.From(PublicRoutes, RouteContext))
        .error_handler(http.DefaultErrorHandler)
        .build())
    .registerHandler(client.Driver.new(.upstream)
        .config("driver.upstream")
        .listen(true)
        .jobs(1)
        .routes(client.From(UpstreamRoutes, RouteContext))
        .error_handler(client.DefaultErrorHandler)
        .build())
    .registerHandler(amqp.Driver.new(.amqp)
        .config("driver.amqp")
        .listen(true)
        .jobs(1)
        .routes(amqp.From(AmqpRoutes, RouteContext))
        .build())
    .registerHandler(cron.Driver.new(.cron)
    .listen(true)
    .jobs(1)
    .routes(cron.From(CronRoutes))
    .build());

const Scheduler = drivers.SchedulerMap();

/// Builds the app on `config` and hands its server to `runner.run`, which
/// starts it; the app is torn down when `run` returns.
pub fn serve(gpa: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, config: Config, runner: anytype) !void {
    var persistent = core.mem.PersistentAllocator.init(io, gpa);
    defer persistent.deinit();
    const root = try persistent.suballocator("kwspec-sut");
    const di = try root.suballocator("di");

    var owner = struct { persistent: *core.mem.PersistentAllocator }{ .persistent = &persistent };
    var defaults = kwatcher.default.Static(Config, client_info).init(io, config, gpa);
    var beats: Beats = .{};
    // As `client.defaultFor` wires it, but owned by this call: `defaultFor`
    // keeps one per process and doesn't reset it at teardown, and the tests
    // serve the app more than once.
    var upstream: client.default.Static(RouteContext, Config, "driver.upstream", "upstream") = .{};

    var deps = kwatcher.default.bindDefault(
        core.deps.DependencyContainer(Config).new(io, drivers, di).static(.all, &owner),
        .all,
        &defaults,
    )
        .with(.all, kwatcher.default.config(kwatcher.server.Config, "server"), di)
        .with(.public, kwatcher.default.config(http.Config, "driver.public"), di)
        .static(.upstream, &upstream)
        // For every mount: `invoke` runs in the scope of its caller.
        .scoped(.all, client.engine.RequestArena)
        .with(.amqp, amqp.defaultFor(drivers, RouteContext), di)
        .static(.cron, &beats);

    var server = kwatcher.server.Server(@TypeOf(deps), drivers).init(io, environ, root, deps, config.workers) catch |err| {
        deps.deinit(di);
        return err;
    };
    defer server.deinit();
    try runner.run(&server);
}

pub fn main(init: std.process.Init) !void {
    var arena: std.heap.ArenaAllocator = .init(init.gpa);
    defer arena.deinit();
    const config = try core.config.findConfigFile(Config, arena.allocator(), init.io, init.environ_map, "kwspec-sut") orelse {
        log.err("no config: create 'kwspec-sut.json' in the working directory, for example:", .{});
        std.debug.print("{s}", .{sample_config});
        return error.MissingConfig;
    };

    const Foreground = struct {
        pub fn run(_: @This(), server: anytype) !void {
            try server.start();
        }
    };
    try serve(init.gpa, init.io, init.environ_map, config, Foreground{});
}
