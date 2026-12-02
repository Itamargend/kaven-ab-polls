load("@build_bazel_rules_swift//swift:swift.bzl", "swift_library")

swift_library(
    name = "KavenAbPolls",
    module_name = "KavenAbPolls",
    srcs = glob([
        "Sources/**/*.swift",
    ]),
    copts = [
        "-warnings-as-errors",
    ],
    deps = [
        "//submodules/SSignalKit/SwiftSignalKit",
        "//submodules/TelegramCore",
    ],
    visibility = [
        "//visibility:public",
    ],
)
