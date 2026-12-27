# Agents Messager for Windows

## Install or update

Extract the entire zip. In PowerShell, open the extracted `Agents Messager` folder and run:

```powershell
powershell -ExecutionPolicy Bypass -File .\install.ps1
```

The installer uses `%LOCALAPPDATA%\Programs\Agents Messager` and adds entries to the Start menu and Installed apps for your account. It starts the app after installation. Use `-NoStart` to skip that launch, or `-InstallDir <folder>` to choose another place; the app always gets an `Agents Messager` folder of its own there. Administrator access is unnecessary.

An update asks the app to close and gives it up to 10 seconds. It then stops any remaining Agents Messager app processes running from the install folder. Open Claude sessions can keep running their `agents-messager.exe` processes. The installer moves previous files aside in the same folder and restores them if installation fails. It removes free backups after installation and retries locked backups on the next install.

## Uninstall

Use **Settings > Apps > Installed apps > Agents Messager > Uninstall**, or run `uninstall.ps1` with Windows PowerShell:

```powershell
powershell -ExecutionPolicy Bypass -File "$env:LOCALAPPDATA\Programs\Agents Messager\uninstall.ps1"
```

The uninstaller closes the app, asks the CLI to remove agent setup and removes the Windows entries for the app. A hidden one-time command removes any program files still in use at your next sign-in.

Your connections, messages and keys stay in `%LOCALAPPDATA%\AgentsMessager`. To delete that data as well, run the script with `-RemoveData`. For a custom program folder, pass its path with `-InstallDir`.

## Build and test

On macOS or Linux, run `windows/Scripts/build.sh [out]` from the repository with the .NET 10 SDK and `zip`. The default output is `dist/windows`. The output holds the install folder, `Agents-Messager-win-x64.zip` and a `SHA256SUMS` manifest for the zip. For a Debug package with the test verbs, use `windows/Scripts/build.sh --test [out]`. Its default output is `dist/windows-test`.

Both executables are self-contained for Windows x64. The WPF app publishes to a folder with trimming and ReadyToRun disabled. The trimmed CLI ships as one executable in `claude-marketplace\plugin\bin`. It uses the full globalization tables for Unicode normalization. ReadyToRun adds about 4 MB to the CLI and is on, because every hook starts that program anew.

To test the scripts in a disposable folder, run these commands from the extracted package:

```powershell
$testDir = Join-Path $env:TEMP ("Agents-Messager-test-" + [guid]::NewGuid())
powershell -ExecutionPolicy Bypass -File .\install.ps1 -InstallDir $testDir -Test
powershell -ExecutionPolicy Bypass -File .\uninstall.ps1 -InstallDir $testDir -Test
```

Test mode only changes the disposable program files. It skips the registry, shortcuts, process control, agent setup and app data.
