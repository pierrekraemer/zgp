const std = @import("std");
const Translator = @import("translate_c").Translator;

const zigglgen = @import("zigglgen");
const cimgui = @import("cimgui_zig");

fn addIncludePathsToTranslateC(translate_c: *const Translator, lib: *std.Build.Step.Compile) void {
    for (lib.root_module.include_dirs.items) |*included| {
        switch (included.*) {
            .path => translate_c.addIncludePath(included.path),
            .config_header_step => translate_c.addConfigHeader(included.config_header_step),
            .path_system => translate_c.addSystemIncludePath(included.path_system),
            .other_step => addIncludePathsToTranslateC(translate_c, included.other_step),
            else => unreachable,
        }
    }
}

pub fn build(b: *std.Build) void {
    const host = b.graph.host.result;
    // The bundled Eigen headers compile with the baseline x86-64 CPU on Windows.
    const target = b.standardTargetOptions(.{
        .default_target = if (host.os.tag == .windows and host.cpu.arch == .x86_64)
            .{ .cpu_model = .baseline }
        else
            .{},
    });
    const optimize = b.standardOptimizeOption(.{});
    const debug_deps = b.option(bool, "debug-deps", "Build C/C++ dependencies in debug mode when zgp is built in debug mode") orelse false;
    const deps_optimize: std.lang.Optimize = if (!debug_deps and optimize == .debug) .fast else optimize;

    // EXE MODULE

    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });

    // TRANSLATE C

    const translate_c = b.dependency("translate_c", .{});
    const translator: Translator = .init(translate_c, .{
        .c_source_file = b.path("src/c.h"),
        .target = target,
        .optimize = optimize,
    });

    const c_mod = translator.mod;
    exe_mod.addImport("c", c_mod);

    // FOR INCLUDE-ONLY THIRDPARTY HEADERS (WITHOUT BUILD STEPS)

    translator.addIncludePath(b.path("src/thirdparty"));

    // PREDICATES

    const predicates_dep = b.dependency("predicates", .{
        .target = target,
        .optimize = deps_optimize,
        // .lto = lto,
    });
    const predicates_lib = predicates_dep.artifact("predicates");
    addIncludePathsToTranslateC(&translator, predicates_lib);
    c_mod.linkLibrary(predicates_lib);
    // exe_mod.addImport("predicates", predicates_dep.module("predicates"));

    // CEIGEN

    const ceigen_dep = b.dependency("ceigen", .{
        .target = target,
        .optimize = deps_optimize,
        // .lto = lto,
    });
    const ceigen_lib = ceigen_dep.artifact("ceigen");
    addIncludePathsToTranslateC(&translator, ceigen_lib);
    c_mod.linkLibrary(ceigen_lib);
    // exe_mod.addImport("ceigen", ceigen_dep.module("ceigen"));

    // CLIBACC

    const clibacc_dep = b.dependency("clibacc", .{
        .target = target,
        .optimize = deps_optimize,
        // .lto = lto,
    });
    const clibacc_lib = clibacc_dep.artifact("clibacc");
    addIncludePathsToTranslateC(&translator, clibacc_lib);
    c_mod.linkLibrary(clibacc_lib);
    // exe_mod.addImport("clibacc", clibacc_dep.module("clibacc"));

    // GL_BINDINGS

    const gl_bindings = zigglgen.generateModule(b, .{
        .api = .gl,
        .version = .@"4.6",
        .profile = .core,
        // .extensions = &.{ .ARB_clip_control, .NV_scissor_exclusive },
    });
    exe_mod.addImport("gl", gl_bindings);

    // SDL

    const sdl_dep = b.dependency("sdl", .{
        .target = target,
        .optimize = deps_optimize,
        // .lto = lto,
        //.preferred_linkage = .static,
        //.strip = null,
        //.sanitize_c = null,
        //.pic = null,
        //.emscripten_pthreads = false,
        //.install_build_config_h = false,
    });
    const sdl_lib = sdl_dep.artifact("SDL3");
    addIncludePathsToTranslateC(&translator, sdl_lib);
    c_mod.linkLibrary(sdl_lib);

    // CIMGUI

    const cimgui_dep = b.dependency("cimgui_zig", .{
        .target = target,
        .optimize = deps_optimize,
        // .lto = lto,
        .platforms = &[_]cimgui.Platform{.sdl3},
        .renderers = &[_]cimgui.Renderer{.opengl3},
        .features = &[_]cimgui.Feature{ .internal, .docking },
    });
    const cimgui_lib = cimgui_dep.artifact("cimgui");
    addIncludePathsToTranslateC(&translator, cimgui_lib);
    c_mod.linkLibrary(cimgui_lib);

    // BUILD EXE

    const exe = b.addExecutable(.{
        .name = "zgp",
        .root_module = exe_mod,
    });
    // exe.lto = lto;
    exe.root_module.addIncludePath(b.path("src"));

    // NSIGHT

    // Nsight Graphics rejects the ELF layout of the self-hosted linker output ("invalid elf") and never injects its capture library.
    // Running it through the system strip rewrites a standard layout that Nsight accepts.
    const nsight_strip = b.addSystemCommand(&.{ "strip", "--strip-debug" });
    nsight_strip.addArtifactArg(exe);
    nsight_strip.addArg("-o");
    const nsight_exe = nsight_strip.addOutputFileArg("zgp-nsight");

    const nsight_step = b.step("nsight", "Build zgp-nsight, a copy of the app that Nsight Graphics can inject into");
    nsight_step.dependOn(&b.addInstallBinFile(nsight_exe, "zgp-nsight").step);

    // TINYEXR
    const tinyexr_dep = b.dependency("tinyexr", .{
        .target = target,
        .optimize = optimize,
        // .lto = lto,
    });
    const tinyexr_lib = tinyexr_dep.artifact("tinyexr");
    addIncludePathsToTranslateC(&translator, tinyexr_lib);
    c_mod.linkLibrary(tinyexr_lib);

    const zstbi_dep = b.dependency("zstbi", .{
        .target = target,
        .optimize = optimize,
    });

    exe_mod.addImport("zstbi", zstbi_dep.module("root"));

    b.installArtifact(exe);

    const textured_mod = b.createModule(.{
        .root_source_file = b.path("src/textured.zig"),
        .target = target,
        .optimize = optimize,
    });
    textured_mod.addImport("c", c_mod);
    textured_mod.addImport("gl", gl_bindings);
    textured_mod.addImport("zstbi", zstbi_dep.module("root"));
    const textured = b.addInstallArtifact(b.addExecutable(.{ .name = "zgp-textured", .root_module = textured_mod }), .{});
    b.getInstallStep().dependOn(&textured.step);
    const textured_step = b.step("textured", "Build the automatic textured mesh viewer");
    textured_step.dependOn(&textured.step);

    for ([_][]const u8{ "DroidSans.ttf", "fa-regular-400.ttf", "fa-solid-900.ttf" }) |font| {
        const install_font = b.addInstallFile(b.path(b.fmt("src/ui/{s}", .{font})), b.fmt("share/zgp/fonts/{s}", .{font}));
        b.getInstallStep().dependOn(&install_font.step);
        textured_step.dependOn(&install_font.step);
    }

    // RUN CMD

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();

    const run_step = b.step("run", "Run the app");
    run_step.dependOn(&run_cmd.step);

    // TESTS

    const exe_tests = b.addTest(.{
        .root_module = exe_mod,
    });

    const run_exe_tests = b.addRunArtifact(exe_tests);

    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&run_exe_tests.step);
}
