const std = @import("std");
const Translator = @import("translate_c").Translator;

pub fn build(b: *std.Build) !void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const coretext_enabled = b.option(bool, "enable-coretext", "Build coretext") orelse false;
    const freetype_enabled = b.option(bool, "enable-freetype", "Build freetype") orelse true;

    const freetype = b.dependency("freetype", .{
        .target = target,
        .optimize = optimize,
        .@"enable-libpng" = true,
    });

    // The freetype module is ours: upstream's Zig bindings (freetype/, copied
    // from allyourcodebase/freetype) over our own translation of its headers,
    // since Zig 0.17 drops the @cImport upstream's c.zig relied on. It is
    // exported so a consumer that also uses freetype directly reaches it through
    // us rather than declaring its own dependency. Declaring it separately means
    // pinning the same version twice and repeating these options exactly; get
    // either wrong and freetype's sources land in two distinct modules, which is
    // a hard error ("file exists in multiple modules").
    const freetype_c: Translator = .init(b.dependency("translate_c", .{}), .{
        .c_source_file = freetype.path("freetype-zig.h"),
        .target = target,
        .optimize = optimize,
    });
    freetype_c.addIncludePath(freetype.artifact("freetype").getEmittedIncludeTree());
    disableCFortify(freetype_c);
    const freetype_module = b.addModule("freetype", .{
        .root_source_file = b.path("freetype/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "freetype_c", .module = freetype_c.mod }},
    });
    freetype_module.linkLibrary(freetype.artifact("freetype"));

    const upstream = b.dependency("harfbuzz", .{});

    // The bindings have to agree with the backends this build actually
    // compiles in: hb-coretext.h only with -Denable-coretext.
    const harfbuzz_h = b.addWriteFiles().add("harfbuzz-zig.h", if (coretext_enabled)
        "#include <hb.h>\n#include <hb-ft.h>\n#include <hb-coretext.h>\n"
    else
        "#include <hb.h>\n#include <hb-ft.h>\n");
    const harfbuzz_c: Translator = .init(b.dependency("translate_c", .{}), .{
        .c_source_file = harfbuzz_h,
        .target = target,
        .optimize = optimize,
    });
    harfbuzz_c.addIncludePath(upstream.path("src"));
    harfbuzz_c.addIncludePath(freetype.artifact("freetype").getEmittedIncludeTree());
    disableCFortify(harfbuzz_c);

    const module = b.addModule("harfbuzz", .{
        .root_source_file = b.path("main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "freetype", .module = freetype_module },
            .{ .name = "harfbuzz_c", .module = harfbuzz_c.mod },
        },
    });

    const lib = b.addLibrary(.{
        .name = "harfbuzz",
        .linkage = .static,
        .root_module = b.createModule(.{
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .link_libcpp = true,
        }),
    });
    lib.root_module.addIncludePath(upstream.path("src"));

    const freetype_dep = b.dependency("freetype", .{
        .target = target,
        .optimize = optimize,
        .@"enable-libpng" = true,
    });
    lib.root_module.linkLibrary(freetype_dep.artifact("freetype"));

    var flags: std.ArrayList([]const u8) = .empty;
    defer flags.deinit(b.allocator);

    try flags.appendSlice(b.allocator, &.{
        "-DHAVE_STDBOOL_H",
    });
    if (target.result.os.tag != .windows) {
        try flags.appendSlice(b.allocator, &.{
            "-DHAVE_UNISTD_H",
            "-DHAVE_SYS_MMAN_H",
            "-DHAVE_PTHREAD=1",
        });
    }
    if (freetype_enabled) try flags.appendSlice(b.allocator, &.{
        "-DHAVE_FREETYPE=1",

        // Let's just assume a new freetype
        "-DHAVE_FT_GET_VAR_BLEND_COORDINATES=1",
        "-DHAVE_FT_SET_VAR_BLEND_COORDINATES=1",
        "-DHAVE_FT_DONE_MM_VAR=1",
        "-DHAVE_FT_GET_TRANSFORM=1",
    });
    if (coretext_enabled) {
        try flags.appendSlice(b.allocator, &.{"-DHAVE_CORETEXT=1"});
        lib.root_module.linkFramework("CoreText", .{});
        module.linkFramework("CoreText", .{});
    }

    lib.root_module.addCSourceFile(.{
        .file = upstream.path("src/harfbuzz.cc"),
        .flags = flags.items,
    });
    lib.installHeadersDirectory(
        upstream.path("src"),
        "",
        .{ .include_extensions = &.{".h"} },
    );

    b.installArtifact(lib);

    {
        const test_exe = b.addTest(.{
            .name = "test",
            .root_module = module,
        });
        test_exe.root_module.linkLibrary(lib);

        var it = module.import_table.iterator();
        while (it.next()) |entry| test_exe.root_module.addImport(entry.key_ptr.*, entry.value_ptr.*);
        test_exe.root_module.linkLibrary(freetype_dep.artifact("freetype"));
        const tests_run = b.addRunArtifact(test_exe);
        const test_step = b.step("test", "Run tests");
        test_step.dependOn(&tests_run.step);
    }
}

/// Zig 0.16's translate-c emits an unused local for glibc/mingw's fortified
/// `wcscat_s` wrappers under --release=safe, failing the compile; at level 0
/// the headers skip them. Only the translation sees this: the C libraries
/// keep their own flags.
fn disableCFortify(tc: Translator) void {
    tc.defineCMacro("_FORTIFY_SOURCE", "0");
}
