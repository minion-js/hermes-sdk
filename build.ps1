<#
Builds Hermes' hermesvm.dll with its JSI and Hermes headers for Windows.

Usage: .\build.ps1 [sync|build|test|all] [target...]
  sync   check out facebook/hermes at REVISION and apply patches/
  build  build hermesvm for each target, package it and write SHA256SUMS
  test   run the smoke test in test/ against each packaged target the host can run
  all    sync, build, then test (default)

Targets: windows-x64 windows-arm64 (default: both). arm64 is cross-compiled on an x64 host
with the host build's hermesc.

Environment:
  HERMES_SDK_WORK  checkout and build directory (default: $HOME\hermes-sdk-work)
  HERMES_SDK_OUT   where the release zips and SHA256SUMS are written (default: .\out)
  MINION_RELEASE   the <n> in the <revision>-minion.<n> release tag (default: from .\RELEASE)
  HERMES_PGO       windows-x64 only: generate, or a merged LLVM .profdata file for ThinLTO
  JOBS             ninja parallelism (default: logical CPU count)
#>
param(
    [Parameter(Position = 0)]
    [string]$Command = 'all',
    [Parameter(Position = 1, ValueFromRemainingArguments = $true)]
    [string[]]$Targets = @()
)

Set-StrictMode -Version 3.0
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$Root = $PSScriptRoot
$Revision = (Get-Content -Raw (Join-Path $Root 'REVISION')).Trim()
$MinionRelease = if ($env:MINION_RELEASE) { $env:MINION_RELEASE } else { (Get-Content -Raw (Join-Path $Root 'RELEASE')).Trim() }
$Work = [IO.Path]::GetFullPath($(if ($env:HERMES_SDK_WORK) { $env:HERMES_SDK_WORK } else { Join-Path $HOME 'hermes-sdk-work' }))
$Out = [IO.Path]::GetFullPath($(if ($env:HERMES_SDK_OUT) { $env:HERMES_SDK_OUT } else { Join-Path $Root 'out' }))
$Jobs = if ($env:JOBS) { $env:JOBS } else { [Environment]::ProcessorCount }
$Hermes = Join-Path $Work 'hermes'
$Patches = @(Get-ChildItem -Path (Join-Path $Root 'patches') -Filter '*.patch' | Sort-Object Name)
$AllTargets = @('windows-x64', 'windows-arm64')
# The oldest Windows Minion supports (10 2004). Hermes uses the system ICU from 10.0.15063 on.
$WindowsVersion = '10.0.19041.0'
$CompilerPackage = Get-Content -Raw (Join-Path $Root 'test\package.json') | ConvertFrom-Json
$CompilerVersion = $CompilerPackage.devDependencies.'hermes-compiler'

$HostCpu = switch ($(if ($env:PROCESSOR_ARCHITEW6432) { $env:PROCESSOR_ARCHITEW6432 } else { $env:PROCESSOR_ARCHITECTURE })) {
    'AMD64' { 'x64' }
    'ARM64' { 'arm64' }
    default { throw "Unsupported host CPU: $_" }
}

function Write-Step([string]$Message) {
    Write-Host ''
    Write-Host ('[{0}] {1}' -f (Get-Date -Format 'HH:mm:ss'), $Message)
}

# Runs a native tool, streaming its output, and fails on a non-zero exit code. Windows
# PowerShell turns native stderr into error records, which must not stop the script.
function Invoke-Tool {
    param([Parameter(Mandatory = $true)][string]$FilePath, [string[]]$ArgumentList = @())

    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        & $FilePath @ArgumentList 2>&1 | ForEach-Object { Write-Host "$_" }
        $code = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $previous
    }

    if ($code -ne 0) { throw "$(Split-Path -Leaf $FilePath) exited with code $code" }
}

# Runs a native tool and returns its output lines.
function Get-ToolOutput {
    param([Parameter(Mandatory = $true)][string]$FilePath, [string[]]$ArgumentList = @())

    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $lines = @(& $FilePath @ArgumentList 2>&1 | ForEach-Object { "$_" })
        $code = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $previous
    }

    if ($code -ne 0) {
        $lines | ForEach-Object { Write-Host $_ }
        throw "$(Split-Path -Leaf $FilePath) exited with code $code"
    }

    return $lines
}

