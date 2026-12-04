# install-mona.ps1 - install mona v3 (https://github.com/corelan/mona3) with
#                     BOTH Python 2.7.18 and Python 3.9.13 (32-bit) available.
#
# Run from an ELEVATED prompt, with the payload staged by install-mona.sh:
#
#     powershell -ExecutionPolicy Bypass -File \\tsclient\mona-share\install-mona.ps1
#
# Overrides (set before running):
#     $env:MONA_SHARE    = '\\tsclient\mona-share'   payload location
#     $env:MONA_DIR      = 'C:\Tools\mona3'          where mona.py lives
#     $env:MONA_PY2_FIRST= '1'                       put Python 2.7 first in PATH
#     $env:MONA_WEW      = 'C:\osed-workspace.WEW'   where to install the .WEW
#     $env:MONA_EXPORT_WORKSPACE = '1'               export the registry
#                                                    workspace back to the share
#     $env:MONA_MIN_PY3  = '3.9.13'                  minimum acceptable 3.9.x
#     $env:MONA_MIN_PY2  = '2.7.18'                  minimum acceptable 2.7.x
#     $env:MONA_NO_UNINSTALL = '1'                   keep an existing Python
#                                                    where it is, do not replace
#
# -- Python discovery ---------------------------------------------------------
# Earlier versions of this script always ran the Python bundle with TargetDir=...
# That is wrong when Python is already installed. The bundle reads
# HKLM\SOFTWARE\WOW6432Node\Python\PythonCore\<ver>\InstallPath first, sets its
# own TargetDir from it, flips to action: Modify, and then silently ignores the
# TargetDir we passed - because Windows Installer will not relocate a product
# that is already installed. Worse, the flags we passed for a *fresh* install
# are destructive in Modify mode:
#
#     PrependPath=0    -> uninstalls path_AllUsers  (strips Python from PATH)
#     Shortcuts=0      -> REMOVE="Shortcuts"        (deletes the Start Menu entries)
#     Include_test=0   -> uninstalls test_AllUsers
#
# and the bundle still exits 0x0, so nothing looks wrong until the follow-up
# Test-Path fails and every downstream step is skipped.
#
# The fix is to never run the bundle over an existing install at all. Discovery
# still happens first - registry, then the interpreter itself for version and
# bitness - but an install that is not already at this script's canonical path,
# or is below the version floor, is UNINSTALLED and replaced by a fresh install
# at that path. A fresh install is not Modify mode, so the feature flags mean
# what they say and nothing is silently stripped.
#
# The point is a predictable layout: every VM ends up with 3.9 at C:\Python39-32
# and 2.7 at C:\Python27, one registered interpreter per line, so '!py -3.9'
# cannot resolve to some other Python that has no pykd in it.
#
# MONA_NO_UNINSTALL=1 keeps an existing install and uses it where it lives -
# for a box where something else depends on that Python. If an uninstall is
# refused or fails, the surviving install is used in place rather than leaving
# two competing 3.9s registered.
#
# Version floor: the staged pykd wheel is cp39-none-win32, so only 3.9.x will
# do - and 3.9.13 is the last 3.9 with a python.org installer, hence the floor.

$ErrorActionPreference = 'Stop'

# ---------------------------------------------------------------- settings --
$ShareRoot  = if ($env:MONA_SHARE) { $env:MONA_SHARE } else { '\\tsclient\mona-share' }
$InstallDir = "$env:USERPROFILE\Desktop\install-mona"
$MonaDir    = if ($env:MONA_DIR)   { $env:MONA_DIR }   else { 'C:\Tools\mona3' }
$Py2First   = ($env:MONA_PY2_FIRST -eq '1')
$MinPy3     = if ($env:MONA_MIN_PY3) { $env:MONA_MIN_PY3 } else { '3.9.13' }
$MinPy2     = if ($env:MONA_MIN_PY2) { $env:MONA_MIN_PY2 } else { '2.7.18' }
$NoUninstall= ($env:MONA_NO_UNINSTALL -eq '1')
$Stamp      = Get-Date -Format 'yyyyMMdd-HHmmss'
# 32-bit Windows has no "Program Files (x86)"
$ProgFiles32 = if (${env:ProgramFiles(x86)}) { ${env:ProgramFiles(x86)} } else { $env:ProgramFiles }

# Python targets. Dir is where this interpreter WILL live - anything of the same
# line found elsewhere is uninstalled and replaced (see Remove-PythonFamily).
# Family is the DisplayName prefix its uninstall entries carry.
# RegTag is the PythonCore subkey the installer registers itself under; note the
# '-32' suffix on 3.x 32-bit, which 2.7 does not use (it relies on the WOW6432
# registry view instead). A row is skipped when neither its installer nor its
# pykd wheel is in the payload.
#
# 32-bit only, deliberately: WinDBG x86 + pykd-ext x86 + 32-bit Python is the
# one supported combination. It runs fine on 64-bit Windows under WOW64, and a
# 32-bit VM would reject an amd64 installer anyway (exit 1633).
$PyTargets = @(
    [pscustomobject]@{
        Label = 'Python 3.9 (32-bit)'; Dir = 'C:\Python39-32'; Bitness = 'x86'; Bits = 32
        Include = 'python-3.9*.exe'; Exclude = '*amd64*'; Type = 'exe'
        Pykd = 'pykd-*-cp39-none-win32.whl'; Keystone = 'keystone_engine-*-win32.whl'
        Selector = '-3.9'; RegTag = '3.9-32'; MinVersion = $MinPy3
        Family = '^Python 3\.9'
    }
    [pscustomobject]@{
        Label = 'Python 2.7 (32-bit)'; Dir = 'C:\Python27'; Bitness = 'x86'; Bits = 32
        Include = 'python-2.7*.msi'; Exclude = '*amd64*'; Type = 'msi'
        Pykd = 'pykd-*-cp27-none-win32.whl'; Keystone = 'keystone_engine-*-win32.whl'
        Selector = '-2.7'; RegTag = '2.7'; MinVersion = $MinPy2
        Family = '^Python 2\.7'
    }

)

