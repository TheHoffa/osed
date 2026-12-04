<#
.SYNOPSIS
    Start a process or service, attach WinDBG to it, and bootstrap mona v3.

.DESCRIPTION
    Same command line as epi052's original attach-process.ps1, rewired for the
    mona v3 / pykd-ext setup that install-mona.ps1 produces:

      * finds windbg.exe instead of guessing it from the PowerShell process
        bitness (the original picks the wrong Program Files on 64-bit Windows
        whenever it is run from 32-bit PowerShell)
      * uses the workspace this setup installs (C:\osed-workspace.WEW) rather
        than the hardcoded c:\windbg_custom.wew
      * ALWAYS loads pykd and defines !mona before your own commands, so mona
        is there the moment the debugger breaks in
      * picks the interpreter explicitly (!py -3.9), because bare !py resolves
        to whichever Python pykd-ext calls default once two are registered

    Defaults assume the canonical layout: mona at C:\Tools\mona3\mona.py,
    workspace at C:\osed-workspace.WEW. Override any of it with the parameters
    below.

.PARAMETER commands
    WinDBG startup commands, separated by semicolons. Run after the mona
    bootstrap. Avoid double quotes inside this string - WinDBG's own
    command-line parser cannot nest them.

.PARAMETER service-name
    Service to start before attaching, and restart after WinDBG exits.

.PARAMETER process-name
    Process to attach to (required). A trailing .exe is ignored.

.PARAMETER path
    Executable to launch before attaching. Mutually exclusive with
    -service-name.

.PARAMETER Py2
    Bootstrap mona on Python 2.7 instead of 3.9.

.PARAMETER NoMona
    Skip the mona bootstrap entirely - behaves like the original script.

.PARAMETER Workspace
    Default 'auto': use the base workspace WinDBG keeps in the registry if one
    is there (it loads at startup by itself), otherwise fall back to
    C:\osed-workspace.WEW. Pass a path to force a file, or '' for none.

    Prefer the registry one. A workspace loaded from a FILE makes WinDBG show
    "You should only open workspaces from trustworthy sources..." on every
    single launch, and there is no switch to suppress it.

    A workspace also records the process WinDBG was attached to when it was
    saved, and reattaches to it on load - so one saved during a live session
    will drop the attach this script just made and leave "Debuggee not
    connected" in the status bar. Save workspaces with nothing attached. This
    script passes -Q so it never re-saves one itself.

.PARAMETER MonaPath
    mona.py to bootstrap. Default C:\Tools\mona3\mona.py.

.PARAMETER WinDbg
    windbg.exe to run. Default: discovered from the installed Windows Kits.

.EXAMPLE
    .\attach-process.ps1 -process-name notepad

    Attach to notepad with mona loaded and running (-g), nothing else.

.EXAMPLE
    .\attach-process.ps1 -service-name fastbackserver -process-name fastbackserver -commands 'bp fastbackserver!recvfrom'

    Start the service, attach, load mona, then set the breakpoint.

.EXAMPLE
    .\attach-process.ps1 -path C:\Tools\syncbreeze\syncbrs.exe -process-name syncbrs -Py2

    Launch the binary, attach, bootstrap mona on Python 2.7.
#>
[CmdletBinding()]
param (
    [Parameter()]
    [ValidateNotNullOrEmpty()]
    [string]
    $commands,

    [Parameter()]
    [switch]
    $Py2,

    [Parameter()]
    [switch]
    $NoMona,

    [Parameter()]
    [AllowEmptyString()]
    [string]
    $Workspace = 'auto',

    [Parameter()]
    [string]
    $MonaPath = 'C:\Tools\mona3\mona.py',

    [Parameter()]
    [string]
    $WinDbg
)

