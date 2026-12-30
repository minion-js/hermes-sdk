# Minion Hermes SDK

Windows builds of [Hermes](https://github.com/facebook/hermes) (`hermesvm.dll`) with the JSI and
Hermes headers a host needs to create a runtime. Minion's Windows host runs the same Hermes
bytecode as its Android host.

- Hermes: facebook/hermes at the commit in [`REVISION`](REVISION)
  (`fd22091391c38ea0111fdd45bd2693d2f50bfc6f`). It is the revision of
  `hermes-compiler@260318099.0.8` and `com.facebook.hermes:hermes-android:260318099.0.8`, which
  Minion pins. Both run Hermes bytecode (HBC) version 99.
- Changes to Hermes: the patches in [`patches/`](patches), see [below](#patches).
- Targets: `windows-x64` and `windows-arm64`, for Windows 10 2004 and later.
- Releases: `<version>-minion.<n>`, where `<version>` is the `hermes-compiler` version in
  [`VERSION`](VERSION) and `<n>` is [`RELEASE`](RELEASE).

## Release assets

```
https://github.com/minion-js/hermes-sdk/releases/download/<version>-minion.<n>/hermes-sdk-windows-x64.zip
https://github.com/minion-js/hermes-sdk/releases/download/<version>-minion.<n>/hermes-sdk-windows-arm64.zip
https://github.com/minion-js/hermes-sdk/releases/download/<version>-minion.<n>/SHA256SUMS
```

A release can hold only some of the targets. For example, `260318099.0.8-minion.5` has `windows-x64`
only, and the newest `windows-arm64` build is in `260318099.0.8-minion.3`. `SHA256SUMS` lists the
files of a release.

| Path in the zip                                     | Contents                                                                 |
| --------------------------------------------------- | ------------------------------------------------------------------------ |
| `bin/hermesvm.dll`                                  | The Hermes VM and bytecode compiler                                      |
| `lib/hermesvm.lib`                                  | Import library                                                           |
| `include/jsi/`                                      | JSI headers and `jsi.cpp`                                                |
| `include/hermes/hermes.h`, `include/hermes/Public/` | `makeHermesRuntime`, `makeHermesRootAPI` and `hermes::vm::RuntimeConfig` |
| `LICENSE`                                           | The Hermes license (MIT)                                                 |
| `THIRD_PARTY_LICENSES`                              | Licenses of the third-party code linked into the DLL                     |
| `MINION.md`                                         | Revision, release, bytecode version, toolchain and usage notes           |

The headers are the set Hermes' own CMake install rules publish (`include/jsi`,
`include/hermes/Public`) plus `hermes/hermes.h`. None of them includes anything outside the zip.

## Using the SDK

```cmake
add_library(hermesvm SHARED IMPORTED)
set_target_properties(hermesvm PROPERTIES
    IMPORTED_LOCATION "${HERMES_SDK}/bin/hermesvm.dll"
    IMPORTED_IMPLIB "${HERMES_SDK}/lib/hermesvm.lib"
    INTERFACE_INCLUDE_DIRECTORIES "${HERMES_SDK}/include"
    INTERFACE_COMPILE_DEFINITIONS "HERMES_EXPORT=__declspec(dllimport)")

set(CMAKE_MSVC_RUNTIME_LIBRARY MultiThreadedDLL)
target_sources(host PRIVATE "${HERMES_SDK}/include/jsi/jsi.cpp")
target_link_libraries(host PRIVATE hermesvm)
```

- **JSI is compiled by the host.** `hermesvm.dll` links its own copy of JSI and does not export
  it, as on Android, where Minion builds `jsi.cpp` itself. JSI's classes are interfaces, and
  exceptions such as `jsi::JSError` thrown in the DLL are caught by type in the host.
- **`HERMES_EXPORT=__declspec(dllimport)`.** `hermes/Public/HermesExport.h` defaults to
  `dllexport` under MSVC. Warnings C4251 and C4275 about Hermes classes that derive from JSI
  types are expected.
- **`/MD` in every configuration, without iterator debugging.** `std` types such as
  `hermes::vm::RuntimeConfig` and `std::unique_ptr<HermesRuntime>` cross the DLL boundary, so the
  host must use the release DLL runtime (`/MD`, not `/MDd`) even in its Debug build.
- **Runtime files.** Ship `hermesvm.dll` next to the executable. It needs the Visual C++
  2015-2026 runtime (`msvcp140.dll`, `vcruntime140.dll`, `vcruntime140_1.dll`) at least as new
  as the MSVC version in `MINION.md`, and the ICU of Windows (`icu.dll`), which Windows 10 1903
  and later include.
- **Bytecode.** Compile bundles with `hermes-compiler@260318099.0.8`, as Minion's bundler does.
  `IHermesRootAPI::getBytecodeVersion()` returns the version the DLL runs. HBC files store theirs
  in the `uint32_t` after the 8-byte magic.

`clang-cl` and MSVC hosts both work. The smoke test builds with MSVC against the clang-cl DLL.

## Build configuration

Unless `HERMES_PGO` is set, the DLL is a CMake `Release` build with Ninja, Visual Studio's
`clang-cl`, MSVC's `link.exe` and `lib.exe`, and the DLL C runtime (`/MD`). `clang-cl` supports
computed gotos, so Hermes uses its faster indirect threaded interpreter. MSVC does not support
them. `lld-link` cannot link the DLL: Hermes passes `/WHOLEARCHIVE:hermesvm_a`, a target name that
`link.exe` matches against the libraries on its command line but `lld-link` tries to open as a
file.

| Option                       | Value                                                | Why                                                                                                                                                                                                                                                                                                                                                                                                                                                                               |
| ---------------------------- | ---------------------------------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `HERMES_ENABLE_INTL`         | `ON`                                                 | `patches/windows-intl.patch` fills `Intl` from the ICU of Windows.                                                                                                                                                                                                                                                                                                                                                                                                                |
| `HERMES_ALLOW_BOOST_CONTEXT` | `0`                                                  | Hermes compiles `eval` and `new Function` on a stack of 8 MB. Boost.Context's stack is committed when a runtime starts, which costs every runtime 8 MB of private memory. Without it Hermes compiles on a thread, whose stack `patches/serial-executor-stack.patch` reserves without committing it. A small `new Function` takes about 0.07 ms instead of 0.04 ms.                                                                                                                |
| ICU                          | The ICU of Windows                                   | `CMAKE_SYSTEM_VERSION=10.0.19041.0` and `CMAKE_DISABLE_FIND_PACKAGE_ICU` make Hermes use `icu.dll` through the Windows SDK, never an ICU found on the build machine. `Intl`, `String.prototype.normalize` and `localeCompare` use it.                                                                                                                                                                                                                                             |
| `HERMES_ENABLE_DEBUGGER`     | `OFF`                                                | As in the Android release AAR. There is no CDP debugger and no heap snapshot support. The sampling profiler works.                                                                                                                                                                                                                                                                                                                                                                |
| `HERMES_BUILD_SHARED_JSI`    | `OFF`                                                | JSI is linked into the DLL and compiled again by the host (see above).                                                                                                                                                                                                                                                                                                                                                                                                            |
| `CMAKE_<LANG>_FLAGS_RELEASE` | `/O2 /Ob2 /DNDEBUG -Wno-undef`, plus `/EHsc` for C++ | Hermes' Windows CI builds with MSVC. Hermes treats `clang-cl` as a GCC-compatible compiler, so (1) it turns on `-Werror=undef`, but `clang-cl` does not define `__GNUC__` and llvh tests it with `#if`; (2) it removes `/EHsc` and passes `-fexceptions`/`-fno-exceptions` and `-frtti`/`-fno-rtti`, which `clang-cl` ignores. The release flags come after Hermes' flags, so every C++ file is built with exceptions and RTTI on. Hermes code that does not throw is unaffected. |

Unlike the Android AAR, these builds use the default 64-bit heap value encoding.

## Patches

`build.ps1 sync` applies every file in [`patches/`](patches) to the Hermes checkout, in the order
of the names. The patches have the license of Hermes.

**`serial-executor-stack.patch`** gives the thread that compiles `eval` and `new Function` the
stack size that Hermes asks for. Hermes does this on other platforms only; on Windows the thread
had the stack size of the executable.

**`windows-intl.patch`** adds `Intl` on Windows. Hermes' ICU `Intl` is written for the C++ API of
ICU, and `icu.dll` exports the C API only. The patch adds a back end for that C API
(`lib/Platform/Intl/PlatformIntlWindows.cpp`) with the language data of Windows, so no ICU has to
be shipped. It calls no function that is newer than Windows 10 2004.

- `Intl.DateTimeFormat`, `Intl.NumberFormat`, `Intl.Collator`, `Intl.getCanonicalLocales` and the
  `toLocaleString`, `toLocaleUpperCase`, `toLocaleLowerCase` and `localeCompare` methods, with
  their `locales` and `options`. Hermes has no other `Intl` constructors, such as `PluralRules`.
- Without a locale, texts follow the regional format of the user in the settings of Windows, with
  its clock and calendar.
- The texts come from the ICU of the Windows version, so they can differ in details from a newer
  ICU, for example that of Node.js.
- Without a `timeZone`, a text has the date and the time that `getDate()` and `getHours()` give. The
  `Date` of Hermes on Windows applies today's rules of the user's time zone to every year; with a
  `timeZone`, a text follows the history of that zone.
- Equal date formats of a thread share one ICU format, which takes about 60 KB.
- A language tag with a variant of four characters, such as `de-1996`, is valid. Hermes rejected it.

## Building

Requirements:

- Visual Studio 2022 or later, or its Build Tools, with these components:
    - MSVC x64/x86 build tools (`Microsoft.VisualStudio.Component.VC.Tools.x86.x64`)
    - MSVC ARM64 build tools (`Microsoft.VisualStudio.Component.VC.Tools.ARM64`)
    - C++ Clang compiler for Windows (`Microsoft.VisualStudio.Component.VC.Llvm.Clang`)
    - C++ CMake tools for Windows (CMake 3.21+ and Ninja on `PATH` also work)
    - A Windows 10/11 SDK
- Git, Python 3 and, for the smoke test, Node.js.
- About 4 GB for the checkout and both build directories.

If a component is missing, the script prints the `setup.exe modify` command that adds it.

```powershell
.\build.ps1 sync                  # facebook/hermes at REVISION, with the patches
.\build.ps1 build                 # both targets, zips and SHA256SUMS in out/
.\build.ps1 build windows-x64     # one target
.\build.ps1 test windows-x64      # smoke test a packaged target
.\build.ps1 all                   # sync, build and test (the default)
```

| Variable          | Default             | Meaning                                                                                                                                |
| ----------------- | ------------------- | -------------------------------------------------------------------------------------------------------------------------------------- |
| `HERMES_SDK_WORK` | `~\hermes-sdk-work` | The Hermes checkout, build directories, package staging and the smoke test build                                                       |
| `HERMES_SDK_OUT`  | `.\out`             | Release zips and `SHA256SUMS`                                                                                                          |
| `MINION_RELEASE`  | `RELEASE`           | `<n>` written into `MINION.md`                                                                                                         |
| `HERMES_PGO`      | not set             | `windows-x64` only: `generate`, or the path of a merged `.profdata` file. See [the profile build](#optional-windows-x64-profile-build) |
| `JOBS`            | logical CPU count   | Ninja parallelism                                                                                                                      |

`windows-arm64` is cross-compiled. Hermes compiles its internal JavaScript with `hermesc` while
building the VM. The script therefore builds `hermesc` for the host first (in the host target's
build directory) and passes its `ImportHostCompilers.cmake` to the arm64 build. Each build checks
with `dumpbin /exports` that the DLL exports `makeHermesRuntime`, `makeHermesRootAPI`,
`makeThreadSafeHermesRuntime` and `hardenedHermesRuntimeConfig`.

### Smoke test

[`test/`](test) builds `hermes_smoke.exe` against an extracted zip, as a host would. It creates
runtimes with Minion's `RuntimeConfig` and runs [`smoke.js`](test/smoke.js) twice: from source,
and as bytecode from the `hermes-compiler` pinned in [`test/package.json`](test/package.json),
compiled with Minion's bundler flags. Both runs must produce the same result. The test also checks
a `jsi::JSError` across the DLL boundary, host functions, microtasks, garbage collection and the
sampling profiler. The checks of `Intl` use texts that do not change between versions of ICU.

A bytecode version mismatch exits with code 2 and names both versions:

```
FAIL: bytecode version mismatch: smoke.hbc is HBC version 98, but hermesvm.dll runs HBC version 99. ...
```

`test` only runs targets the host can execute. The workflow runs `windows-arm64` on a
`windows-11-arm` runner.

### GitHub Actions

Run the **Build** workflow manually. It builds both targets on `windows-latest`, smoke tests x64
there and arm64 on `windows-11-arm`, and uploads one artifact per target. Select `release` to
publish the zips and a `SHA256SUMS` file under `<version>-minion.<n>`.
[`build.yml`](.github/workflows/build.yml)

## Changing the Hermes revision

1. Set `REVISION` to the facebook/hermes commit of the new `hermes-compiler` / `hermes-android`
   release, set `VERSION` to that release's version and reset `RELEASE` to `1`.
2. Update `hermes-compiler` in `test/package.json` and run `npm install --package-lock-only` in
   `test/`.
3. Run `.\build.ps1 all`. If a patch no longer applies, port it to the new revision and replace the
   file with the output of `git diff`.

Bump `RELEASE` for every new release on the same revision.

## Optional Windows x64 profile build

Use a separate work and output directory. Run `./build.ps1 sync` once. Use the
same checkout, LLVM version and patches for training and packaging.

1. Set `$env:HERMES_PGO = 'generate'` and run `./build.ps1 build windows-x64`.
   The instrumented DLL in `build/windows-x64-train/lib` is for training only.
2. Load it in a local copy of the host. Set `LLVM_PROFILE_FILE` to an absolute
   path ending in `%p.profraw`. Exercise startup, navigation, hover, scrolling,
   page transitions and list creation. On Windows call the training DLL's
   exported `int __llvm_profile_write_file(void)` before terminating the host
   if normal shutdown does not flush the counters. Check for nonempty files.
3. Merge the raw profiles with the matching LLVM tools. For example,
   `llvm-profdata merge -weighted-input=5,list.profraw navigation.profraw -o app.profdata`.
   Retain the input weights and merged file with the local build records.
4. Set `$env:HERMES_PGO = (Resolve-Path ./app.profdata).Path`, then run
   `./build.ps1 build windows-x64` and `./build.ps1 test windows-x64`.
   This uses ThinLTO and lld-link. The package records the profile SHA-256.
   Clear `HERMES_PGO` to return to the default toolchain.

When updating Hermes check the whole-archive option in `lib/CMakeLists.txt`
against `profile.cmake`. Regenerate the profile for every compiler or source change.

The Windows x64 minion.5 release includes the merged `windows-x64.profdata`.
Verify it against SHA256SUMS and set HERMES_PGO to its absolute path to reuse
the training data. Training and release builds use only the source basename
for local function profiles. Review the decoded profile before distributing it.

## License

The scripts, test, workflow and documentation here are MIT licensed ([`LICENSE`](LICENSE)). The
SDK builds are Hermes code under its MIT license, with bundled third-party code under its own
licenses; see [`NOTICE`](NOTICE).
