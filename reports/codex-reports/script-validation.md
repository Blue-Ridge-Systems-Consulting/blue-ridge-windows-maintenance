# Script validation

## 2026-12-15 — Parse and analyze PowerShell scripts on pull requests

Windows CI parses maintenance scripts and runs PSScriptAnalyzer at error severity without executing maintenance operations. YAML parsed locally. PowerShell validation requires the Windows runner.

The pull request carries the signed change and hosted check results. Revert the merged change to restore the previous behavior.

## Bound dependency review runtime · December 18, 2026

Limit dependency review to ten minutes with the existing read-only token.

Actionlint and diff checks passed. Revert through a reviewed change if validation regresses.

## 2026-12-27 — Windows maintenance safeguards

Local review candidate based on cb62e29. The original 32 tools remain standalone.
An optional diagnostic launcher summarizes execution. Review access switches,
reboot defaults and recovery instructions in RUNBOOK.md before deployment.

- PowerShell 7.7.1 and Windows PowerShell 5.1.26100.10248 parsed 34 files
  including the launcher and test suite. Each environment passed 24 Pester
  tests with no skips. The Windows parser caught an incomplete conditional
  in the BitLocker report. An explicit unknown value corrected it.
- Windows 11 IoT Enterprise LTSC ran in an offline disposable copy with no
  network interface or vsock. All 34 file hashes matched the local candidate.
  Sixteen previews left the compared service startup types, Blue Ridge task
  names, firewall rule names and enabled flags, and report file metadata unchanged.
- Verified real String and ExpandString registry round trips under a temporary
  test key. Verified both cache renames and manifest creation under a synthetic
  Windows root with no real update services stopped.
- Health, pending restart, event, remote-access and profile diagnostics completed
  without launcher errors. Battery reporting returned one warning. The BitLocker
  report produced a recommendation without raw recovery password fields.
- Removed the disposable guest, disk, media and firmware after shutdown.
  Original VM remained off. Its configuration, disk inode and modification
  time matched the baseline.
- Deferred live domain, Server, active Office sessions, management connectivity,
  update installation and actual reboot tests. Service failure and restart
  decisions used doubles. Hosted CI and deployment remain unverified.

Rollback before deployment consists of discarding the candidate. Reverting
source alone cannot reverse applied machine changes.
