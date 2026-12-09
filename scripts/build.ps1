# Compile the native host from desktop.cs using the C# compiler that ships
# with .NET Framework. No SDK, no NuGet, no network.
#
#   powershell -ExecutionPolicy Bypass -File scripts/build.ps1
#
# Prints the absolute path of the compiled executable.

param(
    [string]$OutputDir = (Join-Path $env:LOCALAPPDATA 'dsh-screen-control\bin')
)

$ErrorActionPreference = 'Stop'

$source = Join-Path $PSScriptRoot 'desktop.cs'
if (-not (Test-Path -LiteralPath $source)) { throw "source not found: $source" }

$csc = Join-Path $env:SystemRoot 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
if (-not (Test-Path -LiteralPath $csc)) {
    $csc = Join-Path $env:SystemRoot 'Microsoft.NET\Framework\v4.0.30319\csc.exe'
}
if (-not (Test-Path -LiteralPath $csc)) {
    throw 'csc.exe was not found; .NET Framework 4.x is required to build the host'
}

if (-not (Test-Path -LiteralPath $OutputDir)) {
    [void][System.IO.Directory]::CreateDirectory($OutputDir)
}
$output = Join-Path $OutputDir 'dsh-screen-control.exe'

$arguments = @(
    '/nologo', '/target:exe', '/optimize+', '/platform:anycpu',
    "/out:$output",
    '/r:System.dll', '/r:System.Core.dll', '/r:System.Drawing.dll',
    '/r:System.Web.Extensions.dll', '/r:System.Windows.Forms.dll',
    $source
)

& $csc $arguments
if ($LASTEXITCODE -ne 0) { throw "csc failed with exit code $LASTEXITCODE" }
if (-not (Test-Path -LiteralPath $output)) { throw "compiler produced no output at $output" }

Write-Output $output
