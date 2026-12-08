# Monitoring Scripts

Small check scripts for n-sight monitoring (Bash on Debian). The exit code decides OK or FAIL in the dashboard.

## Conventions

- Exit code `0` = OK, `100` = FAIL
- Output is ASCII only; the first line is the headline shown in the dashboard overview
- Each script has a header with author, version and parameters (`head -n 10 <script>`)

## Scripts

### check-age.sh

Checks whether a file is older than N calendar days and fails if it is. Typical use: monitor a marker file (e.g. `last-successful`) of another script.

```
check-age.sh --path /full/path/to/file [--days N]
```

`--days` defaults to 1 (a file from yesterday is OK).

## Tools

### push-nsight.sh

Helper for the maintainers of this repo (not an n-sight check). Run it in the working copy: it checks the scripts (ASCII, LF, header version, README entry, syntax, customer words), then commits and pushes to GitHub. No tags, nothing is rolled out automatically.

    ./push-nsight.sh ["Add: <text>" | "Fix: <text>"] [--dry-run]

Check scripts must raise `Version:` in their header on every change.