function ConvertTo-CMakePath([string]$Path) {
    return $Path.Replace('\', '/')
}

function Get-TargetInfo([string]$Target) {
    switch ($Target) {
        'windows-x64' {
            return @{ Name = $Target; Cpu = 'x64'; Processor = 'AMD64'; Triple = 'x86_64-pc-windows-msvc'; Component = 'Microsoft.VisualStudio.Component.VC.Tools.x86.x64' }
        }
        'windows-arm64' {
            return @{ Name = $Target; Cpu = 'arm64'; Processor = 'ARM64'; Triple = 'aarch64-pc-windows-msvc'; Component = 'Microsoft.VisualStudio.Component.VC.Tools.ARM64' }
        }
        default { throw "Unsupported SDK target: $Target (expected $($AllTargets -join ' or '))" }
    }
}

# vcvarsall.bat's <host>_<target> argument.
function Get-VcvarsArgument([string]$Cpu) {
    if ($Cpu -eq $HostCpu) { return $Cpu }

    return "${HostCpu}_$Cpu"
}

function Find-VisualStudio([string[]]$Components) {
    $installer = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer'
    $vswhere = Join-Path $installer 'vswhere.exe'

    if (-not (Test-Path $vswhere)) {
        throw 'vswhere.exe not found. Install Visual Studio 2022 or later (Build Tools work) with the C++ desktop workload.'
    }

    $requires = @(foreach ($component in $Components) { '-requires'; $component })
    $found = @(Get-ToolOutput $vswhere (@('-latest', '-products', '*') + $requires + @('-property', 'installationPath')))

    if ($found.Count -gt 0 -and $found[0]) { return $found[0].Trim() }

    $any = @(Get-ToolOutput $vswhere @('-latest', '-products', '*', '-property', 'installationPath'))
    $message = "No Visual Studio installation has all of: $($Components -join ', ')."

    if ($any.Count -gt 0 -and $any[0]) {
        $add = ($Components | ForEach-Object { "--add $_" }) -join ' '
        $message += "`nAdd them to $($any[0].Trim()) with (elevated):`n  & `"$installer\setup.exe`" modify --installPath `"$($any[0].Trim())`" $add --passive --norestart"
    }

    throw $message
}

# The environment vcvarsall.bat sets up for building $Cpu code on this host.
function Get-MsvcEnvironment([string]$VisualStudio, [string]$Cpu) {
    $vcvars = Join-Path $VisualStudio 'VC\Auxiliary\Build\vcvarsall.bat'
    $script = Join-Path $Work 'vcvars.cmd'
    $marker = '::hermes-sdk-environment::'

    New-Item -ItemType Directory -Force -Path $Work | Out-Null
    Set-Content -Path $script -Encoding ASCII -Value @(
        '@echo off',
        'set VSCMD_SKIP_SENDTELEMETRY=1',
        "call `"$vcvars`" %* || exit /b 1",
        "echo $marker",
        'set'
    )

    $lines = @(Get-ToolOutput 'cmd.exe' @('/d', '/c', $script, (Get-VcvarsArgument $Cpu)))
    $start = [Array]::IndexOf($lines, $marker)

    if ($start -lt 0) {
        $lines | ForEach-Object { Write-Host $_ }
        throw "vcvarsall.bat $(Get-VcvarsArgument $Cpu) did not set up an environment"
    }

    $environment = @{}

    foreach ($line in $lines[($start + 1)..($lines.Count - 1)]) {
        $separator = $line.IndexOf('=')
        if ($separator -gt 0) { $environment[$line.Substring(0, $separator)] = $line.Substring($separator + 1) }
    }

    return $environment
}

# Runs $Body with the process environment replaced by $Environment, then restores it. $Body
# sees the caller's variables through PowerShell's dynamic scoping, so the locals here use
# names no caller uses.
function Invoke-WithEnvironment([hashtable]$Environment, [scriptblock]$Body) {
    $__saved = @{}
    Get-ChildItem Env: | ForEach-Object { $__saved[$_.Name] = $_.Value }

    try {
        foreach ($__variable in @($__saved.Keys)) {
            if (-not $Environment.ContainsKey($__variable)) { [Environment]::SetEnvironmentVariable($__variable, $null) }
        }
        foreach ($__variable in @($Environment.Keys)) { [Environment]::SetEnvironmentVariable($__variable, $Environment[$__variable]) }

        & $Body
    } finally {
        Get-ChildItem Env: | ForEach-Object {
            if (-not $__saved.ContainsKey($_.Name)) { [Environment]::SetEnvironmentVariable($_.Name, $null) }
        }
        foreach ($__variable in @($__saved.Keys)) { [Environment]::SetEnvironmentVariable($__variable, $__saved[$__variable]) }
    }
}

function Find-Command([string]$Name, [string]$Hint) {
    $command = Get-Command $Name -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1

    if (-not $command) { throw "$Name not found on PATH. $Hint" }

    return $command.Source
}

function Sync-Hermes {
    New-Item -ItemType Directory -Force -Path $Hermes | Out-Null
    Push-Location $Hermes

    try {
        if (-not (Test-Path '.git')) {
            Invoke-Tool git @('init', '-q')
            Invoke-Tool git @('remote', 'add', 'origin', 'https://github.com/facebook/hermes.git')
        }

        $head = $null
        try { $head = @(Get-ToolOutput git @('rev-parse', '-q', '--verify', 'HEAD^{commit}'))[0].Trim() } catch { }

        if ($head -ne $Revision) {
            Write-Step "Fetching facebook/hermes@$Revision"
            Invoke-Tool git @('-c', 'core.longpaths=true', 'fetch', '--depth', '1', 'origin', $Revision)
        }

        # Restores pristine sources, so build always starts from the pinned revision and patches.
        Invoke-Tool git @('-c', 'core.longpaths=true', 'checkout', '-q', '--force', $Revision)
        Invoke-Tool git @('clean', '-q', '-fdx')

        foreach ($patch in $Patches) {
            Write-Step "Applying $($patch.Name)"
            Invoke-Tool git @('apply', $patch.FullName)
        }
    } finally {
        Pop-Location
    }
}

function Assert-Synced {
    if (-not (Test-Path (Join-Path $Hermes 'CMakeLists.txt'))) {
        throw "No Hermes checkout at $Hermes; run .\build.ps1 sync first."
    }

    $head = @(Get-ToolOutput git @('-C', $Hermes, 'rev-parse', 'HEAD'))[0].Trim()

    if ($head -ne $Revision) { throw "$Hermes is at $head, not $Revision; run .\build.ps1 sync." }

    foreach ($patch in $Patches) {
        Push-Location $Hermes
        try { Invoke-Tool git @('apply', '--reverse', '--check', $patch.FullName) }
        catch { throw "$Hermes does not have $($patch.Name); run .\build.ps1 sync." }
        finally { Pop-Location }
    }
}

function Get-BytecodeVersion {
    $header = Get-Content -Raw (Join-Path $Hermes 'include\hermes\BCGen\HBC\BytecodeVersion.h')

    if ($header -notmatch 'BYTECODE_VERSION\s*=\s*(\d+)') { throw 'Could not read the Hermes bytecode version.' }

    return [int]$Matches[1]
}

function Get-LlvmBin([string]$VisualStudio) {
    $directory = Join-Path $VisualStudio "VC\Tools\Llvm\$(if ($HostCpu -eq 'arm64') { 'ARM64' } else { 'x64' })\bin"

    if (-not (Test-Path (Join-Path $directory 'clang-cl.exe'))) {
        throw "clang-cl.exe not found in $directory (component Microsoft.VisualStudio.Component.VC.Llvm.Clang)."
    }

    return $directory
}

# Configures and builds $BuildTargets for one SDK target. Returns the build directory.
function Build-Hermes([hashtable]$Info, [string[]]$BuildTargets) {
    $buildDir = Join-Path $Work "build\$($Info.Name)"
    $profile = $env:HERMES_PGO
    if ($profile) {
        if ($HostCpu -ne 'x64' -or $Info.Cpu -ne 'x64') { throw 'HERMES_PGO requires a native windows-x64 build.' }
        if ($profile -eq 'generate') {
            $buildDir += '-train'
        } else {
            $profile = (Resolve-Path -LiteralPath $profile -ErrorAction Stop).Path
            $digest = (Get-FileHash -Algorithm SHA256 -LiteralPath $profile).Hash
            $buildDir += "-pgo-$($digest.Substring(0, 12))"
        }
    }
    $components = @('Microsoft.VisualStudio.Component.VC.Llvm.Clang', $Info.Component)
    $hostTools = $null

    if ($Info.Cpu -ne $HostCpu) {
        # Hermes compiles its internal JavaScript with hermesc while building the VM, so a
        # cross build imports hermesc from a build for the host.
        $hostInfo = Get-TargetInfo "windows-$HostCpu"
        $hostDir = Build-Hermes $hostInfo @('hermesc')
        $hostTools = Join-Path $hostDir 'ImportHostCompilers.cmake'
        $components += $hostInfo.Component
    }

    $visualStudio = Find-VisualStudio $components
    $llvm = Get-LlvmBin $visualStudio
    $environment = Get-MsvcEnvironment $visualStudio $Info.Cpu

    Invoke-WithEnvironment $environment {
        $cmake = Find-Command 'cmake' 'Install the "C++ CMake tools for Windows" component or CMake 3.21+.'
        $ninja = Find-Command 'ninja' 'Install the "C++ CMake tools for Windows" component or Ninja.'
        $clangCl = Join-Path $llvm 'clang-cl.exe'
        # MSVC's link.exe, not lld-link: Hermes passes /WHOLEARCHIVE:hermesvm_a, a target name
        # that link.exe matches against the libraries on its command line and lld-link opens as
        # a file.
        $msvcBin = Join-Path $env:VCToolsInstallDir "bin\Host$HostCpu\$($Info.Cpu)"

        Write-Step "Configuring $($Info.Name) ($(Get-VcvarsArgument $Info.Cpu), MSVC $env:VCToolsVersion, SDK $($env:WindowsSDKVersion.TrimEnd('\')))"

        $arguments = @(
            '-S', (ConvertTo-CMakePath $Hermes),
            '-B', (ConvertTo-CMakePath $buildDir),
            '-G', 'Ninja',
            "-DCMAKE_MAKE_PROGRAM=$(ConvertTo-CMakePath $ninja)",
            '--log-level=WARNING',
            '-Wno-dev',
            '-DCMAKE_BUILD_TYPE=Release',
            # Hermes treats clang-cl as a GCC-compatible compiler. It adds -Werror=undef, but llvh
            # tests __GNUC__ with #if. It also removes /EHsc and passes -fexceptions, which
            # clang-cl ignores, so code that throws (JSI, the Hermes API) needs /EHsc here. The
            # release flags come after both on the command line.
            '-DCMAKE_C_FLAGS_RELEASE=/O2 /Ob2 /DNDEBUG -Wno-undef',
            '-DCMAKE_CXX_FLAGS_RELEASE=/O2 /Ob2 /DNDEBUG /EHsc -Wno-undef',
            '-DCMAKE_SYSTEM_NAME=Windows',
            "-DCMAKE_SYSTEM_VERSION=$WindowsVersion",
            "-DCMAKE_SYSTEM_PROCESSOR=$($Info.Processor)",
            "-DCMAKE_C_COMPILER=$(ConvertTo-CMakePath $clangCl)",
            "-DCMAKE_CXX_COMPILER=$(ConvertTo-CMakePath $clangCl)",
            "-DCMAKE_C_COMPILER_TARGET=$($Info.Triple)",
            "-DCMAKE_CXX_COMPILER_TARGET=$($Info.Triple)",
            "-DCMAKE_LINKER=$(ConvertTo-CMakePath (Join-Path $msvcBin 'link.exe'))",
            "-DCMAKE_AR=$(ConvertTo-CMakePath (Join-Path $msvcBin 'lib.exe'))",
            '-DCMAKE_MSVC_RUNTIME_LIBRARY=MultiThreadedDLL',
            # Hermes' bundled dependencies predate CMake 4's minimum policy version.
            '-DCMAKE_POLICY_VERSION_MINIMUM=3.5',
            # Always the ICU of Windows (icu.dll), never an ICU found on the build machine.
            '-DCMAKE_DISABLE_FIND_PACKAGE_ICU=ON',
            '-DHERMES_ENABLE_WIN10_ICU_FALLBACK=ON',
            '-DHERMES_ENABLE_INTL=ON',
            # Compiles eval and new Function on a thread, not on an 8 MB stack that every
            # runtime commits when it starts.
            '-DHERMES_ALLOW_BOOST_CONTEXT=0',
            '-DHERMES_ENABLE_DEBUGGER=OFF',
            '-DHERMES_ENABLE_TEST_SUITE=OFF',
            '-DHERMES_BUILD_SHARED_JSI=OFF',
            '-DHERMES_MSVC_MP=OFF'
        )

        # Use compact values on x64 without reserving a contiguous 4 GiB heap.
        if ($Info.Cpu -eq 'x64') {
            $arguments += @(
                '-DHERMESVM_HEAP_HV_MODE=HEAP_HV_PREFER32',
                '-DHERMESVM_LOG_HEAP_SEGMENT_SIZE=21',
                '-DHERMESVM_ALLOW_CONTIGUOUS_HEAP=OFF'
            )
        }
        if ($hostTools) { $arguments += "-DIMPORT_HOST_COMPILERS=$(ConvertTo-CMakePath $hostTools)" }

        $compiler = 'MSVC link.exe'
        if ($profile) {
            $arguments += @(
                "-DCMAKE_LINKER=$(ConvertTo-CMakePath (Join-Path $llvm 'lld-link.exe'))",
                "-DCMAKE_AR=$(ConvertTo-CMakePath (Join-Path $llvm 'llvm-lib.exe'))",
                "-DCMAKE_PROJECT_INCLUDE=$(ConvertTo-CMakePath (Join-Path $Root 'profile.cmake'))"
            )
            if ($profile -eq 'generate') {
                $flags = '/clang:-fprofile-generate'
                $resource = @(Get-ToolOutput $clangCl @('/clang:-print-resource-dir'))[0].Trim()
                $lib = ConvertTo-CMakePath (Join-Path $resource 'lib/windows/clang_rt.profile-x86_64.lib')
                $arguments += "-DCMAKE_SHARED_LINKER_FLAGS=/machine:x64 /include:__llvm_profile_runtime /EXPORT:__llvm_profile_write_file `"$lib`""
                $arguments += "-DCMAKE_EXE_LINKER_FLAGS=/machine:x64 `"$lib`""
            } else {
                $flags = "/clang:-flto=thin `"/clang:-fprofile-use=$(ConvertTo-CMakePath $profile)`""
                $compiler = "lld-link, ThinLTO and PGO (profile SHA-256 $digest)"
            }
            # Use portable static function names in training and optimized builds.
            $flags += " /clang:-mllvm /clang:-static-func-strip-dirname-prefix=999"
            $arguments += "-DCMAKE_C_FLAGS_RELEASE=/O2 /Ob2 /DNDEBUG -Wno-undef $flags"
            $arguments += "-DCMAKE_CXX_FLAGS_RELEASE=/O2 /Ob2 /DNDEBUG /EHsc -Wno-undef $flags"
        }
        Invoke-Tool $cmake $arguments

        Write-Step "Building $($BuildTargets -join ', ') for $($Info.Name)"
        Invoke-Tool $ninja (@('-C', $buildDir, '-j', "$Jobs") + $BuildTargets)

        if ($BuildTargets -contains 'hermesvm') {
            $script:Toolchain = @{
                Linker = $compiler
                Clang = @(Get-ToolOutput $clangCl @('--version'))[0].Trim()
                Msvc = $env:VCToolsVersion
                Sdk = $env:WindowsSDKVersion.TrimEnd('\')
            }
            Test-Exports $Info (Join-Path $buildDir 'lib\hermesvm.dll')
        }
    }

    return $buildDir
}

