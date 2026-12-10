#Requires -Version 5.1
<#
.SYNOPSIS
    check-teamviewer-version.ps1 - n-sight check: installed TeamViewer is FAIL if it is older than the current release for longer than the grace period.

.DESCRIPTION
    Reads the installed TeamViewer version (Host or Full Client) from the uninstall keys
    and compares it with the reference published as JSON (see -Url). The grace period
    starts when this check first finds the device outdated. The time is kept in the
    registry (HKLM\SOFTWARE\iTFlows\check-teamviewer-version) and is removed as soon as
    the device is current or TeamViewer is not installed. If the installed version changes
    while the device is still outdated, a new grace period starts.
    Not installed: OK. Current or newer: OK. Outdated within the grace period: OK with a
    note. Outdated after the grace period: FAIL.
    Reference not reachable (two attempts), incomplete or stale (older than 48 h): OK with a
    warning in the first line, the version is then not compared. Nothing is installed.

.PARAMETER GraceHours
    Optional. Whole hours between the first time this device is found outdated and FAIL.
    0 = FAIL immediately. Default: 24

.PARAMETER Url
    Optional. HTTPS address of the reference JSON.
    Default: https://www.it-flows.de/downloads/latest.json

.NOTES
    Author:  flo.alt@it-flows.de
    Version: 1.0.1
    Exit:    0 = OK, 1001 = FAIL. Output is ASCII only and shown in the dashboard.
    Needs:   Windows PowerShell 5.1, HTTPS access to the reference, write access to HKLM
             (n-sight runs it as SYSTEM).
#>
param(
    [string]$GraceHours = '',
    [string]$Url = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Anything that is not a declared parameter lands here (checked in Invoke-Check)
$UnknownArgs = @($args)

# Exit codes. FAIL is 1001 (PowerShell convention for n-sight checks).
$EXIT_OK   = 0
$EXIT_FAIL = 1001

# Defaults and limits
$DEFAULT_GRACE_HOURS     = '24'
$DEFAULT_URL             = 'https://www.it-flows.de/downloads/latest.json'
$APP_KEY                 = 'teamviewer'   # key of the app in the reference JSON
$MAX_REFERENCE_AGE_HOURS = 48             # older checkedAt = reference is stale
$STATE_SUBKEY            = 'SOFTWARE\iTFlows\check-teamviewer-version'   # grace state of this device (HKLM, 64 bit view)
$GRACE_TOLERANCE_MIN     = 60             # a daily check a few minutes before the deadline already counts as expired
$HTTP_TIMEOUT_SEC        = 20
$HTTP_ATTEMPTS           = 2              # download attempts before the reference counts as not available
$HTTP_RETRY_PAUSE_SEC    = 5
$MAX_REFERENCE_BYTES     = 1048576

# Parameters shown on parameter errors
$USAGE = 'Parameters: [-GraceHours N] [-Url https://host/path/latest.json]'

if ($GraceHours -eq '') { $GraceHours = $DEFAULT_GRACE_HOURS }
if ($Url -eq '')        { $Url = $DEFAULT_URL }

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

# Result of one check run
function New-Result([int]$Code, [string]$Label, [string]$Text) {
    return [pscustomobject]@{ Code = $Code; Label = $Label; Text = $Text }
}

# Turn "15.84.7" into a comparable [version] (padded to four parts, so 15.84.7 equals 15.84.7.0)
function ConvertTo-Version([string]$Text) {
    if ($Text -notmatch '^\d+(\.\d+){1,3}$') { throw "Not a version: $Text" }
    $parts = @($Text.Split('.'))
    while ($parts.Count -lt 4) { $parts += '0' }
    return [version]($parts -join '.')
}

# Property of a parsed JSON object, or $null if it is missing (StrictMode would throw)
function Get-Prop($Object, [string]$Name) {
    if ($null -eq $Object) { return $null }
    $prop = $Object.PSObject.Properties[$Name]
    if ($null -eq $prop) { return $null }
    return $prop.Value
}

# Date from the JSON as UTC, or $null if it cannot be read (PowerShell 5.1 returns a string, newer versions a date)
function ConvertTo-UtcDate($Value) {
    if ($Value -is [datetime]) { return $Value.ToUniversalTime() }
    $parsed = [datetime]::MinValue
    $style  = [Globalization.DateTimeStyles]::AdjustToUniversal -bor [Globalization.DateTimeStyles]::AssumeUniversal
    if ([datetime]::TryParse([string]$Value, [Globalization.CultureInfo]::InvariantCulture, $style, [ref]$parsed)) {
        return $parsed
    }
    return $null
}

# UTC date as server time, YYYY-MM-DD HH:MM:SS
function Format-Time([datetime]$Utc) {
    return $Utc.ToLocalTime().ToString('yyyy-MM-dd HH:mm:ss', [Globalization.CultureInfo]::InvariantCulture)
}

# HKLM in the 64 bit view, so the state is the same whether the agent runs as 32 or 64 bit
function Open-HklmBase {
    return [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, [Microsoft.Win32.RegistryView]::Registry64)
}

# Saved state of this device: since when it is outdated and with which installed version.
# Returns $null if there is none or it cannot be read.
function Get-State {
    $base = Open-HklmBase
    try {
        $key = $base.OpenSubKey($STATE_SUBKEY)
        if ($null -eq $key) { return $null }
        try {
            $since   = ConvertTo-UtcDate ([string]$key.GetValue('OutdatedSince', ''))
            $version = [string]$key.GetValue('InstalledVersion', '')
        } finally {
            $key.Close()
        }
        if (($null -eq $since) -or ($version -eq '')) { return $null }
        return [pscustomobject]@{ Since = $since; Version = $version }
    } finally {
        $base.Close()
    }
}

# Save the state (UTC time as text, installed version as text)
function Set-State([datetime]$Since, [string]$Version) {
    $base = Open-HklmBase
    try {
        $key = $base.CreateSubKey($STATE_SUBKEY)
        try {
            $key.SetValue('OutdatedSince', $Since.ToString('yyyy-MM-ddTHH:mm:ssZ', [Globalization.CultureInfo]::InvariantCulture), [Microsoft.Win32.RegistryValueKind]::String)
            $key.SetValue('InstalledVersion', $Version, [Microsoft.Win32.RegistryValueKind]::String)
        } finally {
            $key.Close()
        }
    } finally {
        $base.Close()
    }
}

# Delete the state (nothing happens if there is none)
function Clear-State {
    $base = Open-HklmBase
    try {
        $base.DeleteSubKeyTree($STATE_SUBKEY, $false)
    } finally {
        $base.Close()
    }
}

# Delete the state when the device is current or TeamViewer is gone. A failure only gets a note.
function Remove-State {
    try {
        Clear-State
    } catch {
        Add-Detail 'State: could not be removed'
    }
}

# List all TeamViewer entries from the uninstall keys (64 bit and 32 bit registry view).
# Matches "TeamViewer", "TeamViewer Host" and old ones like "TeamViewer 14 Host".
function Get-TeamViewerInstalls {
    $found = New-Object System.Collections.Generic.List[object]
    foreach ($view in @('Registry64', 'Registry32')) {
        $base = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, [Microsoft.Win32.RegistryView]$view)
        try {
            $uninstall = $base.OpenSubKey('SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall')
            if ($null -eq $uninstall) { continue }
            foreach ($keyName in $uninstall.GetSubKeyNames()) {
                $key = $uninstall.OpenSubKey($keyName)
                if ($null -eq $key) { continue }
                $name    = $key.GetValue('DisplayName')
                $version = $key.GetValue('DisplayVersion')
                $key.Close()
                if (($name -is [string]) -and ($name -match '^TeamViewer(\s+\d+)?(\s+Host)?(\s+\(MSI Wrapper\))?$')) {
                    $parsed = $null
                    try { $parsed = ConvertTo-Version ([string]$version) } catch { $parsed = $null }
                    $found.Add([pscustomobject]@{ Name = $name; Version = [string]$version; Ver = $parsed })
                }
            }
        } finally {
            $base.Close()
        }
    }
    return $found.ToArray()
}