# --------------------------------------------------------------- functions --
function Write-Step    { param($m) Write-Host "[+] $m" -ForegroundColor Green }
function Write-Note    { param($m) Write-Host "[=] $m" }
function Write-Problem { param($m) Write-Host "[!] $m" -ForegroundColor Yellow }

function Enable-TrustedInstaller {
    # Python 2.7's MSI installs Microsoft.VC90.CRT as a side-by-side assembly,
    # which goes through Component Based Servicing. CBS needs the Windows
    # Modules Installer service; when it is Disabled the MSI dies with
    #   Error 1935 ... HRESULT: 0x80070422   (ERROR_SERVICE_DISABLED)
    # and msiexec returns a bare 1603. Hardened and trimmed VM images often
    # ship with it disabled, so make sure it can start before installing.
    $svc = Get-Service -Name TrustedInstaller -ErrorAction SilentlyContinue
    if (-not $svc) {
        Write-Problem 'Windows Modules Installer (TrustedInstaller) not present - assembly installs may fail'
        return
    }
    $start = (Get-CimInstance Win32_Service -Filter "Name='TrustedInstaller'" -ErrorAction SilentlyContinue).StartMode
    if ($start -eq 'Disabled') {
        Write-Step 'enabling Windows Modules Installer (TrustedInstaller)'
        Write-Note '    it is Disabled; side-by-side assembly installs need it (MSI error 1935)'
        Set-Service -Name TrustedInstaller -StartupType Manual -ErrorAction SilentlyContinue
        $now = (Get-CimInstance Win32_Service -Filter "Name='TrustedInstaller'" -ErrorAction SilentlyContinue).StartMode
        if ($now -eq 'Disabled') {
            Write-Problem '    could not enable it - Python 2.7 will likely fail with 1603'
            return
        }
        Write-Note '    start type is now Manual'
    }
    if ((Get-Service -Name TrustedInstaller).Status -ne 'Running') {
        Start-Service -Name TrustedInstaller -ErrorAction SilentlyContinue
    }
}

function Test-Admin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    (New-Object Security.Principal.WindowsPrincipal $id).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Get-Payload {
    param([string]$Include, [string]$Exclude)
    if (-not $Include) { return $null }
    $items = Get-ChildItem -Path $InstallDir -Filter $Include -File -ErrorAction SilentlyContinue
    if ($Exclude) { $items = $items | Where-Object { $_.Name -notlike $Exclude } }
    $items | Select-Object -First 1
}

function Expand-Zip {
    param([string]$ZipPath, [string]$Destination)
    if (Test-Path $Destination) { Remove-Item $Destination -Recurse -Force }
    New-Item -ItemType Directory -Path $Destination -Force | Out-Null
    Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction SilentlyContinue
    [System.IO.Compression.ZipFile]::ExtractToDirectory($ZipPath, $Destination)
}