# Fails unless the DLL exports the entry points a JSI host calls.
function Test-Exports([hashtable]$Info, [string]$Dll) {
    $dumpbin = Find-Command 'dumpbin' 'dumpbin.exe comes with the MSVC build tools.'
    $exports = @(Get-ToolOutput $dumpbin @('/nologo', '/exports', $Dll))
    $required = @('makeHermesRuntime', 'makeHermesRootAPI', 'makeThreadSafeHermesRuntime', 'hardenedHermesRuntimeConfig')

    foreach ($name in $required) {
        $line = $exports | Where-Object { $_ -match "\?$name@hermes@facebook@@" } | Select-Object -First 1

        if (-not $line) { throw "$Dll does not export facebook::hermes::$name" }
    }

    $count = @($exports | Where-Object { $_ -match '^\s+\d+\s+[0-9A-F]+\s+[0-9A-F]{8}\s' }).Count
    Write-Step "$($Info.Name): hermesvm.dll exports $count symbols, including $($required -join ', ')"
}

function Write-ThirdPartyLicenses([string]$Path) {
    $external = Join-Path $Hermes 'external'
    $dtoa = (Get-Content (Join-Path $external 'dtoa\dtoa.c') -TotalCount 18) -join "`n"
    $sections = @(
        @{ Title = 'LLVM support library (external/llvh)'; Text = Get-Content -Raw (Join-Path $external 'llvh\LICENSE.txt') },
        @{ Title = 'Boost (external/boost), also the license chosen for dragonbox (external/dragonbox) and fast_float (external/fast_float)'; Text = Get-Content -Raw (Join-Path $external 'boost\boost_1_86_0\LICENSE_1_0.txt') },
        @{ Title = 'dtoa (external/dtoa)'; Text = $dtoa },
        @{ Title = 'zip (external/zip)'; Text = Get-Content -Raw (Join-Path $external 'zip\UNLICENSE') }
    )
    $text = "Third-party code linked into hermesvm.dll, from facebook/hermes@$Revision.`n"

    foreach ($section in $sections) {
        $text += "`n" + ('=' * 78) + "`n$($section.Title)`n" + ('=' * 78) + "`n`n" + $section.Text.Replace("`r`n", "`n").TrimEnd() + "`n"
    }

    [IO.File]::WriteAllText($Path, $text)
}

