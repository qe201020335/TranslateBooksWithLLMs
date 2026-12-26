#!/usr/bin/env pwsh
#Requires -Version 7.0

<#
.SYNOPSIS
    Runs translate.py on every matching file in a folder, including subfolders.

.DESCRIPTION
    Put this script next to translate.py. Languages, model and endpoint come from
    the .env file there. The folder structure is recreated in the output folder,
    and files that are already translated are skipped.

.EXAMPLE
    ./translate-folder.ps1 -InputFolder ./novels -OutputFolder ./translated -Extension epub

.EXAMPLE
    ./translate-folder.ps1 -InputFolder ./novels -OutputFolder ./translated -Extension epub, txt
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidateScript({ Test-Path -LiteralPath $_ -PathType Container }, ErrorMessage = "Input folder not found: {0}")]
    [string] $InputFolder,

    [Parameter(Mandatory)]
    [string] $OutputFolder,

    # With or without the dot: epub, .epub and *.epub all work.
    [Parameter(Mandatory)]
    [string[]] $Extension
)

# chapter1.epub -> chapter1_translated.epub
$Suffix = '_translated'

$ErrorActionPreference = 'Stop'
# Exit codes are checked below, so one failed file doesn't stop the batch.
$PSNativeCommandUseErrorActionPreference = $false

# File names can have 255 UTF-8 bytes on Linux, or 255 characters on Windows.
function Get-NameLength([string] $Name) {
    if ($IsWindows) { $Name.Length } else { [Text.Encoding]::UTF8.GetByteCount($Name) }
}

# Returns the name unchanged if it fits with the suffix. Otherwise shortens it and
# adds a hash of the full name, so similar titles stay different on every run.
function Get-OutputBaseName([string] $BaseName, [string] $FileExtension) {
    $room = 255 - (Get-NameLength "$Suffix.partial$FileExtension")
    if ((Get-NameLength $BaseName) -le $room) {
        return $BaseName
    }

    $stream = [IO.MemoryStream]::new([Text.Encoding]::UTF8.GetBytes($BaseName))
    $hash = (Get-FileHash -InputStream $stream -Algorithm SHA256).Hash.Substring(0, 8)
    $room -= $hash.Length + 1
    $short = ''
    foreach ($rune in $BaseName.EnumerateRunes()) {
        $character = $rune.ToString()
        $room -= Get-NameLength $character
        if ($room -lt 0) { break }
        $short += $character
    }
    return "${short}~${hash}"
}

if (-not (Test-Path -LiteralPath (Join-Path $PSScriptRoot 'translate.py'))) {
    throw "translate.py not found in $PSScriptRoot. Put this script in the repo folder."
}

# Make both paths absolute, because translate.py runs from the repo folder.
$inputRoot = (Resolve-Path -LiteralPath $InputFolder).ProviderPath
$outputRoot = $PSCmdlet.GetUnresolvedProviderPathFromPSPath($OutputFolder)

# Splitting on commas also supports: pwsh -File translate-folder.ps1 ... -Extension epub,txt
$extensions = @(
    $Extension -split ',' |
        ForEach-Object { $_.Trim().TrimStart('*').TrimStart('.') } |
        Where-Object { $_ } |
        ForEach-Object { ".$_" }
)
if (-not $extensions) {
    throw 'Give at least one file extension, such as epub.'
}

# If the output folder is inside the input folder, don't translate the results again.
$separator = [IO.Path]::DirectorySeparatorChar
$outputPrefix = $outputRoot.TrimEnd($separator) + $separator
$inputPrefix = $inputRoot.TrimEnd($separator) + $separator
$outputIsNested = $outputPrefix -ne $inputPrefix -and
    $outputPrefix.StartsWith($inputPrefix, [StringComparison]::OrdinalIgnoreCase)

$files = @(
    Get-ChildItem -LiteralPath $inputRoot -Recurse -File |
        Where-Object { $_.Extension -in $extensions } |
        Where-Object { -not $_.BaseName.EndsWith($Suffix) -and -not $_.BaseName.EndsWith("$Suffix.partial") } |
        Where-Object { -not ($outputIsNested -and $_.FullName.StartsWith($outputPrefix, [StringComparison]::OrdinalIgnoreCase)) } |
        Sort-Object FullName
)
if (-not $files) {
    Write-Warning "No $($extensions -join ', ') files found in $inputRoot"
    exit 0
}

$translated = 0
$skipped = 0
$failed = [Collections.Generic.List[string]]::new()

Push-Location -LiteralPath $PSScriptRoot
try {
    for ($i = 0; $i -lt $files.Count; $i++) {
        $file = $files[$i]
        $relativePath = [IO.Path]::GetRelativePath($inputRoot, $file.FullName)
        $targetFolder = [IO.Path]::GetDirectoryName([IO.Path]::Combine($outputRoot, $relativePath))
        $outputName = Get-OutputBaseName $file.BaseName $file.Extension
        $target = [IO.Path]::Combine($targetFolder, "$outputName$Suffix$($file.Extension)")
        # Only a finished file gets the final name, so an interrupted one is never skipped.
        $partial = [IO.Path]::Combine($targetFolder, "$outputName$Suffix.partial$($file.Extension)")
        $label = "[$($i + 1)/$($files.Count)] $relativePath"

        if (Test-Path -LiteralPath $target) {
            Write-Host "$label - already translated, skipped" -ForegroundColor DarkGray
            $skipped++
            continue
        }

        Write-Host $label -ForegroundColor Cyan
        [void] [IO.Directory]::CreateDirectory($targetFolder)
        if (Test-Path -LiteralPath $partial) {
            Remove-Item -LiteralPath $partial
        }

        uv run translate.py -i $file.FullName -o $partial --strict --auto-glossary --auto-style
        $exitCode = $LASTEXITCODE

        if ($exitCode -eq 0 -and (Test-Path -LiteralPath $partial)) {
            [IO.File]::Move($partial, $target)
            $translated++
        }
        else {
            Write-Warning "Failed (exit code $exitCode): $relativePath"
            $failed.Add($relativePath)
        }
    }
}
finally {
    Pop-Location
}

Write-Host "`nTranslated: $translated, skipped: $skipped, failed: $($failed.Count)"
if ($failed.Count) {
    $failed | ForEach-Object { Write-Host "  $_" -ForegroundColor Red }
    exit 1
}