function Invoke-Exe {
    param([string]$FilePath, [string[]]$Arguments, [string]$Label, [switch]$NonFatal)
    Write-Note "$Label"
    $p = Start-Process -FilePath $FilePath -ArgumentList $Arguments -Wait -PassThru
    if ($p.ExitCode -ne 0) {
        $msg = "$Label exited with code $($p.ExitCode)"
        # 1603 is MSI's catch-all; the reason is only in the verbose log
        if ($p.ExitCode -eq 1603) {
            Write-Problem 'MSI 1603 is generic - the real cause is in the install log:'
            Write-Problem "  Select-String `"$InstallDir\*.install.log`" -Pattern 'Return value 3' -Context 12,2"
            Write-Problem '  error 1935 + 0x80070422 there means TrustedInstaller is disabled'
        }
        if ($NonFatal) { Write-Problem $msg } else { throw $msg }
    }
}

function Backup-File {
    param([string]$Path)
    if (Test-Path $Path) {
        Move-Item -Path $Path -Destination "$Path.$Stamp.bak" -Force
        Write-Note "backed up $Path -> $Path.$Stamp.bak"
    }
}

function Get-DebuggersRoot {
    $candidates = @(
        "${env:ProgramFiles(x86)}\Windows Kits\10\Debuggers",
        "$env:ProgramFiles\Windows Kits\10\Debuggers",
        "${env:ProgramFiles(x86)}\Windows Kits\8.1\Debuggers",
        "$env:ProgramFiles\Windows Kits\8.1\Debuggers"
    )
    foreach ($c in $candidates) {
        if ($c -and (Test-Path (Join-Path $c 'x86\windbg.exe'))) { return $c }
    }
    foreach ($c in $candidates) { if ($c -and (Test-Path $c)) { return $c } }
    return $null
}

# -------------------------------------------------- python discovery bits --
function Get-PythonInfo {
    # Ask the interpreter itself - never trust a path or a registry key alone.
    param([string]$PythonExe)
    if (-not $PythonExe -or -not (Test-Path $PythonExe)) { return $null }
    $ErrorActionPreference = 'Continue'
    $probe = "import sys,struct; sys.stdout.write('%d.%d.%d %d' % (sys.version_info[0],sys.version_info[1],sys.version_info[2],struct.calcsize('P')*8))"
    $out = (& $PythonExe -c $probe 2>$null | Out-String).Trim()
    if ($LASTEXITCODE -ne 0 -or -not $out) { return $null }
    $parts = $out -split '\s+'
    if ($parts.Count -lt 2) { return $null }
    try { $v = [version]$parts[0] } catch { return $null }
    [pscustomobject]@{
        Exe     = $PythonExe
        Dir     = (Split-Path $PythonExe -Parent)
        Version = $v
        Bits    = [int]$parts[1]
    }
}

function Get-RegisteredPythonPaths {
    # PythonCore\<tag>\InstallPath, across both registry views and per-user.
    param([string]$RegTag)
    $keys = @(
        "HKLM:\SOFTWARE\WOW6432Node\Python\PythonCore\$RegTag\InstallPath",
        "HKLM:\SOFTWARE\Python\PythonCore\$RegTag\InstallPath",
        "HKCU:\SOFTWARE\WOW6432Node\Python\PythonCore\$RegTag\InstallPath",
        "HKCU:\SOFTWARE\Python\PythonCore\$RegTag\InstallPath"
    )
    $found = @()
    foreach ($k in $keys) {
        if (-not (Test-Path $k)) { continue }
        $p = (Get-ItemProperty -Path $k -ErrorAction SilentlyContinue).'(default)'
        if ($p) { $found += ([string]$p).TrimEnd('\') }
    }
    $found | Where-Object { $_ } | Select-Object -Unique
}

function Find-ExistingPython {
    # Status: ok   - usable, right major.minor, right bitness, >= MinVersion
    #         old  - right line and bitness but too old (upgrade candidate)
    #         none - nothing usable
    param($Target, [switch]$Quiet)

    $want = [version]$Target.MinVersion
    $candidates = @($Target.Dir) + @(Get-RegisteredPythonPaths -RegTag $Target.RegTag)
    $candidates = $candidates | Where-Object { $_ } | Select-Object -Unique

    $old = $null
    foreach ($c in $candidates) {
        $info = Get-PythonInfo -PythonExe (Join-Path $c 'python.exe')
        if (-not $info) { continue }

        if ($info.Bits -ne $Target.Bits) {
            if (-not $Quiet) {
                Write-Note "    ignoring $($info.Dir) - $($info.Bits)-bit, need $($Target.Bits)-bit"
            }
            continue
        }
        if ($info.Version.Major -ne $want.Major -or $info.Version.Minor -ne $want.Minor) {
            if (-not $Quiet) {
                Write-Note "    ignoring $($info.Dir) - v$($info.Version), need $($want.Major).$($want.Minor).x"
            }
            continue
        }
        if ($info.Version -ge $want) {
            return [pscustomobject]@{ Status = 'ok'; Info = $info }
        }
        if (-not $old) { $old = $info }
    }

    if ($old) { return [pscustomobject]@{ Status = 'old'; Info = $old } }
    return [pscustomobject]@{ Status = 'none'; Info = $null }
}

function Get-PythonUninstallEntries {
    # Everything registered under a DisplayName matching the family, across both
    # registry views and per-user. The .exe installers register a Burn bundle
    # (which carries QuietUninstallString) plus one hidden MSI row per feature;
    # the 2.7 .msi registers a single plain MSI product.
    param([string]$NamePattern)

    $roots = @(
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall',
        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall',
        'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall'
    )
    $found = @()
    foreach ($root in $roots) {
        if (-not (Test-Path $root)) { continue }
        foreach ($key in (Get-ChildItem $root -ErrorAction SilentlyContinue)) {
            $p = Get-ItemProperty $key.PSPath -ErrorAction SilentlyContinue
            if (-not $p -or -not $p.DisplayName) { continue }
            if ($p.DisplayName -notmatch $NamePattern) { continue }
            $found += [pscustomobject]@{
                Name     = $p.DisplayName
                Version  = $p.DisplayVersion
                Quiet    = $p.QuietUninstallString
                KeyName  = $key.PSChildName
                Hidden   = ($p.SystemComponent -eq 1)
                Location = $p.InstallLocation
            }
        }
    }
    return $found
}

function Remove-PythonFamily {
    # Uninstalls every registered install of one Python line. Bundles go first
    # and take their feature MSIs with them; the registry is then re-read so a
    # plain MSI product is only removed if it actually survived.
    param([string]$NamePattern, [string]$Label)

    $entries = @(Get-PythonUninstallEntries -NamePattern $NamePattern | Where-Object { -not $_.Hidden })
    if (-not $entries) { return }

    Write-Step "removing existing $Label install(s)"
    foreach ($e in $entries) {
        Write-Note "    $($e.Name) $($e.Version)$(if ($e.Location) { " [$($e.Location)]" })"
    }

    foreach ($e in ($entries | Where-Object { $_.Quiet })) {
        if ($e.Quiet -match '^\s*"([^"]+)"\s*(.*)$' -or $e.Quiet -match '^\s*(\S+)\s*(.*)$') {
            $exe  = $Matches[1]
            $rest = $Matches[2]
            if ($rest -notmatch '/norestart') { $rest = "$rest /norestart" }
            Invoke-Exe -FilePath $exe -Arguments @($rest.Split(' ') | Where-Object { $_ }) `
                -Label "uninstall $($e.Name)" -NonFatal
        } else {
            Write-Problem "    cannot parse uninstall command for $($e.Name)"
        }
    }

    foreach ($e in (@(Get-PythonUninstallEntries -NamePattern $NamePattern) |
                    Where-Object { -not $_.Quiet -and -not $_.Hidden -and $_.KeyName -match '^\{.+\}$' })) {
        Invoke-Exe -FilePath 'msiexec.exe' -Arguments @('/x', $e.KeyName, '/qn', '/norestart') `
            -Label "uninstall $($e.Name)" -NonFatal
    }

    $left = @(Get-PythonUninstallEntries -NamePattern $NamePattern | Where-Object { -not $_.Hidden })
    if ($left) {
        Write-Problem "    still registered after uninstall: $(($left | ForEach-Object { $_.Name }) -join ', ')"
    }
}

function Install-Python {
    # Fresh installs only. Anything already registered is uninstalled first, so
    # the bundle never flips to Modify mode - where PrependPath=0 and
    # Shortcuts=0 would strip the PATH entry and the Start Menu items instead of
    # setting them.
    param($Target, $Installer)

    $log = Join-Path $InstallDir "python-$($Target.RegTag).install.log"

    if ($Target.Type -eq 'msi') {
        $a = @('/i', "`"$($Installer.FullName)`"", '/qn', 'ALLUSERS=1', '/l*v', "`"$log`"",
               "TARGETDIR=`"$($Target.Dir)`"", 'ADDLOCAL=ALL')
        Invoke-Exe -FilePath 'msiexec.exe' -Arguments $a -Label "msiexec $($Installer.Name)"
    }
    else {
        $a = @('/quiet', 'InstallAllUsers=1', 'Include_pip=1', '/log', "`"$log`"",
               "TargetDir=$($Target.Dir)", 'PrependPath=0', 'Include_launcher=1',
               'Include_test=0', 'AssociateFiles=0', 'Shortcuts=0')
        Invoke-Exe -FilePath $Installer.FullName -Arguments $a -Label $Installer.Name
    }
    Write-Note "    installer log: $log"
}

