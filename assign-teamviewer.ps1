#Requires -Version 5.1
<#
.SYNOPSIS
    assign-teamviewer.ps1 - n-sight task: assigns the local TeamViewer host to its device group with the assignment ID from the registry (or given on the command line). FAIL if the ID, TeamViewer or the assignment call is not OK.

.DESCRIPTION
    Reads the assignment ID from the registry value AssignmentID_<Target> under
    HKLM\SOFTWARE\iTFlows\TeamViewer (distributed by GPO). For devices without GPO
    (not domain joined) the ID can be given with -AssignmentId: the script then writes
    it to that registry value first and uses it from there. Finds TeamViewer.exe
    (directory of the TeamViewer service, then Program Files, then Program Files (x86)),
    makes sure the TeamViewer service is running and runs
    "TeamViewer.exe assignment --id <ID> --reassign --retries=3 --timeout=120".
    The task is meant for devices that are already assigned but hang, so the assignment
    is enforced again by default (--reassign). With -NewAssign the call is made without
    --reassign (first assignment of a device); TeamViewer then rejects an assignment with
    an unchanged ID. OK only if the call returns 0. Only the result of the call is
    checked, not whether the device shows up in the right group.
    The assignment ID is never printed in full (it is visible in the task parameters in
    n-sight, though). The local TeamViewer ID is shown for
    reference (registry value ClientID, "unknown" if it is not there). All values are
    fixed in the script (n-sight tasks have no config file).

.PARAMETER Target
    Optional. Name suffix of the registry value that holds the ID (AssignmentID_<Target>),
    for example Clients, Server. Letters, digits, "-" and "_". Default: Clients

.PARAMETER AssignmentId
    Optional. Assignment ID for devices without GPO. It is written to the registry value
    AssignmentID_<Target> (key is created if needed, an existing value is overwritten) and
    then used for the assignment. Without this parameter the value must already be there.
    Allowed: letters, digits, "_", "=", "+", "/", "-" (8 to 512 characters, no "-" at the start)

.PARAMETER NewAssign
    Optional switch. Runs the call without --reassign (first assignment of a device).
    Default: off (--reassign is always added)

.NOTES
    Author:  flo.alt@it-flows.de
    Version: 1.1.1
    Exit:    0 = OK, 1001 = FAIL. Output is ASCII only and shown in the dashboard.
    Needs:   Windows PowerShell 5.1, runs as SYSTEM (n-sight)
