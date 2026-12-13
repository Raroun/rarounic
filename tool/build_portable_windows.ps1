# SPDX-License-Identifier: AGPL-3.0-or-later
# Builds a self-contained single-file portable Windows executable (Rarounic-Portable.exe)
# AND a portable ZIP archive (Rarounic-Windows-Portable.zip) from the Flutter Windows Release output.

param(
    [switch]$SkipFlutterBuild
)

$ErrorActionPreference = 'Stop'

$repoRoot = Split-Path -Parent $PSScriptRoot
$releaseDir = Join-Path $repoRoot 'build\windows\x64\runner\Release'
$distDir = Join-Path $repoRoot 'dist\windows'
$iconPath = Join-Path $repoRoot 'windows\runner\resources\app_icon.ico'

if (-not $SkipFlutterBuild) {
    Write-Host '==> Building Flutter Windows release...' -ForegroundColor Cyan
    Stop-Process -Name 'rarounic' -Force -ErrorAction SilentlyContinue
    Start-Sleep -Milliseconds 400
    $env:Path = "$env:LOCALAPPDATA\flutter\bin;$env:Path"
    Push-Location $repoRoot
    try {
        flutter build windows --release
        if ($LASTEXITCODE -ne 0) { throw "flutter build windows failed with exit code $LASTEXITCODE" }
    } finally {
        Pop-Location
    }
}

if (-not (Test-Path (Join-Path $releaseDir 'rarounic.exe'))) {
    throw "Release build not found at $releaseDir"
}

New-Item -ItemType Directory -Force -Path $distDir | Out-Null

