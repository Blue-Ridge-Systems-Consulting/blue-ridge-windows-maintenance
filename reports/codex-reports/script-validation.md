# Script validation

## 2026-12-15 — Parse and analyze PowerShell scripts on pull requests

Windows CI parses maintenance scripts and runs PSScriptAnalyzer at error severity without executing maintenance operations. YAML parsed locally. PowerShell validation requires the Windows runner.

The pull request carries the signed change and hosted check results. Revert the merged change to restore the previous behavior.