#>
# Parameters are validated by hand below, so a wrong value ends as a normal FAIL
# with the usual output and not as a PowerShell error.
param(
    [string]$Target = '',
    [string]$AssignmentId = '',
    [switch]$NewAssign
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Everything that is not a declared parameter lands here (checked in Invoke-Check)
$UnknownArgs = @($args)

# Exit codes. FAIL is 1001 (PowerShell convention for n-sight checks).
$EXIT_OK   = 0
$EXIT_FAIL = 1001

# Fixed values (n-sight tasks have no config file)
$DEFAULT_TARGET     = 'Clients'
$REG_KEY            = 'SOFTWARE\iTFlows\TeamViewer'
$VALUE_PREFIX       = 'AssignmentID_'
$SERVICE_NAME       = 'TeamViewer'
$SERVICE_WAIT_SEC   = 30                 # wait for the service to be running
$ASSIGN_RETRIES     = 3                  # --retries of the assignment call
$ASSIGN_TIMEOUT_SEC = 120                # --timeout of the assignment call
$KILL_AFTER_SEC     = 150                # hard limit, then the process is killed

# Exit codes of "TeamViewer.exe assignment" that are documented by TeamViewer
$TV_ERRORS = @{
    1   = 'invalid command line arguments or invalid assignment ID (very old TeamViewer versions do not know the assignment command)'
    2   = 'signature verification error'
    3   = 'TeamViewer not installed'
    4   = 'assignment configuration could not be verified with the TeamViewer cloud'
    400 = 'invalid argument or invalid assignment ID'
    401 = 'TeamViewer service not running'
    402 = 'service version incompatible with the client'
    403 = 'device could not reach the TeamViewer cloud'
    404 = 'another assignment is already running'
    405 = 'assignment timed out'
    406 = 'assignment failed for unknown reasons'
    407 = 'access denied, administrator rights needed'
    408 = 'denied by policy (reassignment is denied while the policy is active)'
    409 = 'device already managed with the same assignment ID (run without -NewAssign to enforce it again)'
}

# Parameters shown on parameter errors
$USAGE = 'Parameters: [-Target NAME] [-AssignmentId ID] [-NewAssign]'
if ($Target -eq '') { $Target = $DEFAULT_TARGET }

# Output is buffered so the headline can be printed first.
$script:Headline = ''
$script:Details  = New-Object System.Collections.Generic.List[string]

# Replace every non-printable or non-ASCII character with "?" before printing
function Get-Safe([string]$Text) {
    return [regex]::Replace($Text, '[^\x20-\x7E]', '?')
}

# First output line, shown in the dashboard overview
function Set-Headline([string]$Text) {
    $script:Headline = Get-Safe $Text
}

# Add one line between headline and RESULT line
function Add-Detail([string]$Line) {
    $script:Details.Add((Get-Safe $Line))
}

# Print the buffered output.
# Order: headline, details, blank line, RESULT line, blank line, closing line.
function Show-Result([int]$Code, [string]$Label, [string]$Text) {
    if ($Code -eq $EXIT_OK) {
        $closing = 'Yeah, looks fantastic. Everything flows.'
    } else {
        $closing = 'Oh shit, what a mess!'
    }
    $head = $script:Headline
    if ([string]::IsNullOrEmpty($head)) { $head = Get-Safe $Text }
    Write-Output $head
    foreach ($line in $script:Details) { Write-Output $line }
    Write-Output ''
    Write-Output ("RESULT: {0} - {1}" -f $Label, (Get-Safe $Text))
    Write-Output ''
    Write-Output $closing
}

# Result of one check run. The check returns it, the caller prints it.
function New-Result([int]$Code, [string]$Label, [string]$Text) {
    return [pscustomobject]@{ Code = $Code; Label = $Label; Text = $Text }
}

# Result of one step inside the check (Ok, a value and a message for the FAIL text)
function New-Step([bool]$Ok, $Value, [string]$Message) {
    return [pscustomobject]@{ Ok = $Ok; Value = $Value; Message = $Message }
}

# Show only the start and the end of the assignment ID, never the whole ID
function Get-Masked([string]$Id) {
    if ($Id.Length -lt 16) { return '(hidden)' }
    return ($Id.Substring(0, 4) + '...' + $Id.Substring($Id.Length - 4))
}

# Read the assignment ID from the 64-bit registry view
function Get-AssignmentId([string]$ValueName) {
    $raw = $null
    $keyFound = $false
    $base = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, [Microsoft.Win32.RegistryView]::Registry64)
    try {
        $key = $base.OpenSubKey($REG_KEY)
        if ($null -ne $key) {
            $keyFound = $true
            try { $raw = $key.GetValue($ValueName, $null) } finally { $key.Close() }
        }
    } finally {
        $base.Close()
    }

    if (-not $keyFound) {
        return (New-Step $false $null ('Registry key HKLM\{0} not found (GPO not applied yet?)' -f $REG_KEY))
    }
    if ($null -eq $raw) {
        return (New-Step $false $null ('Registry value {0} not found under HKLM\{1}' -f $ValueName, $REG_KEY))
    }
    $id = ([string]$raw).Trim()
    if ($id -eq '') {
        return (New-Step $false $null ('Registry value {0} is empty' -f $ValueName))
    }
    # The ID ends up on a command line, so only the characters of an assignment ID are accepted
    if ($id -notmatch '^[A-Za-z0-9_=+/-]{8,512}$') {
        return (New-Step $false $null ('Registry value {0} does not look like an assignment ID' -f $ValueName))
    }
    return (New-Step $true $id '')
}

# Write the assignment ID given on the command line to the registry (64-bit view).
# Value is 'created', 'changed' or 'unchanged'. The key is created if it is missing.
function Set-AssignmentId([string]$ValueName, [string]$Id) {
    $base = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, [Microsoft.Win32.RegistryView]::Registry64)
    try {
        $key = $base.CreateSubKey($REG_KEY)
        if ($null -eq $key) {
            return (New-Step $false $null ('Registry key HKLM\{0} could not be created' -f $REG_KEY))
        }
        try {
            $old = $key.GetValue($ValueName, $null)
            $state = 'created'
            if ($null -ne $old) {
                if (([string]$old).Trim() -ceq $Id) { $state = 'unchanged' } else { $state = 'changed' }
            }
            if ($state -ne 'unchanged') {
                $key.SetValue($ValueName, $Id, [Microsoft.Win32.RegistryValueKind]::String)
            }
        } finally {
            $key.Close()
        }
    } catch {
        return (New-Step $false $null ('Registry value {0} could not be written: {1}' -f $ValueName, $_.Exception.Message))
    } finally {
        $base.Close()
    }
    return (New-Step $true $state '')
}

