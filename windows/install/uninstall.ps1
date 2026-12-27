#requires -Version 5.1
param(
    [string]$InstallDir,
    [switch]$RemoveData,
    [switch]$Test
)

$ErrorActionPreference = 'Stop'
$appName = 'Agents Messager'
$currentVersion = 'Software\Microsoft\Windows\CurrentVersion'
$pathComparison = [StringComparison]::OrdinalIgnoreCase

function Get-InstalledAppProcess {
    Get-Process -Name $appName -ErrorAction SilentlyContinue | Where-Object {
        try { $exe = $_.Path } catch { return $false }
        [string]::Equals($exe, $appExe, $pathComparison)
    }
}

function Remove-LinkHandler {
    $key = 'Software\Classes\agents-messager'
    $commandKey = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey("$key\shell\open\command")
    if (-not $commandKey) { return }
    try {
        $command = [string]$commandKey.GetValue('')
    } finally {
        $commandKey.Dispose()
    }

    if ($command -match '^\s*(?:"([^"]+)"|(.+?\.exe)(?=\s|$))') {
        $target = $Matches[1]
        if (-not $target) { $target = $Matches[2] }
        $target = [Environment]::ExpandEnvironmentVariables($target)
        if ([IO.Path]::IsPathRooted($target) -and
            [IO.Path]::GetFullPath($target).StartsWith($installPrefix, $pathComparison)) {
            [Microsoft.Win32.Registry]::CurrentUser.DeleteSubKeyTree($key, $false)
        }
    }
}