# Download and parse the reference JSON, two attempts. Reads the raw bytes as UTF-8, independent of the content type.
function Get-Reference([string]$Uri) {
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $ProgressPreference = 'SilentlyContinue'
    for ($attempt = 1; $attempt -le $HTTP_ATTEMPTS; $attempt++) {
        try {
            $response = Invoke-WebRequest -Uri $Uri -UseBasicParsing -TimeoutSec $HTTP_TIMEOUT_SEC -Headers @{ 'Cache-Control' = 'no-cache' }
            $bytes = $response.RawContentStream.ToArray()
            if ($bytes.Length -gt $MAX_REFERENCE_BYTES) { throw 'reference too large' }
            $text = [Text.Encoding]::UTF8.GetString($bytes).TrimStart([char]0xFEFF)
            return ($text | ConvertFrom-Json)
        } catch {
            # Last attempt failed: pass the error on. Otherwise wait and try again.
            if ($attempt -ge $HTTP_ATTEMPTS) { throw }
            Start-Sleep -Seconds $HTTP_RETRY_PAUSE_SEC
        }
    }
}

# The check itself. Returns the result, the caller prints it.
function Invoke-Check {
    Add-Detail 'CHECK: TeamViewer version'

    # --- Parameters ---
    if ($UnknownArgs.Count -gt 0) {
        Add-Detail $USAGE
        return (New-Result $EXIT_FAIL 'FAIL' ('Unknown parameter: ' + (Get-Safe ([string]$UnknownArgs[0]))))
    }
    if ($GraceHours -notmatch '^\d{1,4}$') {
        Add-Detail $USAGE
        return (New-Result $EXIT_FAIL 'FAIL' 'Parameter -GraceHours must be a whole number from 0 to 9999')
    }
    if ($Url -notmatch '^https://[A-Za-z0-9.-]+(:\d+)?(/[^\s]*)?$') {
        Add-Detail $USAGE
        return (New-Result $EXIT_FAIL 'FAIL' 'Parameter -Url must be an https address')
    }
    $grace = [int]$GraceHours

    # --- Installed version ---
    $installs = @(Get-TeamViewerInstalls)
    if ($installs.Count -eq 0) {
        Set-Headline 'TeamViewer not installed'
        Add-Detail 'Installed: none'
        Remove-State
        return (New-Result $EXIT_OK 'OK' 'TeamViewer is not installed, nothing to check')
    }
    $valid = @($installs | Where-Object { $null -ne $_.Ver } | Sort-Object -Property Ver -Descending)
    if ($valid.Count -eq 0) {
        Set-Headline 'TeamViewer is installed but its version cannot be read'
        Add-Detail ('Installed: {0} (version not readable)' -f $installs[0].Name)
        return (New-Result $EXIT_FAIL 'FAIL' 'Installed version cannot be read')
    }
    $installed = $valid[0]
    Add-Detail ('Installed: {0} ({1})' -f $installed.Ver, $installed.Name)

    # --- Reference ---
    $now       = [datetime]::UtcNow
    $problem   = ''
    $refVer    = $null
    $checkedAt = $null
    try {
        $ref = Get-Reference $Url
        $app = Get-Prop (Get-Prop $ref 'apps') $APP_KEY
        try { $refVer = ConvertTo-Version ([string](Get-Prop $app 'version')) } catch { $refVer = $null }
        $checkedAt = ConvertTo-UtcDate (Get-Prop $app 'checkedAt')
        if (($null -eq $refVer) -or ($null -eq $checkedAt)) {
            $problem = 'reference incomplete'
        } elseif (($now - $checkedAt).TotalHours -gt $MAX_REFERENCE_AGE_HOURS) {
            $problem = 'reference stale (last check {0})' -f (Format-Time $checkedAt)
        }
    } catch {
        $msg = Get-Safe $_.Exception.Message
        if ($msg.Length -gt 100) { $msg = $msg.Substring(0, 100) }
        $problem = 'reference not available (' + $msg + ')'
    }

    # Reference problems are a warning, not a FAIL: the source itself is monitored on the server
    if ($problem -ne '') {
        Set-Headline ('WARNING: {0}, installed {1} not compared' -f $problem, $installed.Ver)
        Add-Detail 'Reference: not usable'
        return (New-Result $EXIT_OK 'OK' 'Reference not usable, version not compared')
    }

    Add-Detail ('Reference: {0} (checked {1})' -f $refVer, (Format-Time $checkedAt))

    # --- Compare ---
    if ($installed.Ver -gt $refVer) {
        Remove-State
        Set-Headline ('TeamViewer {0} is newer than the reference {1}' -f $installed.Ver, $refVer)
        return (New-Result $EXIT_OK 'OK' 'Installed version is newer than the reference')
    }
    if ($installed.Ver -eq $refVer) {
        Remove-State
        Set-Headline ('TeamViewer {0} is current' -f $installed.Ver)
        return (New-Result $EXIT_OK 'OK' 'Installed version is current')
    }

    # Outdated: the grace period belongs to this device. It starts when the device is first found
    # outdated and is kept. A changed installed version (the device is updating) starts a new one.
    $installedText = $installed.Ver.ToString()
    $state = $null
    try { $state = Get-State } catch { $state = $null }
    $isNew = ($null -eq $state) -or ($state.Version -ne $installedText) -or ($state.Since -gt $now.AddMinutes(5))
    if ($isNew) {
        try {
            Set-State $now $installedText
        } catch {
            Set-Headline ('Outdated: {0}, latest {1}, grace period cannot be saved' -f $installed.Ver, $refVer)
            Add-Detail 'State: cannot write HKLM\SOFTWARE\iTFlows (needs SYSTEM or administrator)'
            return (New-Result $EXIT_FAIL 'FAIL' 'Outdated and the grace period cannot be tracked')
        }
        $since = $now
    } else {
        $since = $state.Since
    }

    $deadline = $since.AddHours([double]$grace)
    Add-Detail ('Outdated since: {0}' -f (Format-Time $since))
    Add-Detail ('Grace: {0} h (until {1})' -f $grace, (Format-Time $deadline))
    if ($now -lt $deadline.AddMinutes(-$GRACE_TOLERANCE_MIN)) {
        Set-Headline ('Outdated: {0}, latest {1}, update due until {2}' -f $installed.Ver, $refVer, (Format-Time $deadline))
        return (New-Result $EXIT_OK 'OK' 'Outdated, but still within the grace period')
    }
    Set-Headline ('Outdated: {0}, latest {1}, grace expired {2}' -f $installed.Ver, $refVer, (Format-Time $deadline))
    return (New-Result $EXIT_FAIL 'FAIL' 'Outdated and the grace period has expired')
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