DynamicParam {
    # Kept verbatim from the original so the command line stays identical:
    # -service-name / -process-name / -path cannot be declared as ordinary
    # parameters because of the hyphen inside the name.
    $svc_param = 'service-name'

    $RuntimeParameterDictionary = New-Object System.Management.Automation.RuntimeDefinedParameterDictionary
    $AttributeCollection = New-Object System.Collections.ObjectModel.Collection[System.Attribute]
    $ParameterAttribute = New-Object System.Management.Automation.ParameterAttribute
    $AttributeCollection.Add($ParameterAttribute)

    # tab-completion over real service names; harmless if the query fails
    try {
        $svc_set = Get-Service -ErrorAction Stop | Select-Object -ExpandProperty Name
        if ($svc_set) {
            $AttributeCollection.Add((New-Object System.Management.Automation.ValidateSetAttribute($svc_set)))
        }
    } catch { }

    $RuntimeParameter = New-Object System.Management.Automation.RuntimeDefinedParameter($svc_param, [string], $AttributeCollection)
    $RuntimeParameterDictionary.Add($svc_param, $RuntimeParameter)

    $ps_param = 'process-name'
    $ps_attrs = New-Object System.Collections.ObjectModel.Collection[System.Attribute]
    $ps_attrs.Add((New-Object System.Management.Automation.ParameterAttribute))
    $ps_rtp = New-Object System.Management.Automation.RuntimeDefinedParameter($ps_param, [string], $ps_attrs)
    $RuntimeParameterDictionary.Add($ps_param, $ps_rtp)

    $name_param = 'path'
    $name_attrs = New-Object System.Collections.ObjectModel.Collection[System.Attribute]
    $name_attrs.Add((New-Object System.Management.Automation.ParameterAttribute))
    $name_rtp = New-Object System.Management.Automation.RuntimeDefinedParameter($name_param, [string], $name_attrs)
    $RuntimeParameterDictionary.Add($name_param, $name_rtp)

    return $RuntimeParameterDictionary
}

begin {
    function Find-WinDbg {
        # Probe for the file instead of inferring a path from bitness. The
        # Windows Kits land in "Program Files (x86)" on 64-bit Windows and in
        # "Program Files" on 32-bit Windows, and [IntPtr]::Size reports the
        # bitness of THIS PowerShell process, which is not the same question.
        $roots = @(
            "${env:ProgramFiles(x86)}\Windows Kits\10\Debuggers",
            "$env:ProgramFiles\Windows Kits\10\Debuggers",
            "${env:ProgramFiles(x86)}\Windows Kits\8.1\Debuggers",
            "$env:ProgramFiles\Windows Kits\8.1\Debuggers"
        )
        foreach ($root in $roots) {
            if (-not $root) { continue }
            $exe = Join-Path $root 'x86\windbg.exe'
            if (Test-Path $exe) { return $exe }
        }
        return $null
    }

    function Test-RegistryWorkspace {
        # WinDBG keeps its base workspace under HKCU\Software\Microsoft\Windbg
        # and loads it at startup on its own. If one is there, -WF is not only
        # unnecessary, it is harmful: loading a workspace from a file pops a
        # Security Warning every time, with no switch to suppress it.
        $base = 'HKCU:\Software\Microsoft\Windbg'
        if (-not (Test-Path $base)) { return $false }
        foreach ($k in (Get-ChildItem $base -ErrorAction SilentlyContinue)) {
            $hit = Get-ChildItem $k.PSPath -ErrorAction SilentlyContinue |
                   Where-Object { $_.PSChildName -like '*Workspace*' }
            if ($hit) { return $true }
        }
        return $false
    }

    $service_name = $PSBoundParameters[$svc_param]
    $path         = $PSBoundParameters[$name_param]
    $process_name = $PSBoundParameters[$ps_param]

    if (-not $process_name) {
        Write-Error 'Supply -process-name.' -ErrorAction Stop
    }
    # "syncbrs.exe" and "syncbrs" both mean the same process to Get-Process
    $process_name = $process_name -replace '\.exe$', ''

    if ($service_name -and $path) {
        Write-Error 'Cannot specify -service-name and -path arguments together.' -ErrorAction Stop
    }

    if (-not $WinDbg) { $WinDbg = Find-WinDbg }
    if (-not $WinDbg -or -not (Test-Path $WinDbg)) {
        Write-Error 'Could not find windbg.exe - pass -WinDbg <path>.' -ErrorAction Stop
    }

    $pathproc = $null
    if ($path) {
        if (-not (Test-Path $path)) {
            Write-Error "Supplied -path $path argument does not exist" -ErrorAction Stop
        }
        Write-Host "[+] Starting $path"
        $pathproc = Start-Process -FilePath $path -PassThru
        Start-Sleep -Milliseconds 500
    }

    if ($service_name) {
        $svc = Get-Service -Name $service_name
        if ($svc.Status -ne 'Running') {
            Write-Host "[+] Starting $service_name"
            Start-Service -Name $service_name
        }
    }
}