function Wait-ForPython {
    # The Python bundle is a Burn package: it hands off to an engine process, so
    # Start-Process -Wait can return before the files are on disk. Poll instead
    # of checking once.
    param($Target, [int]$TimeoutSeconds = 300)
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    do {
        $r = Find-ExistingPython -Target $Target -Quiet
        if ($r.Status -eq 'ok') { return $r }
        Start-Sleep -Seconds 3
    } while ((Get-Date) -lt $deadline)
    return $r
}

function Install-Wheel {
    param([string]$PythonExe, [string]$Wheel, [string]$Label)
    # pip writes deprecation notices to stderr; don't let that abort the script
    $ErrorActionPreference = 'Continue'
    & $PythonExe -m pip --version *> $null
    if ($LASTEXITCODE -ne 0) {
        Write-Note "bootstrapping pip for $Label"
        & $PythonExe -m ensurepip *> $null
    }
    Write-Note "installing $([System.IO.Path]::GetFileName($Wheel)) into $Label"
    & $PythonExe -m pip install --no-index --no-deps --force-reinstall `
        --disable-pip-version-check "$Wheel"
    if ($LASTEXITCODE -ne 0) { throw "pip failed for $Wheel ($Label)" }
}

function Test-PyModule {
    param([string]$PythonExe, [string]$Module, [string]$Label)
    $ErrorActionPreference = 'Continue'
    $out = & $PythonExe -c "import $Module; print($Module.__file__)" 2>&1
    if ($LASTEXITCODE -eq 0) { Write-Note "    $Label : import $Module OK" ; return $true }
    Write-Problem "    $Label : import $Module FAILED -> $out"
    return $false
}

function Register-Dll {
    param([string]$DllPath, [string]$Bitness)
    if (-not (Test-Path $DllPath)) { return $false }
    $regsvr = if ($Bitness -eq 'x64') { "$env:WINDIR\System32\regsvr32.exe" }
              else                    { "$env:WINDIR\SysWOW64\regsvr32.exe" }
    if (-not (Test-Path $regsvr)) { $regsvr = "$env:WINDIR\System32\regsvr32.exe" }
    Invoke-Exe -FilePath $regsvr -Arguments @('/s', "`"$DllPath`"") `
        -Label "registering $([System.IO.Path]::GetFileName($DllPath)) ($Bitness)" -NonFatal
    return $true
}

function Install-Workspace {
    # Two ways to get a layout in, and they are not equivalent:
    #
    #   .reg  - imported into HKCU\Software\Microsoft\Windbg, which is where
    #           WinDBG keeps its base workspace. Loaded automatically at every
    #           start, silently. Nothing has to pass -WF.
    #
    #   .WEW  - a workspace file, loaded with -WF. WinDBG shows a Security
    #           Warning ("workspaces can execute arbitrary executables") EVERY
    #           time one is loaded from a file. There is no switch to suppress
    #           it, so this is the fallback, not the default.
    #
    # Returns @{ Mode = 'registry' | 'file' | 'none'; Path = <what was used> }.
    $reg = Get-ChildItem $InstallDir -Filter '*.reg' -File -ErrorAction SilentlyContinue |
           Select-Object -First 1
    if ($reg) {
        Write-Step "importing WinDBG workspace from $($reg.Name)"
        # reg.exe writes to the hive of the user running it - this script, i.e.
        # the elevated account. Debug as the same account you installed as.
        Invoke-Exe -FilePath "$env:WINDIR\System32\reg.exe" `
            -Arguments @('import', "`"$($reg.FullName)`"") `
            -Label "reg import $($reg.Name)" -NonFatal
        Write-Note "    imported into HKCU\Software\Microsoft\Windbg for $env:USERNAME"
        Write-Note '    loads automatically at WinDBG start - no -WF, no Security Warning'
        # A .WEW left on disk by an earlier run keeps the Security Warning
        # alive: attach-process.ps1 falls back to it, and anything still
        # passing -WF finds it. Move it out of the way.
        foreach ($stale in @("C:\osed-workspace.WEW", $env:MONA_WEW)) {
            if ($stale -and (Test-Path $stale)) {
                Backup-File $stale
                Write-Note "    retired stale workspace file $stale"
            }
        }
        return @{ Mode = 'registry'; Path = $reg.Name }
    }

    $wew = Get-ChildItem $InstallDir -Filter '*.wew' -File -ErrorAction SilentlyContinue |
           Select-Object -First 1
    if (-not $wew) {
        Write-Note 'no workspace in the payload - skipping (it is optional)'
        return @{ Mode = 'none'; Path = $null }
    }
    $target = if ($env:MONA_WEW) { $env:MONA_WEW } else { "C:\$($wew.Name)" }
    Write-Step "installing WinDBG workspace to $target"
    $parent = Split-Path $target -Parent
    if ($parent -and -not (Test-Path $parent)) {
        New-Item -ItemType Directory -Path $parent -Force | Out-Null
    }
    # WinDBG writes the workspace back on exit, so never clobber an existing one
    Backup-File $target
    Copy-Item $wew.FullName $target -Force
    Write-Problem '    a .WEW is loaded with -WF, so WinDBG will show its Security Warning'
    Write-Problem '    on every launch. Ship a .reg in workspace/ instead - see the README.'
    return @{ Mode = 'file'; Path = $target }
}

