const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const version = b.option([]const u8, "version", "Version string (release builds pass the tag)") orelse "0.1.0-dev";

    const build_options = b.addOptions();
    build_options.addOption([]const u8, "version", version);

    // ---- zig-anything CLI
    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    exe_mod.addOptions("build_options", build_options);
    const exe = b.addExecutable(.{ .name = "zig-anything", .root_module = exe_mod });
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    b.step("run", "Run zig-anything").dependOn(&run_cmd.step);

    // ---- unit tests
    const unit_tests = b.addTest(.{ .root_module = exe_mod });
    const run_unit = b.addRunArtifact(unit_tests);
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_unit.step);

    // ---- fixture: tcli, the Zig port of tests/fixtures/tcli/python/tcli.py
    const tcli = addTcli(b, target, optimize, false);
    const tcli_bug = addTcli(b, target, optimize, true);
    const fixtures_step = b.step("fixtures", "Build test fixtures");
    fixtures_step.dependOn(&b.addInstallArtifact(tcli, .{}).step);
    fixtures_step.dependOn(&b.addInstallArtifact(tcli_bug, .{}).step);

    const tcli_tests = b.addTest(.{ .root_module = tcli.root_module });
    test_step.dependOn(&b.addRunArtifact(tcli_tests).step);

    // ---- end-to-end: record the Python original, replay the Zig port
    const e2e = b.addSystemCommand(&.{ "sh", "tests/e2e.sh" });
    e2e.addArtifactArg(exe);
    e2e.addArtifactArg(tcli);
    e2e.addArtifactArg(tcli_bug);
    e2e.has_side_effects = true;
    const e2e_step = b.step("e2e", "End-to-end tests (whole app and unit mode)");
    e2e_step.dependOn(&e2e.step);
    b.step("e2e-app", "Whole-app end-to-end test (tcli)").dependOn(&e2e.step);

    // ZIG goes in through `env`: setting it on the step would freeze the
    // whole environment at configure time (Zig caches it).
    const e2e_py = b.addSystemCommand(&.{ "env", b.fmt("ZIG={s}", .{b.graph.zig_exe}), "sh", "tests/e2e_unit_python.sh" });
    e2e_py.addArtifactArg(exe);
    e2e_py.has_side_effects = true;
    e2e_step.dependOn(&e2e_py.step);
    b.step("e2e-python", "Unit mode end-to-end test for Python").dependOn(&e2e_py.step);

    const e2e_c = b.addSystemCommand(&.{ "env", b.fmt("ZIG={s}", .{b.graph.zig_exe}), "sh", "tests/e2e_unit_c.sh" });
    e2e_c.addArtifactArg(exe);
    e2e_c.has_side_effects = true;
    e2e_step.dependOn(&e2e_c.step);
    b.step("e2e-c", "Unit mode end-to-end test for C").dependOn(&e2e_c.step);

    const e2e_js = b.addSystemCommand(&.{ "env", b.fmt("ZIG={s}", .{b.graph.zig_exe}), "sh", "tests/e2e_unit_js.sh" });
    e2e_js.addArtifactArg(exe);
    e2e_js.has_side_effects = true;
    e2e_step.dependOn(&e2e_js.step);
    b.step("e2e-js", "Unit mode end-to-end test for TypeScript/JavaScript").dependOn(&e2e_js.step);

    const e2e_agent = b.addSystemCommand(&.{ "env", b.fmt("ZIG={s}", .{b.graph.zig_exe}), "sh", "tests/e2e_agent.sh" });
    e2e_agent.addArtifactArg(exe);
    e2e_agent.has_side_effects = true;
    e2e_step.dependOn(&e2e_agent.step);
    b.step("e2e-agent", "End-to-end test for go, mcp and setup").dependOn(&e2e_agent.step);

    const e2e_fd = b.addSystemCommand(&.{ "env", b.fmt("ZIG={s}", .{b.graph.zig_exe}), "sh", "tests/e2e_frontdoor.sh" });
    e2e_fd.addArtifactArg(exe);
    e2e_fd.has_side_effects = true;
    e2e_step.dependOn(&e2e_fd.step);
    b.step("e2e-frontdoor", "End-to-end test for app front-door, wire and lift").dependOn(&e2e_fd.step);

    const e2e_http = b.addSystemCommand(&.{ "env", b.fmt("ZIG={s}", .{b.graph.zig_exe}), "sh", "tests/e2e_http.sh" });
    e2e_http.addArtifactArg(exe);
    e2e_http.has_side_effects = true;
    e2e_step.dependOn(&e2e_http.step);
    b.step("e2e-http", "End-to-end test for HTTP mode").dependOn(&e2e_http.step);

    const e2e_rb = b.addSystemCommand(&.{ "env", b.fmt("ZIG={s}", .{b.graph.zig_exe}), "sh", "tests/e2e_unit_ruby.sh" });
    e2e_rb.addArtifactArg(exe);
    e2e_rb.has_side_effects = true;
    e2e_step.dependOn(&e2e_rb.step);
    b.step("e2e-ruby", "Unit mode end-to-end test for Ruby").dependOn(&e2e_rb.step);

    const e2e_go = b.addSystemCommand(&.{ "env", b.fmt("ZIG={s}", .{b.graph.zig_exe}), "sh", "tests/e2e_unit_go.sh" });
    e2e_go.addArtifactArg(exe);
    e2e_go.has_side_effects = true;
    e2e_step.dependOn(&e2e_go.step);
    b.step("e2e-go", "Unit mode end-to-end test for Go").dependOn(&e2e_go.step);

    const e2e_java = b.addSystemCommand(&.{ "env", b.fmt("ZIG={s}", .{b.graph.zig_exe}), "sh", "tests/e2e_unit_java.sh" });
    e2e_java.addArtifactArg(exe);
    e2e_java.has_side_effects = true;
    e2e_step.dependOn(&e2e_java.step);
    b.step("e2e-java", "Unit mode end-to-end test for Java").dependOn(&e2e_java.step);

    const e2e_php = b.addSystemCommand(&.{ "env", b.fmt("ZIG={s}", .{b.graph.zig_exe}), "sh", "tests/e2e_unit_php.sh" });
    e2e_php.addArtifactArg(exe);
    e2e_php.has_side_effects = true;
    e2e_step.dependOn(&e2e_php.step);
    b.step("e2e-php", "Unit mode end-to-end test for PHP").dependOn(&e2e_php.step);

    const e2e_fx = b.addSystemCommand(&.{ "sh", "tests/e2e_effects.sh" });
    e2e_fx.addArtifactArg(exe);
    e2e_fx.has_side_effects = true;
    e2e_step.dependOn(&e2e_fx.step);
    b.step("e2e-effects", "End-to-end test for side-effect recording (SMTP, webhooks)").dependOn(&e2e_fx.step);

    const e2e_st = b.addSystemCommand(&.{ "sh", "tests/e2e_state.sh" });
    e2e_st.addArtifactArg(exe);
    e2e_st.has_side_effects = true;
    e2e_step.dependOn(&e2e_st.step);
    b.step("e2e-state", "End-to-end test for app state: files, database, float tolerance").dependOn(&e2e_st.step);

    const e2e_cs = b.addSystemCommand(&.{ "env", b.fmt("ZIG={s}", .{b.graph.zig_exe}), "sh", "tests/e2e_unit_csharp.sh" });
    e2e_cs.addArtifactArg(exe);
    e2e_cs.has_side_effects = true;
    e2e_step.dependOn(&e2e_cs.step);
    b.step("e2e-csharp", "Unit mode end-to-end test for C#").dependOn(&e2e_cs.step);

    const e2e_ps = b.addSystemCommand(&.{ "env", b.fmt("ZIG={s}", .{b.graph.zig_exe}), "sh", "tests/e2e_unit_powershell.sh" });
    e2e_ps.addArtifactArg(exe);
    e2e_ps.has_side_effects = true;
    e2e_step.dependOn(&e2e_ps.step);
    b.step("e2e-powershell", "Unit mode end-to-end test for PowerShell").dependOn(&e2e_ps.step);

    const e2e_kt = b.addSystemCommand(&.{ "env", b.fmt("ZIG={s}", .{b.graph.zig_exe}), "sh", "tests/e2e_unit_kotlin.sh" });
    e2e_kt.addArtifactArg(exe);
    e2e_kt.has_side_effects = true;
    e2e_step.dependOn(&e2e_kt.step);
    b.step("e2e-kotlin", "Unit mode end-to-end test for Kotlin").dependOn(&e2e_kt.step);
}

fn addTcli(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, bug: bool) *std.Build.Step.Compile {
    const opts = b.addOptions();
    opts.addOption(bool, "bug", bug);
    const mod = b.createModule(.{
        .root_source_file = b.path("tests/fixtures/tcli/zig/tcli.zig"),
        .target = target,
        .optimize = optimize,
        // getpid() comes from libc outside Linux.
        .link_libc = target.result.os.tag != .linux,
    });
    mod.addOptions("tcli_options", opts);
    return b.addExecutable(.{ .name = if (bug) "tcli-bug" else "tcli", .root_module = mod });
}