function Write-MinionReadme([hashtable]$Info, [string]$Path) {
    $bytecode = Get-BytecodeVersion
    $text = @"
# Minion Hermes SDK

Hermes ``hermesvm.dll`` built from facebook/hermes@$Revision for $($Info.Name),
with the JSI and Hermes headers a host needs to create a runtime. It is a modified Hermes:
the patches are in https://github.com/minion-js/hermes-sdk/tree/main/patches.

Release: $CompilerVersion-minion.$MinionRelease

## Bytecode

The runtime executes Hermes bytecode version $bytecode. Compile bundles with
``hermes-compiler@$CompilerVersion`` (the same revision as
``com.facebook.hermes:hermes-android:$CompilerVersion``) or a hermesc from the same revision.

## Build

- CMake Release with clang-cl and $($script:Toolchain.Linker), against the DLL C runtime (``/MD``).
- $($script:Toolchain.Clang); MSVC $($script:Toolchain.Msvc); Windows SDK $($script:Toolchain.Sdk).
- ``Intl`` uses the ICU of Windows (``icu.dll``); runs on Windows 10 2004 and later.
- The debugger (CDP, heap snapshots) is disabled.

## Use

- Add ``include/`` to the include path and compile ``include/jsi/jsi.cpp`` into the host.
- Define ``HERMES_EXPORT=__declspec(dllimport)`` (the header defaults to ``dllexport``).
- Link ``lib/hermesvm.lib`` and ship ``bin/hermesvm.dll`` next to the executable.
- Build the host with ``/MD`` in every configuration and without iterator debugging:
  ``std`` types cross the DLL boundary (for example ``hermes::vm::RuntimeConfig``).
- The DLL needs the Visual C++ 2015-2026 runtime at least as new as MSVC $($script:Toolchain.Msvc).

``LICENSE`` is the Hermes license (MIT). ``THIRD_PARTY_LICENSES`` covers the bundled
third-party code.
"@

    [IO.File]::WriteAllText($Path, $text.Replace("`r`n", "`n") + "`n")
}

