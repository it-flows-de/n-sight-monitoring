# Monitoring Scripts

Small check and task scripts for n-sight (Bash on Debian, PowerShell on Windows). The exit code decides OK or FAIL in the dashboard, for checks as well as for Automated Tasks.

## Conventions

- Bash scripts: exit code `0` = OK, `100` = FAIL
- PowerShell scripts: exit code `0` = OK, `1001` = FAIL
- Output is ASCII only; the first line is the headline shown in the dashboard overview
- Each script has a header with author, version and parameters (`head -n 30 <script>`)
- Task scripts are uploaded as Automated Task (not as Script Check); their detail section starts with `TASK:` instead of `CHECK:`

## Scripts

### check-age.sh

Checks whether a file is older than N calendar days and fails if it is. Typical use: monitor a marker file (e.g. `last-successful`) of another script.

```
check-age.sh --path /full/path/to/file [--days N]
```

`--days` defaults to 1 (a file from yesterday is OK).

---

### check-teamviewer-version.ps1

Windows PowerShell 5.1. Checks whether the installed TeamViewer (Host or Full Client) is older than the current release for longer than a grace period. The current version comes from a JSON reference (`latest.json`). The grace period starts when the check first finds this device outdated. The time is kept in the registry (`HKLM\SOFTWARE\iTFlows\check-teamviewer-version`) and removed as soon as the device is current. If the installed version changes while the device is still outdated, a new grace period starts.

```
check-teamviewer-version.ps1 [-GraceHours N] [-Url https://host/path/latest.json]
```

- Not installed: OK
- Current or newer: OK
- Outdated within the grace period: OK with a note
- Outdated after the grace period: FAIL
- Reference not reachable, incomplete or older than 48 hours: OK with a warning in the first line (no comparison, the saved time is not changed)

`-GraceHours` defaults to 24 (0 = FAIL immediately). Normally the script runs without parameters. Needs write access to `HKLM` (n-sight runs it as SYSTEM).

---

### assign-teamviewer.ps1

Windows PowerShell 5.1. n-sight Automated Task (not a check). Assigns the local TeamViewer host to its device group with the assignment ID from the registry value `AssignmentID_<Target>` under `HKLM\SOFTWARE\iTFlows\TeamViewer` (distributed by GPO). For devices without GPO (not domain joined) the ID can be given with `-AssignmentId`: the script writes it to that registry value first. Meant for devices that are already assigned but hang, so the call includes `--reassign` by default. The script finds `TeamViewer.exe` through the path of the TeamViewer service (then Program Files and Program Files (x86)), starts the service if it is not running and shows the local TeamViewer ID for reference. The assignment ID is never printed in full. Only the exit code of the assignment call is checked, not whether the device shows up in the right group.

```
assign-teamviewer.ps1 [-Target NAME] [-AssignmentId ID] [-NewAssign]
```

- Assignment call returns 0: OK
- Missing or invalid ID, TeamViewer or service not usable, or a failing assignment call: FAIL (for example exit code 409 = already managed with the same assignment ID, which happens with `-NewAssign` on an assigned device)

Options:

- `-Target NAME`: name suffix of the registry value `AssignmentID_<Target>` (letters, digits, `-`, `_`). Default: `Clients`
- `-AssignmentId ID`: writes the given ID to the registry value (key is created if needed, an existing value is overwritten) and then uses it. For devices without GPO. The ID is visible in the task parameters in n-sight
- `-NewAssign`: runs the call without `--reassign` (first assignment of a device, or a changed assignment ID). Default: off

Normally the script runs without parameters. Needs administrator rights (n-sight runs it as SYSTEM).

---

## Tools

### push-nsight.sh

Helper for the maintainers of this repo (not an n-sight check). Run it in the working copy: it checks the scripts (ASCII, LF, header version, README entry, syntax, customer words), then commits and pushes to GitHub. No tags, nothing is rolled out automatically.

    ./push-nsight.sh ["Add: <text>" | "Fix: <text>"] [--dry-run]

Check scripts must raise `Version:` in their header on every change.
