# Monitoring Scripts

Small check scripts for n-sight monitoring (Bash on Debian, PowerShell on Windows). The exit code decides OK or FAIL in the dashboard.

## Conventions

- Bash scripts: exit code `0` = OK, `100` = FAIL
- PowerShell scripts: exit code `0` = OK, `1001` = FAIL
- Output is ASCII only; the first line is the headline shown in the dashboard overview
- Each script has a header with author, version and parameters (`head -n 30 <script>`)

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

## Tools

### push-nsight.sh

Helper for the maintainers of this repo (not an n-sight check). Run it in the working copy: it checks the scripts (ASCII, LF, header version, README entry, syntax, customer words), then commits and pushes to GitHub. No tags, nothing is rolled out automatically.

    ./push-nsight.sh ["Add: <text>" | "Fix: <text>"] [--dry-run]

Check scripts must raise `Version:` in their header on every change.