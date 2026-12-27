#requires -Version 5.1
param(
    [string]$InstallDir,
    [switch]$NoStart,
    [switch]$Test
)

$ErrorActionPreference = 'Stop'
$appName = 'Agents Messager'
$appFile = "$appName.exe"
$cliFile = 'claude-marketplace/plugin/bin/agents-messager.exe'
$uninstallKey = 'Software\Microsoft\Windows\CurrentVersion\Uninstall\AgentsMessager'
$pathComparison = [StringComparison]::OrdinalIgnoreCase

function Get-InstalledAppProcess {
    Get-Process -Name $appName -ErrorAction SilentlyContinue | Where-Object {
        try { $exe = $_.Path } catch { return $false }
        $exe -and $exe.StartsWith($installPrefix, $pathComparison) -and
            [IO.Path]::GetFileName($exe) -ieq $appFile
    }
}

function Stop-InstalledApp {
    if (-not (Get-InstalledAppProcess)) { return }
    $timer = [Diagnostics.Stopwatch]::StartNew()
    if ([IO.File]::Exists($appExe)) {
        Start-Process -FilePath $appExe -ArgumentList '--quit' -WorkingDirectory $install
    }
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

# Same-directory moves also work for executables that Windows still has open.
function Move-ProgramFileAside([string]$path) {
    $number = [DateTime]::UtcNow.Ticks
    do {
        $backup = "$path.old-$number"
        $number++
    } while (Test-Path -LiteralPath $backup)
    [IO.File]::Move($path, $backup)
    $backup
}

# Explorer and the search index open a new shortcut for a moment.
function Invoke-WithRetry([scriptblock]$action) {
    for ($try = 1; ; $try++) {
        try { & $action; return } catch { if ($try -ge 20) { throw } }
        Start-Sleep -Milliseconds 250
    }
}

$lock = $null
$stage = $null
$oldFiles = @{}
$newFiles = [Collections.Generic.List[string]]::new()
$newDirs = [Collections.Generic.List[string]]::new()
$registry = $null
$registryTouched = $false
$shortcutTouched = $false
$wasRunning = $false
$savedValues = @{}
$rollbackErrors = [Collections.Generic.List[string]]::new()

try {
    if (-not $InstallDir) {
        if ($Test) { throw 'Specify a test folder with -InstallDir.' }
        $InstallDir = Join-Path $env:LOCALAPPDATA "Programs/$appName"
    }
    # A folder of our own: updates and the uninstaller remove everything in it.
    if ((Split-Path $InstallDir -Leaf) -ne $appName) { $InstallDir = Join-Path $InstallDir $appName }
    $install = [IO.Path]::GetFullPath($InstallDir).TrimEnd([IO.Path]::DirectorySeparatorChar)
    $source = [IO.Path]::GetFullPath($PSScriptRoot).TrimEnd([IO.Path]::DirectorySeparatorChar)
    $installPrefix = $install + [IO.Path]::DirectorySeparatorChar
    $sourcePrefix = $source + [IO.Path]::DirectorySeparatorChar
    if ($installPrefix.StartsWith($sourcePrefix, $pathComparison) -or
        $sourcePrefix.StartsWith($installPrefix, $pathComparison) -or
        $installPrefix -eq [IO.Path]::GetPathRoot($installPrefix)) {
        throw 'Use an install folder outside the unpacked package.'
    }

    foreach ($required in @($appFile, $cliFile, 'uninstall.ps1')) {
        if (-not [IO.File]::Exists((Join-Path $source $required))) {
            throw "Package file missing: $required."
        }
    }
    $appExe = Join-Path $install $appFile
    $parent = [IO.Directory]::GetParent($install).FullName
    [void][IO.Directory]::CreateDirectory($parent)
    $lock = [IO.FileStream]::new("$install.lock", [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite,
        [IO.FileShare]::None, 1, [IO.FileOptions]::DeleteOnClose)

    $existing = @()
    if ([IO.Directory]::Exists($install)) {
        $existing = @(Get-ChildItem -LiteralPath $install -Recurse -Force -File)
    }
    if (-not [IO.File]::Exists($appExe) -and
        ($existing | Where-Object Name -NotMatch '\.old-[0-9]+$')) {
        throw 'Choose an empty folder or an existing Agents Messager installation.'
    }

    # Prepare the new files on the install drive before touching the old version.
    $stage = Join-Path $parent ('.agents-messager-install-' + [guid]::NewGuid().ToString('N'))
    $payload = [IO.Directory]::CreateDirectory((Join-Path $stage 'payload')).FullName
    $payloadPrefix = $payload + [IO.Path]::DirectorySeparatorChar
    foreach ($item in Get-ChildItem -LiteralPath $source -Force) {
        Copy-Item -LiteralPath $item.FullName -Destination $payload -Recurse -Force
    }
    $stagedFiles = @(Get-ChildItem -LiteralPath $payload -Recurse -File -Force)
    $stagedDirs = @(Get-ChildItem -LiteralPath $payload -Recurse -Directory -Force | Sort-Object FullName)

    if (-not $Test) {
        $programs = [Environment]::GetFolderPath('Programs')
        $shortcut = Join-Path $programs "$appName.lnk"
        $newShortcut = Join-Path $stage "$appName.lnk"
        $oldShortcut = Join-Path $stage 'previous.lnk'
        if ([IO.File]::Exists($shortcut)) { [IO.File]::Copy($shortcut, $oldShortcut) }
        $shell = New-Object -ComObject WScript.Shell
        $link = $shell.CreateShortcut($newShortcut)
        $link.TargetPath = $appExe
        $link.WorkingDirectory = $install
        $link.Save()

        $powershell = Join-Path $env:SystemRoot 'System32/WindowsPowerShell/v1.0/powershell.exe'
        $uninstaller = Join-Path $install 'uninstall.ps1'
        $version = [Diagnostics.FileVersionInfo]::GetVersionInfo((Join-Path $payload $appFile)).ProductVersion
        $values = @{
            DisplayName = $appName
            DisplayVersion = [string]($version -replace '\+.*$', '')
            DisplayIcon = '"' + $appExe + '",0'
            InstallLocation = $install
            UninstallString = '"{0}" -NoProfile -ExecutionPolicy Bypass -File "{1}" -InstallDir "{2}"' -f $powershell, $uninstaller, $install
            NoModify = 1
            NoRepair = 1
        }
        $registry = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($uninstallKey, $true)
        $hadRegistry = $null -ne $registry
        if ($hadRegistry) {
            foreach ($name in $registry.GetValueNames()) {
                if ($values.ContainsKey($name)) {
                    $savedValues[$name] = @{
                        Value = $registry.GetValue($name, $null, 'DoNotExpandEnvironmentNames')
                        Kind = $registry.GetValueKind($name)
                    }
                }
            }
        }

        $wasRunning = [bool](Get-InstalledAppProcess)
        Stop-InstalledApp
    }

    if (-not [IO.Directory]::Exists($install)) {
        [void][IO.Directory]::CreateDirectory($install)
        $newDirs.Add($install)
    }
    foreach ($dir in $stagedDirs) {
        $destination = Join-Path $install $dir.FullName.Substring($payloadPrefix.Length)
        if (-not [IO.Directory]::Exists($destination)) {
            if ([IO.File]::Exists($destination)) {
                $oldFiles[$destination] = Move-ProgramFileAside $destination
            }
            [void][IO.Directory]::CreateDirectory($destination)
            $newDirs.Add($destination)
        }
    }
    foreach ($file in $stagedFiles) {
        $destination = Join-Path $install $file.FullName.Substring($payloadPrefix.Length)
        if ([IO.File]::Exists($destination)) {
            $oldFiles[$destination] = Move-ProgramFileAside $destination
        }
        [IO.File]::Move($file.FullName, $destination)
        $newFiles.Add($destination)
    }
    foreach ($file in $existing) {
        if ($file.Name -notmatch '\.old-[0-9]+$' -and -not $oldFiles.ContainsKey($file.FullName)) {
            $oldFiles[$file.FullName] = Move-ProgramFileAside $file.FullName
        }
    }

    if (-not $Test) {
        $shortcutTouched = $true
        Invoke-WithRetry { [IO.File]::Copy($newShortcut, $shortcut, $true) }

        if (-not $hadRegistry) {
            $registry = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey($uninstallKey)
        }
        $registryTouched = $true
        foreach ($name in $values.Keys) { $registry.SetValue($name, $values[$name]) }

        if (-not $NoStart) {
            # Session 0 (SSH, a service) has no desktop: the app would run unseen and keep the real one from starting.
            if ([Diagnostics.Process]::GetCurrentProcess().SessionId -eq 0) {
                Write-Output "Start $appName from the Start menu."
            } else {
                Start-Process -FilePath $appExe -WorkingDirectory $install
            }
        }
    }

    # A later install retries backups that Windows still has open.
    foreach ($file in Get-ChildItem -LiteralPath $install -Recurse -Force -File -ErrorAction SilentlyContinue) {
        if ($file.Name -match '\.old-[0-9]+$') {
            try { [IO.File]::Delete($file.FullName) } catch { }
        }
    }
} catch {
    $failure = $_.Exception.Message
    if ($registryTouched) {
        try {
            if ($hadRegistry) {
                foreach ($name in $values.Keys) {
                    if ($savedValues.ContainsKey($name)) {
                        $saved = $savedValues[$name]
                        $registry.SetValue($name, $saved.Value, $saved.Kind)
                    } else {
                        $registry.DeleteValue($name, $false)
                    }
                }
            } else {
                $registry.Dispose()
                [Microsoft.Win32.Registry]::CurrentUser.DeleteSubKeyTree($uninstallKey, $false)
            }
        } catch { $rollbackErrors.Add($_.Exception.Message) }
    }
    if ($shortcutTouched) {
        try {
            if ([IO.File]::Exists($oldShortcut)) {
                [IO.File]::Copy($oldShortcut, $shortcut, $true)
            } elseif ([IO.File]::Exists($shortcut)) {
                [IO.File]::Delete($shortcut)
            }
        } catch { $rollbackErrors.Add($_.Exception.Message) }
    }
    foreach ($file in $newFiles) {
        try {
            [IO.File]::Delete($file)
        } catch {
            try { $null = Move-ProgramFileAside $file } catch { $rollbackErrors.Add($_.Exception.Message) }
        }
    }
    for ($i = $newDirs.Count - 1; $i -ge 0; $i--) {
        try { [IO.Directory]::Delete($newDirs[$i]) } catch { $rollbackErrors.Add($_.Exception.Message) }
    }
    foreach ($path in $oldFiles.Keys) {
        try { [IO.File]::Move($oldFiles[$path], $path) } catch { $rollbackErrors.Add($_.Exception.Message) }
    }
    [Console]::Error.WriteLine("Install failed: $failure")
    if ($rollbackErrors.Count) {
        [Console]::Error.WriteLine('Restore failed: ' + ($rollbackErrors -join '; '))
    } elseif ($wasRunning -and [Diagnostics.Process]::GetCurrentProcess().SessionId -ne 0) {
        Start-Process -FilePath $appExe -WorkingDirectory $install
    }
    exit 1
} finally {
    if ($registry) { $registry.Dispose() }
    if ($stage -and -not $rollbackErrors.Count) {
        Remove-Item -LiteralPath $stage -Recurse -Force -ErrorAction SilentlyContinue
    }
    if ($lock) { $lock.Dispose() }
}

Write-Output "$appName installed."