# Find TeamViewer.exe: first next to the service executable (works for any install
# location, also x86), then the usual Program Files folders.
function Get-TeamViewerExe {
    $candidates = New-Object System.Collections.Generic.List[string]

    $image = ''
    $base = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, [Microsoft.Win32.RegistryView]::Registry64)
    try {
        $svcKey = $base.OpenSubKey('SYSTEM\CurrentControlSet\Services\' + $SERVICE_NAME)
        if ($null -ne $svcKey) {
            try { $image = [string]$svcKey.GetValue('ImagePath', '') } finally { $svcKey.Close() }
        }
    } finally {
        $base.Close()
    }
    if ($image -match '^\s*"?(.+?\.exe)') {
        $dir = [System.IO.Path]::GetDirectoryName($Matches[1])
        if ($dir) { $candidates.Add((Join-Path $dir 'TeamViewer.exe')) }
    }

    foreach ($name in @('ProgramW6432', 'ProgramFiles', 'ProgramFiles(x86)')) {
        $pf = [Environment]::GetEnvironmentVariable($name)
        if ($pf) { $candidates.Add((Join-Path $pf 'TeamViewer\TeamViewer.exe')) }
    }

    foreach ($path in $candidates) {
        if (Test-Path -LiteralPath $path -PathType Leaf) { return (New-Step $true $path '') }
    }
    return (New-Step $false $null 'TeamViewer.exe not found (service path, Program Files, Program Files (x86))')
}

# File version of TeamViewer.exe for the output (information only, 'unknown' if not readable)
function Get-FileVersion([string]$Path) {
    try {
        $v = (Get-Item -LiteralPath $Path).VersionInfo.FileVersion
        if ([string]::IsNullOrWhiteSpace($v)) { return 'unknown' }
        return ([string]$v).Trim()
    } catch {
        return 'unknown'
    }
}

# Make sure the TeamViewer service is running (start it if needed)
function Confirm-Service {
    $svc = Get-Service -Name $SERVICE_NAME -ErrorAction SilentlyContinue
    if ($null -eq $svc) {
        return (New-Step $false $null ('Service {0} not found' -f $SERVICE_NAME))
    }
    if ($svc.Status -eq 'Running') {
        return (New-Step $true 'running' '')
    }
    try {
        Start-Service -Name $SERVICE_NAME
    } catch {
        return (New-Step $false $null ('Service {0} could not be started: {1}' -f $SERVICE_NAME, $_.Exception.Message))
    }
    $deadline = (Get-Date).AddSeconds($SERVICE_WAIT_SEC)
    $svc.Refresh()
    while ($svc.Status -ne 'Running' -and (Get-Date) -lt $deadline) {
        Start-Sleep -Seconds 1
        $svc.Refresh()
    }
    if ($svc.Status -ne 'Running') {
        return (New-Step $false $null ('Service {0} is not running after {1} seconds' -f $SERVICE_NAME, $SERVICE_WAIT_SEC))
    }
    # Give a freshly started service a moment before the assignment call
    Start-Sleep -Seconds 5
    return (New-Step $true 'started' '')
}

# Read the local TeamViewer ID for the output (information only, never a reason to fail).
# The registry stores it as a number; a 32-bit value can show up negative, so it is corrected.
# Returns 'unknown' if no value is found.
function Get-LocalTeamViewerId {
    $base = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, [Microsoft.Win32.RegistryView]::Registry64)
    try {
        foreach ($keyPath in @('SOFTWARE\TeamViewer', 'SOFTWARE\WOW6432Node\TeamViewer')) {
            $key = $base.OpenSubKey($keyPath)
            if ($null -eq $key) { continue }
            try {
                foreach ($name in @('ClientID_64', 'ClientID')) {
                    $raw = $key.GetValue($name, $null)
                    if ($null -eq $raw) { continue }
                    $num = 0L
                    if (-not [long]::TryParse(([string]$raw), [ref]$num)) { continue }
                    if ($num -lt 0 -and $raw -is [int]) { $num = $num + 4294967296 }
                    if ($num -gt 0) { return $num.ToString() }
                }
            } finally {
                $key.Close()
            }
        }
    } catch {
        return 'unknown'
    } finally {
        $base.Close()
    }
    return 'unknown'
}

# Run the assignment call and return its exit code (-1 = did not finish in time).
# TeamViewer's own output is not shown, only the exit code.
function Invoke-Assignment([string]$Exe, [string]$Id, [bool]$Enforce) {
    $argLine = 'assignment --id {0} --retries={1} --timeout={2}' -f $Id, $ASSIGN_RETRIES, $ASSIGN_TIMEOUT_SEC
    if ($Enforce) { $argLine += ' --reassign' }

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName               = $Exe
    $psi.Arguments              = $argLine
    $psi.UseShellExecute        = $false
    $psi.CreateNoWindow         = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError  = $true

    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    try {
        [void]$proc.Start()
        # Read the streams in the background so a full pipe can never block the process
        $outTask = $proc.StandardOutput.ReadToEndAsync()
        $errTask = $proc.StandardError.ReadToEndAsync()
        if (-not $proc.WaitForExit($KILL_AFTER_SEC * 1000)) {
            # Hung: kill the process and everything it started
            & taskkill.exe /T /F /PID $proc.Id | Out-Null
            return -1
        }
        return $proc.ExitCode
    } finally {
        $proc.Dispose()
    }
}