function Export-Workspace {
    # Capture the layout currently in the registry so it can be committed to
    # workspace/ and imported on the next VM with no dialog at all.
    param([string]$Destination)
    $key = 'HKCU\Software\Microsoft\Windbg'
    if (-not (Test-Path "HKCU:\Software\Microsoft\Windbg")) {
        Write-Problem 'nothing to export - WinDBG has no saved workspace yet'
        return $false
    }
    Invoke-Exe -FilePath "$env:WINDIR\System32\reg.exe" `
        -Arguments @('export', "`"$key`"", "`"$Destination`"", '/y') `
        -Label "reg export -> $Destination" -NonFatal
    return (Test-Path $Destination)
}

function Set-MonaConfig {
    param([string]$Ini, [hashtable]$Settings)

    $lines = @()
    if (Test-Path $Ini) {
        $lines = @(Get-Content $Ini)
    } else {
        $lines = @(
            '# -----------------------------------------------#',
            '# mona.py configuration file                      #',
            '# Corelan Consulting bv - https://www.corelan.be  #',
            '# -----------------------------------------------#'
        )
    }

    foreach ($key in @($Settings.Keys)) {
        $value = $Settings[$key]
        $found = $false
        for ($i = 0; $i -lt $lines.Count; $i++) {
            $line = $lines[$i]
            if (-not $line -or $line.TrimStart().StartsWith('#')) { continue }
            if (($line.Split('=', 2)[0]).Trim() -ieq $key) {
                $lines[$i] = "$key=$value"
                $found = $true
            }
        }
        if (-not $found) { $lines += "$key=$value" }
        Write-Note "    $key=$value"
    }

    Set-Content -Path $Ini -Value $lines -Encoding ASCII
    Write-Note "    written to $Ini"
}

function New-WinDbgShortcut {
    param([string]$Path, [string]$Target, [string]$Arguments, [string]$WorkingDirectory)
    $shell = New-Object -ComObject WScript.Shell
    $lnk = $shell.CreateShortcut($Path)
    $lnk.TargetPath         = $Target
    $lnk.Arguments          = $Arguments
    $lnk.WorkingDirectory   = $WorkingDirectory
    $lnk.IconLocation       = "$Target,0"
    $lnk.Description        = 'WinDBG with pykd-ext + mona v3'
    $lnk.Save()
    # flip the "run as administrator" bit in the .lnk header - WinDBG needs it
    # to attach to processes, and there is no COM property for this
    $bytes = [System.IO.File]::ReadAllBytes($Path)
    $bytes[0x15] = $bytes[0x15] -bor 0x20
    [System.IO.File]::WriteAllBytes($Path, $bytes)
}

function Write-Launchers {
    # One .bat per interpreter next to windbg.exe, plus a desktop shortcut you
    # can right-click > Pin to taskbar. Both carry the same -WF / -c payload.
    param($Installed, $DbgRoot, $Mona, $WorkFolder, $Wew)

    if (-not $DbgRoot) { Write-Problem 'no WinDBG install - skipping launchers'; return }
    Write-Step 'writing WinDBG launchers (batch files + desktop shortcuts)'
    $desktop = [Environment]::GetFolderPath('Desktop')
    if (-not $desktop -or -not (Test-Path $desktop)) {
        Write-Problem "    desktop folder not found - batch files only"
    }

    foreach ($t in $Installed) {
        $archDir = Join-Path $DbgRoot $t.Bitness
        if (-not (Test-Path $archDir)) {
            Write-Note "    no $($t.Bitness) debugger under $DbgRoot - skipping $($t.Label)"
            continue
        }
        $tag = if ($t.Selector -like '-2*') { 'py2' } else { 'py3' }

        # Deliberately just load + alias. The working folder comes from mona.ini,
        # because a "!mona ..." call here would not be alias-substituted yet.
        $cmd = "!load pykd; as !mona !py $($t.Selector) $Mona\mona.py"
        $wf = ''
        if ($Wew) { $wf = "-WF `"$Wew`" " }

        # in a .bat, %p must be written %%p or cmd.exe eats it before WinDBG sees it
        $batCmd = $cmd.Replace('%p', '%%p')
        $bat = Join-Path $archDir "windbg-mona-$tag.bat"

        # set "VAR=value" quoting: the interpreter can live under Program Files.
        # PYTHONHOME is deliberately NOT set - pykd-ext resolves each interpreter
        # through its own registry key, and a hard PYTHONHOME would point the
        # other interpreter at the wrong stdlib.
        $body = @"
@echo off
REM WinDBG ($($t.Bitness)) + pykd-ext + mona v3 on $($t.Label) at $($t.Dir)
setlocal
set "PATH=$($t.Dir);$($t.Dir)\Scripts;%PATH%"
windbg.exe -hd $($wf)-c "$batCmd" %*
endlocal
"@
        Set-Content -Path $bat -Value $body -Encoding ASCII
        Write-Note "    $bat"

        if ($desktop -and (Test-Path $desktop)) {
            $lnk = Join-Path $desktop "WinDBG $($t.Bitness) mona3 ($tag).lnk"
            try {
                New-WinDbgShortcut -Path $lnk `
                    -Target (Join-Path $archDir 'windbg.exe') `
                    -Arguments "$($wf)-c `"$cmd`"" `
                    -WorkingDirectory $archDir
                Write-Note "    $lnk  (right-click > Pin to taskbar)"
            }
            catch {
                Write-Problem "    could not create $lnk -> $_"
            }
        }
    }
}