function Register-FileCleanup {
    # Keep the script outside the program folder so it survives until sign-in.
    $id = [Guid]::NewGuid().ToString('N').Substring(0, 12)
    $cleanup = Join-Path $env:LOCALAPPDATA "am-clean-$id.ps1"
    $lines = @(foreach ($file in $pendingFiles) {
        '[IO.File]::Delete(''' + $file.Replace("'", "''") + ''')'
    })
    $lines += @(foreach ($dir in $pendingDirs) {
        # A later install may already be using this directory.
        $literal = "'" + $dir.Replace("'", "''") + "'"
        "try { [IO.Directory]::Delete($literal) } catch { }"
    })
    $lines += 'Remove-Item -LiteralPath $PSCommandPath -Force'
    [IO.File]::WriteAllLines($cleanup, [string[]]$lines, [Text.UTF8Encoding]::new($true))

    $runOnce = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey("$currentVersion\RunOnce")
    try {
        $command = 'powershell.exe -NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File "{0}"' -f $cleanup
        $runOnce.SetValue("AgentsMessagerCleanup-$id", $command)
    } finally {
        $runOnce.Dispose()
    }
}

# Explorer and the search index open a new shortcut for a moment.
function Invoke-WithRetry([scriptblock]$action) {
    for ($try = 1; ; $try++) {
        try { & $action; return } catch { if ($try -ge 20) { throw } }
        Start-Sleep -Milliseconds 250
    }
}

$lock = $null
$pause = $false
try {
    if (-not $InstallDir) {
        if ($Test) { throw 'Specify a test folder with -InstallDir.' }
        $InstallDir = Join-Path $env:LOCALAPPDATA "Programs/$appName"
    }
    if ((Split-Path $InstallDir -Leaf) -ne $appName) { $InstallDir = Join-Path $InstallDir $appName }  # as the installer does
    $install = [IO.Path]::GetFullPath($InstallDir).TrimEnd([IO.Path]::DirectorySeparatorChar)
    $installPrefix = $install + [IO.Path]::DirectorySeparatorChar
    if ($installPrefix -eq [IO.Path]::GetPathRoot($installPrefix)) {
        throw 'Specify the Agents Messager program folder.'
    }
    $appExe = Join-Path $install "$appName.exe"
    $uninstaller = Join-Path $install 'uninstall.ps1'
    if ([IO.Directory]::Exists([IO.Directory]::GetParent($install).FullName)) {
        $lock = [IO.FileStream]::new("$install.lock", [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite,
            [IO.FileShare]::None, 1, [IO.FileOptions]::DeleteOnClose)
    }

    $files = @()
    $dirs = @()
    if ([IO.Directory]::Exists($install)) {
        $files = @(Get-ChildItem -LiteralPath $install -Recurse -Force -File)
        $dirs = @(Get-ChildItem -LiteralPath $install -Recurse -Force -Directory |
            Sort-Object FullName -Descending | ForEach-Object FullName) + $install
        if (-not [IO.File]::Exists($appExe) -and -not [IO.File]::Exists($uninstaller) -and
            ($files | Where-Object Name -NotMatch '\.old-[0-9]+$')) {
            throw 'Specify the Agents Messager program folder.'
        }
    }

    if (-not $Test) {
        if (Get-InstalledAppProcess) {
            Start-Process -FilePath $appExe -ArgumentList '--quit' -WorkingDirectory $install
            $timer = [Diagnostics.Stopwatch]::StartNew()
            while ((Get-InstalledAppProcess) -and $timer.ElapsedMilliseconds -lt 10000) {
                Start-Sleep -Milliseconds 100
            }
            foreach ($process in Get-InstalledAppProcess) {
                try {
                    $process.Kill()
                } catch {
                    if (-not $process.HasExited) { throw }
                }
                if (-not $process.WaitForExit(5000)) { throw 'The app did not close.' }
            }
        }
        $cli = Join-Path $install 'claude-marketplace/plugin/bin/agents-messager.exe'
        if ([IO.File]::Exists($cli)) {
            try {
                $said = & $cli setup uninstall | Out-String
                if ($LASTEXITCODE -ne 0) { throw $said.Trim() }
            } catch {
                # The text holds the commands to run by hand. From Settings > Apps the window closes at the end.
                Write-Output "Agent setup removal failed:`n$($_.Exception.Message)"
                $pause = -not [Console]::IsInputRedirected
            }
        }

        $shortcut = Join-Path ([Environment]::GetFolderPath('Programs')) "$appName.lnk"
        try {
            Invoke-WithRetry { [IO.File]::Delete($shortcut) }
        } catch {
            Write-Output "The Start menu entry could not be removed: $($_.Exception.Message)"
        }
        $run = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey("$currentVersion\Run", $true)
        if ($run) {
            try { $run.DeleteValue($appName, $false) } finally { $run.Dispose() }
        }
        Remove-LinkHandler
        [Microsoft.Win32.Registry]::CurrentUser.DeleteSubKeyTree("$currentVersion\Uninstall\AgentsMessager", $false)
    }

    $number = [DateTime]::UtcNow.Ticks
    $pendingFiles = [Collections.Generic.List[string]]::new()
    $pendingDirs = [Collections.Generic.List[string]]::new()
    try {
        foreach ($file in $files) {
            try {
                [IO.File]::Delete($file.FullName)
            } catch {
                if ($Test) { throw }
                if ($file.Name -match '\.old-[0-9]+$') {
                    $pendingFiles.Add($file.FullName)
                } else {
                    do {
                        $backup = $file.FullName + '.old-' + $number
                        $number++
                    } while (Test-Path -LiteralPath $backup)
                    [IO.File]::Move($file.FullName, $backup)
                    $pendingFiles.Add($backup)
                }
            }
        }
    } finally {
        foreach ($dir in $dirs) {
            try {
                [IO.Directory]::Delete($dir)
            } catch {
                if ($Test) { throw }
                $pendingDirs.Add($dir)
            }
        }
        if ($pendingFiles.Count -or $pendingDirs.Count) {
            Register-FileCleanup
            Write-Output 'Files in use will be removed at your next sign-in.'
        }
    }

    Write-Output "$appName uninstalled."
    if ($RemoveData -and -not $Test) {
        $data = Join-Path $env:LOCALAPPDATA 'AgentsMessager'
        if (Test-Path -LiteralPath $data) { Remove-Item -LiteralPath $data -Recurse -Force }
        Write-Output 'App data removed.'
    } else {
        Write-Output 'App data kept.'
    }
} catch {
    [Console]::Error.WriteLine("Uninstall failed: $($_.Exception.Message)")
    exit 1
} finally {
    if ($lock) { $lock.Dispose() }
    if ($pause) { [void](Read-Host 'Press Enter to close') }
}
