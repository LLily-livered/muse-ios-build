// swift-tools-version:5.9
import PackageDescription

// Gecko spike: the plugin target also compiles the Reynard
// GeckoView Swift layer (Sources/GeckoView) so the account page
// can render with GeckoSession. Engine headers/libs come from a
// Firefox dist tree that CI symlinks to Sources/gecko-dist
// (see ci/build-spike.sh). Without that symlink this package will
// not compile -- that is intentional and documented in README.
//
// SwiftPM does not allow mixed-language targets, so the ObjC/C++
// bridge files live in the separate GeckoObjC target
// (Sources/GeckoObjC, public headers in include/ with an explicit
// module map) and the Swift plugin target depends on it. The
// plugin target/product name is unchanged so Tauri's iOS plugin
// registration (init_plugin_account_session) is unaffected.
let package = Package(
  name: "tauri-plugin-account-session",
  platforms: [
    .iOS(.v14)
  ],
  products: [
    .library(
      name: "tauri-plugin-account-session",
      type: .static,
      targets: ["tauri-plugin-account-session"]
    )
  ],
  dependencies: [
    .package(name: "Tauri", path: "../.tauri/tauri-api")
  ],
  targets: [
    .target(
      name: "GeckoObjC",
      path: "Sources/GeckoObjC",
      publicHeadersPath: "include",
      cSettings: [
        .headerSearchPath("../gecko-dist/include"),
        .headerSearchPath("../gecko-dist/include/GeckoView"),
      ],
      cxxSettings: [
        .headerSearchPath("../gecko-dist/include"),
        .headerSearchPath("../gecko-dist/include/GeckoView"),
      ]
    ),
    .target(
      name: "tauri-plugin-account-session",
      dependencies: [
        "GeckoObjC",
        .product(name: "Tauri", package: "Tauri")
      ],
      path: "Sources",
      // SpikeApp.swift is not part of this package (run #6 failed
      // compiling a stray copy against a nonexistent
      // GeckoRuntimeDelegate); exclude it if one is dropped in.
      exclude: ["gecko-dist", "GeckoObjC", "GeckoView/Info.plist", "SpikeApp.swift"],
      swiftSettings: [
        .unsafeFlags([
          "-I", "Sources/gecko-dist/include",
          "-I", "Sources/gecko-dist/include/GeckoView",
        ])
      ],
      linkerSettings: [
        .unsafeFlags([
          "-L", "Sources/gecko-dist/bin",
          "Sources/gecko-dist/bin/XUL",
          "-lmozglue", "-lnss3", "-lfreebl3", "-lsoftokn3",
          "-llgpllibs", "-lmozavcodec", "-lmozavutil",
          "-lgkcodecs", "-lmozinference", "-lsqlite3",
          // No -Wl,-rpath here: Xcode LD_RUNPATH_SEARCH_PATHS
          // (scripts/build-ios-ipa.sh) owns the runpath.
        ])
      ]
    )
  ]
)