# The check itself
function Invoke-Check {
    Add-Detail 'TASK: assign-teamviewer'

    # --- Parameters ---
    if ($UnknownArgs.Count -gt 0) {
        Add-Detail $USAGE
        return (New-Result $EXIT_FAIL 'FAIL' ('Unknown parameter: ' + (Get-Safe ([string]$UnknownArgs[0]))))
    }
    if ($Target -notmatch '^[A-Za-z0-9_-]{1,40}$') {
        Add-Detail $USAGE
        return (New-Result $EXIT_FAIL 'FAIL' 'Parameter -Target may only contain letters, digits, "-" and "_" (max 40 characters)')
    }

    # The ID is also written to the registry, so it is checked strictly (letters or digits first)
    if ($AssignmentId -ne '' -and $AssignmentId -notmatch '^[A-Za-z0-9][A-Za-z0-9_=+/-]{7,511}$') {
        Add-Detail $USAGE
        return (New-Result $EXIT_FAIL 'FAIL' 'Parameter -AssignmentId does not look like an assignment ID')
    }

    $valueName = $VALUE_PREFIX + $Target
    $reassignText = 'yes'
    if ($NewAssign) { $reassignText = 'no (-NewAssign)' }
    Add-Detail ('Target: ' + $Target)
    Add-Detail ('Registry value: HKLM\{0}\{1}' -f $REG_KEY, $valueName)
    Add-Detail ('Reassign: ' + $reassignText)

    # --- Checks ---
    # Without GPO: write the ID from the command line first, then read it back like always
    if ($AssignmentId -ne '') {
        $setStep = Set-AssignmentId $valueName $AssignmentId
        if (-not $setStep.Ok) { return (New-Result $EXIT_FAIL 'FAIL' $setStep.Message) }
        Add-Detail ('Registry value set from -AssignmentId: ' + $setStep.Value)
    }
    $idStep = Get-AssignmentId $valueName
    if (-not $idStep.Ok) { return (New-Result $EXIT_FAIL 'FAIL' $idStep.Message) }
    $id = [string]$idStep.Value
    Add-Detail ('Assignment ID: {0} (length {1})' -f (Get-Masked $id), $id.Length)

    $exeStep = Get-TeamViewerExe
    if (-not $exeStep.Ok) { return (New-Result $EXIT_FAIL 'FAIL' $exeStep.Message) }
    Add-Detail ('TeamViewer.exe: ' + $exeStep.Value)
    Add-Detail ('TeamViewer version: ' + (Get-FileVersion ([string]$exeStep.Value)))

    $svcStep = Confirm-Service
    if (-not $svcStep.Ok) { return (New-Result $EXIT_FAIL 'FAIL' $svcStep.Message) }
    Add-Detail ('Service {0}: {1}' -f $SERVICE_NAME, $svcStep.Value)
    Add-Detail ('TeamViewer ID: ' + (Get-LocalTeamViewerId))

    $code = Invoke-Assignment ([string]$exeStep.Value) $id (-not [bool]$NewAssign)
    if ($code -eq -1) {
        Add-Detail ('Assignment call: no result after {0} seconds, process killed' -f $KILL_AFTER_SEC)
        return (New-Result $EXIT_FAIL 'FAIL' 'Assignment call did not finish in time')
    }

    $meaning = 'see TeamViewer documentation'
    if ($TV_ERRORS.ContainsKey($code)) { $meaning = $TV_ERRORS[$code] }
    if ($code -eq 0) { $meaning = 'success' }
    Add-Detail ('Assignment exit code: {0} ({1})' -f $code, $meaning)
    if ($code -ne 0) {
        return (New-Result $EXIT_FAIL 'FAIL' ('Assignment failed with TeamViewer exit code {0} ({1})' -f $code, $meaning))
    }

    Set-Headline ("Assigned to target '{0}' (ID {1})" -f $Target, (Get-Masked $id))
    return (New-Result $EXIT_OK 'OK' ("Device assigned (target '{0}')" -f $Target))
}

# --- Run ---
# The exit code is kept in a variable, exit is called once at the end.
$exitCode = $EXIT_FAIL
try {
    $result = Invoke-Check
    Show-Result $result.Code $result.Label $result.Text
    $exitCode = $result.Code
} catch {
    Add-Detail 'Unexpected error while checking'
    Show-Result $EXIT_FAIL 'FAIL' ('Unexpected error: ' + (Get-Safe $_.Exception.Message))
    $exitCode = $EXIT_FAIL
}
exit $exitCode
