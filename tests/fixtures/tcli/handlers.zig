//! Front-door handlers for tcli: every subcommand runs the Zig port in
//! tcli_impl.zig (a copy of tests/fixtures/tcli/zig/tcli.zig).
const std = @import("std");
const app = @import("app.zig");
const impl = @import("tcli_impl.zig");

fn run(ctx: *app.Ctx) !u8 {
    return impl.run(ctx.arena, ctx.io, ctx.args[1..], ctx.out, ctx.err);
}

pub fn upper(ctx: *app.Ctx) !u8 {
    return run(ctx);
}
pub fn len(ctx: *app.Ctx) !u8 {
    return run(ctx);
}
pub fn div(ctx: *app.Ctx) !u8 {
    return run(ctx);
}
pub fn words(ctx: *app.Ctx) !u8 {
    return run(ctx);
}
pub fn copy(ctx: *app.Ctx) !u8 {
    return run(ctx);
}
pub fn now(ctx: *app.Ctx) !u8 {
    return run(ctx);
}
pub fn _none(ctx: *app.Ctx) !u8 {
    return run(ctx);
}
pub fn _default(ctx: *app.Ctx) !u8 {
    return run(ctx);
}
