# Objective
Close eight findings from review of 948d27b.
## Existing behavior
Ambiguous trust results, implicit forced shutdown, early runner replacement,
startup policy changes and incomplete restore listings.
## Proposed behavior
Stop on failure, preserve policy and combine verified backup inventories.
## Constraints
Keep standalone Windows PowerShell 5.1 tools.
## Security considerations
No real domain repair, network reset or computer restart during tests.
## Implementation milestones
Patch seven tools, test isolated functions, verify on a disposable Windows copy.
## Validation
Run parser, analyzer, Pester and Windows file operations.
## Rollback considerations
Discard the branch before publication. Use a fresh disposable VM disk and firmware.
## Decisions made during implementation
Keep the established task path and restore its previous file on registration failure.
## Final outcome
All 34 tests passed on both engines. Windows previews and file rollback passed. See reports/codex-reports/script-validation.md.