function Show-Summary {
    param($Installed, $Mona, [bool]$Ok, $Wew, $WorkFolder, $Workspace)

    $def = $Installed | Where-Object { $_.Selector -like '-3*' } | Select-Object -First 1
    if (-not $def) { $def = $Installed[0] }

    Write-Host ''
    Write-Step 'done'
    Write-Host ''
    Write-Host 'Interpreters:' -ForegroundColor Cyan
    foreach ($t in $Installed) {
        Write-Host "    $($t.Label)  v$($t.FoundVersion)  $($t.Dir)"
    }
    Write-Host ''
    Write-Host 'Paths:' -ForegroundColor Cyan
    Write-Host "    mona.ini       $Mona\mona.ini"
    Write-Host "    mona output    $WorkFolder\<process name>   (created on first write)"
    if ($Workspace -and $Workspace.Mode -eq 'registry') {
        Write-Host "    workspace      registry (imported from $($Workspace.Path))"
    } elseif ($Wew) {
        Write-Host "    workspace      $Wew   (loaded with -WF; shows a Security Warning each time)"
    }
    if (Test-Path (Join-Path $Mona 'attach-process.ps1')) {
        Write-Host ''
        Write-Host 'Attach to a target:' -ForegroundColor Cyan
        Write-Host "    $Mona\attach-process.ps1 -process-name <name>"
        Write-Host "    $Mona\attach-process.ps1 -service-name <svc> -process-name <name> -commands 'bp mod!func'"
    }
    Write-Host ''
    Write-Host 'Pin the launcher: Desktop > "WinDBG x86 mona3 (py3)" > right-click > Pin to taskbar' -ForegroundColor Cyan
    Write-Host ''
    Write-Host 'Run mona in WinDBG classic / WinDBGX:' -ForegroundColor Cyan
    Write-Host '    !load pykd'
    foreach ($t in $Installed) {
        Write-Host "    !py $($t.Selector) $Mona\mona.py            # $($t.Label)"
    }
    Write-Host ''
    Write-Host 'Make it an alias (or use the generated windbg-mona-py3.bat):' -ForegroundColor Cyan
    Write-Host "    as !mona !py $($def.Selector) $Mona\mona.py"
    Write-Host ''
    Write-Host 'WinDBGX: File > Settings > Debugging settings > Startup, paste:' -ForegroundColor Cyan
    Write-Host '    !load pykd'
    Write-Host "    as !mona !py $($def.Selector) $Mona\mona.py"
    Write-Host ''
    Write-Host 'If something misbehaves:' -ForegroundColor Cyan
    Write-Host '    !pykd.info                          # which pykd-ext + which pythons it sees'
    Write-Host '    !mona config -get workingfolder     # should echo the path above'
    Write-Host "    regsvr32 `"${env:ProgramFiles(x86)}\Common Files\Microsoft Shared\VC\msdia140.dll`""
    Write-Host '    open a NEW terminal so the updated PATH is picked up'
    if (-not $Ok) {
        Write-Problem 'at least one interpreter could not import pykd - check the output above'
    }
}

function Set-PathEntries {
    param([string[]]$Entries)
    $current = ([Environment]::GetEnvironmentVariable('Path','Machine') -split ';') |
               Where-Object { $_ -and $_.Trim() }
    $norm    = $Entries | ForEach-Object { $_.TrimEnd('\').ToLower() }
    $kept    = $current | Where-Object { $norm -notcontains $_.TrimEnd('\').ToLower() }
    # a replaced interpreter leaves its own PATH entries behind, pointing nowhere
    $stale   = @($kept | Where-Object { $_ -match 'python' -and -not (Test-Path $_) })
    foreach ($s in $stale) { Write-Note "    pruning dead entry $s" }
    $kept    = $kept | Where-Object { $stale -notcontains $_ }
    $new     = (@($Entries) + @($kept)) -join ';'
    [Environment]::SetEnvironmentVariable('Path', $new, 'Machine')
    $env:Path = $new
}

# ------------------------------------------------------------------- start --
$ScriptVersion = 'v2.1 - 32-bit only, canonical paths (replaces any other 3.9/2.7)'

Write-Step "install-mona.ps1 $ScriptVersion"
Write-Note "running: $PSCommandPath"

if (-not (Test-Admin)) {
    throw 'This script must run from an elevated (Administrator) prompt.'
}

Write-Step "payload source: $ShareRoot"
if (-not (Test-Path $ShareRoot)) {
    throw "cannot reach $ShareRoot - is the RDP drive redirect active?"
}

Write-Step "copying payload to $InstallDir"
New-Item -ItemType Directory -Path $InstallDir -Force | Out-Null
Copy-Item -Path (Join-Path $ShareRoot '*') -Destination $InstallDir -Recurse -Force

$dbgRoot = Get-DebuggersRoot
if ($dbgRoot) { Write-Step "found WinDBG (classic) at $dbgRoot" } else { Write-Problem 'WinDBG (classic) not found - pykd.dll will only be installed for WinDBGX' }

# -- 1. retire the legacy (mona v2 / pykd 0.2.x) bits ------------------------
Write-Step 'backing up legacy pykd / mona files'
if ($dbgRoot) {
    foreach ($arch in @('x86')) {
        foreach ($leaf in @('winext\pykd.pyd', 'winext\pykd.dll', 'mona.py', 'windbglib.py')) {
            Backup-File (Join-Path $dbgRoot "$arch\$leaf")
        }
    }
}

# -- 2. VC++ 2010 SP1 x86 runtime (needed by pykd-ext / DIA) -----------------
Enable-TrustedInstaller

$vc = Get-Payload -Include 'vc2010_runtime_redist_x86.exe'
if ($vc) {
    Write-Step 'installing VC++ 2010 SP1 redistributable (x86)'
    Invoke-Exe -FilePath $vc.FullName -Arguments @('/quiet','/norestart') `
        -Label 'vc2010_runtime_redist_x86.exe' -NonFatal
} else {
    Write-Problem 'vc2010_runtime_redist_x86.exe not in payload - skipping'
}