# 1. Build portable ZIP (includes portable.txt marker so data stays in RarounicData\ next to exe)
$stageDir = Join-Path $env:TEMP ("rarounic_portable_stage_" + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Force -Path $stageDir | Out-Null

try {
    Copy-Item -Path (Join-Path $releaseDir '*') -Destination $stageDir -Recurse -Force
    Set-Content -Path (Join-Path $stageDir 'portable.txt') -Value 'Rarounic Portable Mode - alle Daten liegen im Ordner RarounicData.' -Encoding UTF8

    $portableZip = Join-Path $distDir 'Rarounic-Windows-Portable.zip'
    if (Test-Path $portableZip) { Remove-Item $portableZip -Force }

    Add-Type -AssemblyName System.IO.Compression.FileSystem
    [System.IO.Compression.ZipFile]::CreateFromDirectory(
        $stageDir,
        $portableZip,
        [System.IO.Compression.CompressionLevel]::Optimal,
        $false
    )

    $payloadHash = (Get-FileHash -Path $portableZip -Algorithm SHA256).Hash.Substring(0, 12).ToLowerInvariant()
    Write-Host "==> Created portable ZIP: $portableZip (hash=$payloadHash)" -ForegroundColor Green

    # 2. Compile single-file Win32 GUI launcher (Rarounic-Portable.exe) embedding the ZIP payload
    $launcherCs = Join-Path $stageDir 'RarounicPortableLauncher.cs'
    $csSource = @"
// SPDX-License-Identifier: AGPL-3.0-or-later
using System;
using System.Diagnostics;
using System.IO;
using System.IO.Compression;
using System.Reflection;
using System.Windows.Forms;

[assembly: AssemblyTitle("Rarounic Portable")]
[assembly: AssemblyProduct("Rarounic")]
[assembly: AssemblyDescription("Native Friendica Client (Portable Single-File Edition)")]
[assembly: AssemblyVersion("1.0.0.0")]
[assembly: AssemblyFileVersion("1.0.0.0")]

internal static class Program
{
    private const string PayloadHash = "$payloadHash";
    private const string ResourceName = "rarounic_payload.zip";

    [STAThread]
    private static void Main(string[] args)
    {
        try
        {
            string exePath = Assembly.GetExecutingAssembly().Location;
            string exeDir = Path.GetDirectoryName(exePath) ?? Environment.CurrentDirectory;

            // Runtime extraction cache (reused on every launch -> instant startup after 1st run)
            string cacheRoot = Path.Combine(
                Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
                "RarounicPortable"
            );
            string runtimeDir = Path.Combine(cacheRoot, PayloadHash);
            string targetExe = Path.Combine(runtimeDir, "rarounic.exe");
            string readyMarker = Path.Combine(runtimeDir, ".ready");

            if (!File.Exists(targetExe) || !File.Exists(readyMarker))
            {
                string tempDir = runtimeDir + "_tmp_" + Guid.NewGuid().ToString("N");
                Directory.CreateDirectory(tempDir);
                try
                {
                    using (Stream resStream = Assembly.GetExecutingAssembly().GetManifestResourceStream(ResourceName))
                    {
                        if (resStream == null)
                            throw new InvalidOperationException("Eingebettetes Rarounic-Archiv nicht gefunden.");

                        using (var archive = new ZipArchive(resStream, ZipArchiveMode.Read))
                        {
                            foreach (ZipArchiveEntry entry in archive.Entries)
                            {
                                string destPath = Path.GetFullPath(Path.Combine(tempDir, entry.FullName));
                                if (!destPath.StartsWith(Path.GetFullPath(tempDir), StringComparison.OrdinalIgnoreCase))
                                    continue;
                                if (string.IsNullOrEmpty(entry.Name))
                                {
                                    Directory.CreateDirectory(destPath);
                                }
                                else
                                {
                                    Directory.CreateDirectory(Path.GetDirectoryName(destPath));
                                    entry.ExtractToFile(destPath, true);
                                }
                            }
                        }
                    }

                    // Remove portable.txt inside cache runtime so RAROUNIC_DATA_DIR controls data location
                    string runtimeMarker = Path.Combine(tempDir, "portable.txt");
                    if (File.Exists(runtimeMarker)) File.Delete(runtimeMarker);
                    File.WriteAllText(Path.Combine(tempDir, ".ready"), PayloadHash);

                    if (Directory.Exists(runtimeDir))
                    {
                        try { Directory.Delete(runtimeDir, true); } catch { }
                    }
                    if (!Directory.Exists(runtimeDir))
                    {
                        Directory.Move(tempDir, runtimeDir);
                    }
                    else
                    {
                        try { Directory.Delete(tempDir, true); } catch { }
                    }

                    // Clean up stale older runtime versions best-effort
                    try
                    {
                        foreach (string dir in Directory.GetDirectories(cacheRoot))
                        {
                            string name = Path.GetFileName(dir);
                            if (!string.Equals(name, PayloadHash, StringComparison.OrdinalIgnoreCase))
                            {
                                try { Directory.Delete(dir, true); } catch { }
                            }
                        }
                    }
                    catch { }
                }
                catch
                {
                    try { if (Directory.Exists(tempDir)) Directory.Delete(tempDir, true); } catch { }
                    throw;
                }
            }

            // Use portable data folder next to Rarounic-Portable.exe whenever writable
            string portableDataDir = Path.Combine(exeDir, "RarounicData");
            bool usePortableDir = TryEnsureWritableDir(portableDataDir);

            var psi = new ProcessStartInfo
            {
                FileName = targetExe,
                WorkingDirectory = runtimeDir,
                UseShellExecute = false
            };
            if (args != null && args.Length > 0)
            {
                psi.Arguments = string.Join(" ", Array.ConvertAll(args, QuoteArg));
            }
            if (usePortableDir)
            {
                psi.EnvironmentVariables["RAROUNIC_DATA_DIR"] = portableDataDir;
            }

            Process.Start(psi);
        }
        catch (Exception ex)
        {
            MessageBox.Show(
                "Rarounic Portable konnte nicht gestartet werden:\n\n" + ex.Message,
                "Rarounic Portable",
                MessageBoxButtons.OK,
                MessageBoxIcon.Error
            );
        }
    }

    private static bool TryEnsureWritableDir(string dir)
    {
        try
        {
            Directory.CreateDirectory(dir);
            string probe = Path.Combine(dir, ".write_test_" + Guid.NewGuid().ToString("N"));
            File.WriteAllText(probe, "ok");
            File.Delete(probe);
            return true;
        }
        catch
        {
            return false;
        }
    }

    private static string QuoteArg(string a)
    {
        if (string.IsNullOrEmpty(a)) return "\"\"";
        return a.Contains(" ") || a.Contains("\"") ? "\"" + a.Replace("\"", "\\\"") + "\"" : a;
    }
}
"@
    Set-Content -Path $launcherCs -Value $csSource -Encoding UTF8

    $fwDir = 'C:\Windows\Microsoft.NET\Framework64\v4.0.30319'
    $csc = Join-Path $fwDir 'csc.exe'
    $portableExe = Join-Path $distDir 'Rarounic-Portable.exe'
    if (Test-Path $portableExe) { Remove-Item $portableExe -Force }

    Write-Host '==> Compiling single-file Rarounic-Portable.exe...' -ForegroundColor Cyan
    & $csc `
        /nologo `
        /target:winexe `
        /platform:x64 `
        /optimize+ `
        "/win32icon:$iconPath" `
        "/out:$portableExe" `
        "/resource:$portableZip,rarounic_payload.zip" `
        /reference:System.dll `
        /reference:System.Windows.Forms.dll `
        /reference:System.IO.Compression.dll `
        /reference:System.IO.Compression.FileSystem.dll `
        $launcherCs

    if ($LASTEXITCODE -ne 0) {
        throw "csc.exe failed with exit code $LASTEXITCODE"
    }

    $exeSizeMb = [math]::Round((Get-Item $portableExe).Length / 1MB, 1)
    $zipSizeMb = [math]::Round((Get-Item $portableZip).Length / 1MB, 1)
    Write-Host "==> SUCCESS!" -ForegroundColor Green
    Write-Host "    Single-File EXE : $portableExe ($exeSizeMb MB)"
    Write-Host "    Portable ZIP    : $portableZip ($zipSizeMb MB)"
} finally {
    if (Test-Path $stageDir) {
        Remove-Item $stageDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}