# Writes a zip with forward-slash entry names in a stable order.
function New-ZipArchive([string]$Source, [string]$Destination) {
    Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem

    if (Test-Path $Destination) { Remove-Item -Force $Destination }

    $base = (Resolve-Path $Source).Path.TrimEnd('\') + '\'
    $zip = [IO.Compression.ZipFile]::Open($Destination, [IO.Compression.ZipArchiveMode]::Create)

    try {
        $files = Get-ChildItem -Path $Source -Recurse -File | ForEach-Object { $_.FullName } | Sort-Object

        foreach ($file in $files) {
            $name = $file.Substring($base.Length).Replace('\', '/')
            [void][IO.Compression.ZipFileExtensions]::CreateEntryFromFile($zip, $file, $name, [IO.Compression.CompressionLevel]::Optimal)
        }
    } finally {
        $zip.Dispose()
    }
}

function New-Package([hashtable]$Info, [string]$BuildDir) {
    $stage = Join-Path $Work "package\$($Info.Name)"
    $archive = Join-Path $Out "hermes-sdk-$($Info.Name).zip"

    if (Test-Path $stage) { Remove-Item -Recurse -Force $stage }

    foreach ($directory in @('bin', 'lib', 'include\jsi', 'include\hermes\Public')) {
        New-Item -ItemType Directory -Force -Path (Join-Path $stage $directory) | Out-Null
    }

    Copy-Item (Join-Path $BuildDir 'lib\hermesvm.dll') (Join-Path $stage 'bin')
    Copy-Item (Join-Path $BuildDir 'lib\hermesvm.lib') (Join-Path $stage 'lib')
    # The header set Hermes' CMake install rules publish, plus hermes.h and jsi.cpp.
    Copy-Item (Join-Path $Hermes 'API\jsi\jsi\*.h') (Join-Path $stage 'include\jsi')
    Copy-Item (Join-Path $Hermes 'API\jsi\jsi\jsi.cpp') (Join-Path $stage 'include\jsi')
    Copy-Item (Join-Path $Hermes 'API\hermes\hermes.h') (Join-Path $stage 'include\hermes')
    Copy-Item (Join-Path $Hermes 'public\hermes\Public\*.h') (Join-Path $stage 'include\hermes\Public')
    Copy-Item (Join-Path $Hermes 'LICENSE') (Join-Path $stage 'LICENSE')
    Write-ThirdPartyLicenses (Join-Path $stage 'THIRD_PARTY_LICENSES')
    Write-MinionReadme $Info (Join-Path $stage 'MINION.md')

    New-Item -ItemType Directory -Force -Path $Out | Out-Null
    New-ZipArchive $stage $archive
    Write-Step "Packaged $archive"
}

function Write-Checksums {
    $archives = @(Get-ChildItem -Path $Out -Filter 'hermes-sdk-*.zip' | Sort-Object Name)
    $text = ($archives | ForEach-Object { "$((Get-FileHash -Algorithm SHA256 $_.FullName).Hash.ToLowerInvariant())  $($_.Name)" }) -join "`n"

    [IO.File]::WriteAllText((Join-Path $Out 'SHA256SUMS'), $text + "`n")
    Write-Step "Checksums ($(Join-Path $Out 'SHA256SUMS'))"
    Write-Host $text
}

function Invoke-Build([string[]]$Names) {
    Assert-Synced

    foreach ($name in $Names) {
        $info = Get-TargetInfo $name
        $buildDir = Build-Hermes $info @('hermesvm')
        if ($env:HERMES_PGO -eq 'generate') {
            Write-Step "Training DLL only (not packaged): $buildDir/lib/hermesvm.dll"
            return
        }
        New-Package $info $buildDir
    }

    Write-Checksums
}

# Builds test/ against a packaged SDK and runs it on source and on bytecode from the
# pinned hermes-compiler.
function Invoke-Test([string[]]$Names) {
    $testRoot = Join-Path $Root 'test'
    $npm = Find-Command 'npm.cmd' 'Install Node.js to fetch hermes-compiler.'

    Write-Step "Installing hermes-compiler@$CompilerVersion"
    Push-Location $testRoot
    try { Invoke-Tool $npm @('ci', '--no-audit', '--no-fund') } finally { Pop-Location }

    $hermesc = Join-Path $testRoot 'node_modules\hermes-compiler\hermesc\win64-bin\hermesc.exe'
    $work = Join-Path $Work 'test'
    $bytecode = Join-Path $work 'smoke.hbc'

    New-Item -ItemType Directory -Force -Path $work | Out-Null
    # The flags Minion's bundler passes (scripts/bundler/hermes.mjs).
    Invoke-Tool $hermesc @('-O', '-w', '-emit-binary', '-emit-async-break-check', '-Xes6-block-scoping', '-g1', '-out', $bytecode, (Join-Path $testRoot 'smoke.js'))

    foreach ($name in $Names) {
        $info = Get-TargetInfo $name

        if ($info.Cpu -ne $HostCpu -and -not ($HostCpu -eq 'arm64' -and $info.Cpu -eq 'x64')) {
            Write-Step "Skipping the $name smoke test: this $HostCpu host cannot run it"
            continue
        }

        $archive = Join-Path $Out "hermes-sdk-$name.zip"
        $sdk = Join-Path $work "$name\sdk"
        $buildDir = Join-Path $work "$name\build"

        if (-not (Test-Path $archive)) { throw "$archive not found; run .\build.ps1 build $name first." }
        if (Test-Path (Join-Path $work $name)) { Remove-Item -Recurse -Force (Join-Path $work $name) }

        Expand-Archive -Path $archive -DestinationPath $sdk

        $visualStudio = Find-VisualStudio @($info.Component)
        $environment = Get-MsvcEnvironment $visualStudio $info.Cpu

        Invoke-WithEnvironment $environment {
            $cmake = Find-Command 'cmake' 'Install the "C++ CMake tools for Windows" component or CMake 3.21+.'
            $ninja = Find-Command 'ninja' 'Install the "C++ CMake tools for Windows" component or Ninja.'

            Write-Step "Building the $name smoke test with MSVC $env:VCToolsVersion"
            Invoke-Tool $cmake @(
                '-S', (ConvertTo-CMakePath $testRoot),
                '-B', (ConvertTo-CMakePath $buildDir),
                '-G', 'Ninja',
                "-DCMAKE_MAKE_PROGRAM=$(ConvertTo-CMakePath $ninja)",
                '-DCMAKE_BUILD_TYPE=Release',
                # MSVC, not the clang-cl that built the DLL: the SDK must work with either.
                '-DCMAKE_CXX_COMPILER=cl',
                "-DHERMES_SDK=$(ConvertTo-CMakePath $sdk)"
            )
            Invoke-Tool $ninja @('-C', $buildDir)

            Write-Step "Running the $name smoke test"
            # A zone of the C library that no computer has, so Date and ICU differ on each of them.
            $env:TZ = 'XXX-11:30'
            Invoke-Tool (Join-Path $buildDir 'hermes_smoke.exe') @((Join-Path $testRoot 'smoke.js'), $bytecode)
            Remove-Item Env:TZ
        }
    }
}

if ($Targets.Count -eq 0) { $Targets = $AllTargets }

foreach ($target in $Targets) { [void](Get-TargetInfo $target) }

if ($env:HERMES_PGO -and ($Targets.Count -ne 1 -or $Targets[0] -ne 'windows-x64')) {
    throw 'Select only windows-x64 when using HERMES_PGO.'
}
if ($env:HERMES_PGO -eq 'generate' -and $Command -ne 'build') {
    throw 'Use build windows-x64 to generate a training DLL.'
}

switch ($Command) {
    'sync' { Sync-Hermes }
    'build' { Invoke-Build $Targets }
    'test' { Invoke-Test $Targets }
    'all' {
        Sync-Hermes
        Invoke-Build $Targets
        Invoke-Test $Targets
    }
    default {
        Get-Content (Join-Path $Root 'build.ps1') -TotalCount 18 | Select-Object -Skip 1 | ForEach-Object { Write-Host $_ }
        exit 1
    }
}
