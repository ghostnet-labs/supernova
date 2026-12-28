# Setup Doctor

Setup Doctor is a native macOS dashboard over this repository's existing setup health and repair system. It does not replace `setup.sh`; it visualizes the same read-only checks and hands repairs back to the guarded interactive CLI.

## Killer features

- **Drift radar:** remembers the previous problem set and labels newly broken and recovered findings.
- **Health dashboard:** failure, warning, new-drift, and recovered counts at a glance.
- **Severity filtering:** quickly isolate failures or warnings without rereading the full shell report.
- **Repair preview:** shows the exact output of `supernova fix --dry-run` in a native sheet.
- **Safe fix handoff:** opens `supernova fix` in Ghostty so typed confirmation, sudo handling, repair locks, and final rechecks remain owned by the CLI. Coming back to the app checks again.
- **Copyable report:** copy the complete plain-text health scan for an issue or agent session.

## Architecture

The app runs `./setup.sh --check` with `NO_COLOR=1 TERM=dumb` and parses only the stable semantic markers used by setup:

- `✓` pass
- `!` warning
- `✗` failure
- `•` information
- `──` section

It finds `setup.sh` through `SETUP_DOCTOR_SETUP_SH`, then `SETUP_DIR`, then the default checkout, and puts the command folders of supernova, `~/.local` and Homebrew first on its `PATH`, because Finder opens an app with only the system's. To compute drift between scans, and to show the last report at launch, it saves that report and its finding IDs (with a baseline format version) in `UserDefaults`.

## Install

```sh
setup-doctor --install
```

Use `setup-doctor --open`, `--status`, or `--uninstall` afterward.

## Safety

Setup Doctor never performs repair steps directly. Preview is read-only, and the Fix button launches the repository's normal interactive `supernova fix` flow in Ghostty.