process {
    # Get-Process writes a non-terminating error and returns nothing for an
    # unknown name, so ask quietly and decide here.
    $process = @(Get-Process -Name $process_name -ErrorAction SilentlyContinue)

    if (-not $process) {
        if ($pathproc) {
            Write-Host "[-] Killing $($pathproc.ProcessName) ($($pathproc.Id))"
            Stop-Process -Id $pathproc.Id -Force -ErrorAction SilentlyContinue
        }
        Write-Error "Supplied -process-name $process_name not found" -ErrorAction Stop
    }

    if ($process.Count -gt 1) {
        Write-Host "[!] $($process.Count) processes named $process_name - attaching to PID $($process[0].Id)"
    }
    $target = $process[0]

    # ---- build the startup command ----------------------------------------
    # The mona bootstrap goes first so !mona exists for everything after it.
    #
    # Note what is NOT here: "!mona config -set workingfolder ...". WinDBG
    # parses a whole command line before running any of it, so an alias made by
    # "as" on that line is not substituted into the commands that follow - the
    # config call would be read as a call to a 'mona' extension and silently do
    # nothing. install-mona.ps1 writes that setting into mona.ini instead.
    $startup = @()
    if (-not $NoMona) {
        if (Test-Path $MonaPath) {
            $selector = if ($Py2) { '-2.7' } else { '-3.9' }
            $startup += '!load pykd'
            $startup += "as !mona !py $selector $MonaPath"
        }
        else {
            Write-Host "[!] $MonaPath not found - attaching without mona"
        }
    }
    if ($commands) {
        if ($commands -match '"') {
            Write-Host '[!] -commands contains a double quote; WinDBG cannot nest those - expect it to misparse'
        }
        $startup += $commands
    }

    # -hd matches the generated .bat launchers (no debug heap).
    # -Q means "never ask to save the workspace", and it is doing real work
    # here, not just silencing a dialog: a .WEW records the process WinDBG was
    # attached to when it was saved, and re-saving at the end of an attach
    # session would bake THIS process into it. The next run would then load the
    # workspace, try to reattach to that long-dead PID, and drop the session
    # you just made - "Debuggee not connected". Save the workspace only while
    # detached, by hand.
    $cmd_args = @('-hd', '-Q')

    if ($Workspace -eq 'auto') {
        if (Test-RegistryWorkspace) {
            # already in the registry - WinDBG loads it by itself, silently
            $Workspace = ''
        }
        elseif (Test-Path 'C:\osed-workspace.WEW') {
            $Workspace = 'C:\osed-workspace.WEW'
            Write-Host '[!] using a .WEW workspace - WinDBG will show its Security Warning.'
            Write-Host '[!] import a .reg instead to get rid of it for good (see the README).'
        }
        else { $Workspace = '' }
    }

    if ($Workspace) {
        if (Test-Path $Workspace) {
            $cmd_args += "-WF `"$Workspace`""
        }
        else {
            Write-Host "[!] workspace $Workspace not found - starting without it"
        }
    }

    $cmd_args += "-p $($target.Id)"

    if ($startup.Count -gt 0) {
        $cmd_args += "-c `"$($startup -join '; ')`""
    }
    # preserve the original behaviour: with no commands of your own, run on
    if (-not $commands) { $cmd_args += '-g' }

    $argline = $cmd_args -join ' '

    Write-Host "[+] Attaching to $process_name (PID $($target.Id))"
    Write-Host "[=] $WinDbg $argline"

    Start-Process -Wait -FilePath $WinDbg -Verb RunAs -ArgumentList $argline

    if ($service_name) {
        # bounded, unlike the original's unconditional Do/Until - a service
        # that cannot start used to spin here forever
        $tries = 0
        do {
            Restart-Service -Name $service_name -Force -ErrorAction SilentlyContinue
            $svc = Get-Service -Name $service_name
            if ($svc.Status -ne 'Running') {
                Write-Host "Waiting for service $service_name to start"
                Start-Sleep -Milliseconds 250
            }
            $tries++
        } until ($svc.Status -eq 'Running' -or $tries -ge 120)

        if ($svc.Status -eq 'Running') {
            Write-Host "[+] $service_name has been restarted"
        } else {
            Write-Host "[-] $service_name did not come back up - check it by hand"
        }
    }
}