# -- 3. find or install the Python interpreters ------------------------------
$installed = @()

foreach ($t in $PyTargets) {
    $installer = Get-Payload -Include $t.Include -Exclude $t.Exclude
    $wheel     = Get-Payload -Include $t.Pykd

    # the payload defines the scope: no installer and no wheel means this row
    # is out of scope for this run
    if (-not $installer -and -not $wheel) {
        Write-Note "skipping $($t.Label) - nothing for it in the payload"
        continue
    }

    Write-Step "looking for $($t.Label) (want >= $($t.MinVersion) at $($t.Dir))"
    $found = Find-ExistingPython -Target $t
    $atHome = ($found.Status -eq 'ok' -and $found.Info.Dir -ieq $t.Dir.TrimEnd('\'))

    if ($atHome) {
        Write-Note "    already correct: v$($found.Info.Version), $($found.Info.Bits)-bit, $($found.Info.Dir)"
        Write-Note '    leaving it exactly as it is - no installer run'
    }
    else {
        if ($found.Status -eq 'ok') {
            Write-Note "    found v$($found.Info.Version) at $($found.Info.Dir) - usable, but not at $($t.Dir)"
        } elseif ($found.Status -eq 'old') {
            Write-Note "    found v$($found.Info.Version) at $($found.Info.Dir) - older than $($t.MinVersion)"
        } else {
            Write-Note '    nothing suitable registered'
        }

        if ($NoUninstall -and $found.Status -eq 'ok') {
            Write-Problem "    MONA_NO_UNINSTALL=1 - keeping it at $($found.Info.Dir)"
        }
        else {
            if (-not $NoUninstall) {
                Remove-PythonFamily -NamePattern $t.Family -Label $t.Label

                # if an uninstall was refused or failed, use what survived rather
                # than registering a second interpreter of the same line
                $survivor = Find-ExistingPython -Target $t -Quiet
                if ($survivor.Status -eq 'ok') {
                    Write-Problem "    uninstall left v$($survivor.Info.Version) at $($survivor.Info.Dir) - using it in place"
                    $found = $survivor
                    $t.Dir = $survivor.Info.Dir
                }
            } else {
                Write-Problem '    MONA_NO_UNINSTALL=1 - installing without removing anything first'
            }

            if ($found.Status -ne 'ok' -or -not ($found.Info.Dir -ieq $t.Dir.TrimEnd('\'))) {
                if (-not $installer) {
                    Write-Problem '    no installer in the payload - skipping its packages'
                    continue
                }
                Write-Step "installing $($t.Label) to $($t.Dir)"
                Install-Python -Target $t -Installer $installer
                $found = Wait-ForPython -Target $t
                if ($found.Status -ne 'ok') {
                    Write-Problem '    install produced no usable interpreter - check the log above'
                    continue
                }
                Write-Note "    now v$($found.Info.Version), $($found.Info.Bits)-bit, $($found.Info.Dir)"
                if ($found.Info.Dir -ine $t.Dir.TrimEnd('\')) {
                    Write-Problem "    installer ignored TargetDir - it landed in $($found.Info.Dir), continuing with that"
                }
            }
        }
    }

    # everything downstream follows the real location
    $t.Dir = $found.Info.Dir
    $t | Add-Member -NotePropertyName Exe          -NotePropertyValue $found.Info.Exe     -Force
    $t | Add-Member -NotePropertyName FoundVersion -NotePropertyValue $found.Info.Version -Force

    if ($wheel) { Install-Wheel -PythonExe $t.Exe -Wheel $wheel.FullName -Label $t.Label }
    else { Write-Problem "    no pykd wheel matching $($t.Pykd) - $($t.Label) will not work with mona" }

    $ks = Get-Payload -Include $t.Keystone
    if ($ks) { Install-Wheel -PythonExe $t.Exe -Wheel $ks.FullName -Label $t.Label }
    else { Write-Note "    no keystone wheel for $($t.Label) - assembly support will be limited" }

    $installed += $t
}

if (-not $installed) { throw 'no usable Python interpreter found or installed - nothing else to do' }

# -- 4. pykd-ext bootstrapper (pykd.dll) -------------------------------------
# WinDBG classic finds it in <Debuggers>\<arch>\winext, WinDBGX in
# %LOCALAPPDATA%\DBG\EngineExtensions(32). Install to both.
Write-Step 'installing pykd-ext bootstrapper (pykd.dll)'

$profileRoots = @()
$profileRoots += $env:LOCALAPPDATA
Get-ChildItem 'C:\Users' -Directory -ErrorAction SilentlyContinue |
    Where-Object { @('Public','Default','Default User','All Users') -notcontains $_.Name } |
    ForEach-Object { $profileRoots += (Join-Path $_.FullName 'AppData\Local') }
$profileRoots = $profileRoots | Where-Object { $_ -and (Test-Path (Split-Path $_ -Parent)) } |
                Select-Object -Unique

foreach ($arch in @('x86')) {
    $zip = Get-Payload -Include "pykd-ext-*-$arch.zip"
    if (-not $zip) { Write-Note "no pykd-ext $arch zip in payload - skipping"; continue }

    $extract = Join-Path $InstallDir "pykd-ext-$arch"
    Expand-Zip -ZipPath $zip.FullName -Destination $extract
    $dll = Get-ChildItem $extract -Filter 'pykd.dll' -Recurse -File | Select-Object -First 1
    if (-not $dll) { Write-Problem "pykd.dll not found inside $($zip.Name)"; continue }

    $targets = @()
    if ($dbgRoot) { $targets += (Join-Path $dbgRoot "$arch\winext") }
    $engineLeaf = if ($arch -eq 'x86') { 'DBG\EngineExtensions32' } else { 'DBG\EngineExtensions' }
    foreach ($root in $profileRoots) { $targets += (Join-Path $root $engineLeaf) }

    foreach ($dest in $targets) {
        New-Item -ItemType Directory -Path $dest -Force | Out-Null
        $destDll = Join-Path $dest 'pykd.dll'
        if ((Test-Path $destDll) -and ($dest -notlike "*winext")) { Backup-File $destDll }
        Copy-Item $dll.FullName $destDll -Force
        Write-Note "    $destDll"
    }
}

# -- 5. msdia140.dll (symbol / DIA support) ----------------------------------
# Ships inside the pykd wheel; replaces the old msdia90.dll from VC++ 2008.
Write-Step 'registering msdia140.dll'
foreach ($t in $installed) {
    $src = Get-ChildItem (Join-Path $t.Dir 'Lib\site-packages\pykd') -Filter 'msdia140.dll' `
               -File -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $src) { Write-Note "    no msdia140.dll under $($t.Dir) - skipping"; continue }

    $shared = "$ProgFiles32\Common Files\Microsoft Shared\VC"

    New-Item -ItemType Directory -Path $shared -Force | Out-Null
    $dest = Join-Path $shared 'msdia140.dll'
    Copy-Item $src.FullName $dest -Force
    Register-Dll -DllPath $dest -Bitness $t.Bitness | Out-Null
}
# best effort, these help with older symbol formats if present
Register-Dll -DllPath "$ProgFiles32\Windows Kits\10\App Certification Kit\msdia120.dll" -Bitness 'x86' | Out-Null

# -- 6. mona v3 files --------------------------------------------------------
Write-Step "installing mona v3 to $MonaDir"
New-Item -ItemType Directory -Path $MonaDir -Force | Out-Null
foreach ($name in @('mona.py','windbglib.py')) {
    $f = Get-Payload -Include $name
    if (-not $f) { throw "$name is missing from the payload" }
    if ((Get-Content $f.FullName -TotalCount 5) -match '<!DOCTYPE|<html') {
        throw "$name looks like an HTML page, not Python source - re-download it"
    }
    Copy-Item $f.FullName (Join-Path $MonaDir $name) -Force
    Write-Note "    $MonaDir\$name"
    # convenience copies so '!py mona.py' also works from the debugger folders
    if ($dbgRoot) {
        foreach ($arch in @('x86')) {
            $archDir = Join-Path $dbgRoot $arch
            if (Test-Path $archDir) { Copy-Item $f.FullName (Join-Path $archDir $name) -Force }
        }
    }
}

# attach-process.ps1 is optional - only present if it was staged
$attach = Get-Payload -Include 'attach-process.ps1'
if ($attach) {
    Copy-Item $attach.FullName (Join-Path $MonaDir 'attach-process.ps1') -Force
    Write-Note "    $MonaDir\attach-process.ps1"
} else {
    Write-Note '    no attach-process.ps1 in the payload - skipping (optional)'
}

# -- 7. PATH -----------------------------------------------------------------
# pykd-ext picks the interpreter via !py -<ver>, so PATH order is only about
# what plain 'python' means in a shell. Python 3 first unless asked otherwise.
Write-Step 'updating machine PATH'
$ordered = if ($Py2First) {
    @($installed | Where-Object { $_.Selector -like '-2*' }) +
    @($installed | Where-Object { $_.Selector -like '-3*' })
} else {
    @($installed | Where-Object { $_.Selector -like '-3*' }) +
    @($installed | Where-Object { $_.Selector -like '-2*' })
}
$pathEntries = @()
foreach ($t in $ordered) { $pathEntries += $t.Dir; $pathEntries += (Join-Path $t.Dir 'Scripts') }
Set-PathEntries -Entries $pathEntries
Write-Note "    $($pathEntries -join ';')"

# -- 8. workspace, mona working folders, launchers ---------------------------
$workFolder = Join-Path $MonaDir 'workingfolders'
New-Item -ItemType Directory -Path $workFolder -Force | Out-Null
Write-Step 'configuring mona working folder'
Set-MonaConfig -Ini (Join-Path $MonaDir 'mona.ini') -Settings @{ workingfolder = "$workFolder\%p" }
$ws = Install-Workspace
# only a file workspace needs -WF; a registry one loads by itself
$wewInstalled = if ($ws.Mode -eq 'file') { $ws.Path } else { $null }
Write-Launchers -Installed $installed -DbgRoot $dbgRoot -Mona $MonaDir -WorkFolder $workFolder -Wew $wewInstalled

# MONA_EXPORT_WORKSPACE=1 writes the layout now in the registry back to the
# share, ready to commit to workspace/ so the next VM imports it silently
if ($env:MONA_EXPORT_WORKSPACE -eq '1') {
    Write-Step 'exporting the current WinDBG workspace'
    $dest = Join-Path $ShareRoot 'osed-workspace.reg'
    if (Export-Workspace -Destination $dest) {
        Write-Note "    $dest"
        Write-Note '    commit it as workspace/osed-workspace.reg'
    }
}

# -- 9. verify ---------------------------------------------------------------
Write-Step 'verifying interpreters'
$ok = $true
foreach ($t in $installed) {
    Write-Note "$($t.Label) v$($t.FoundVersion) -> $($t.Exe)"
    if (-not (Test-PyModule -PythonExe $t.Exe -Module 'pykd' -Label $t.Label)) { $ok = $false }
    Test-PyModule -PythonExe $t.Exe -Module 'keystone' -Label $t.Label | Out-Null
}

# -- done --------------------------------------------------------------------
Show-Summary -Installed $installed -Mona $MonaDir -Ok $ok -Wew $wewInstalled -WorkFolder $workFolder -Workspace $ws
