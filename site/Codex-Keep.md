# Codex Keep 0.2.8

Codex Keep can now detect a stalled iCloud sync while your Mac is still indexing files and cleaning up old deletions.

- Keep recognises more cases where Apple rejects an upload or download.
- It checks the iCloud Drive process directly before requesting a restart.
- Recovery still waits for two hours without sync progress, respects Apple’s retry delay and allows one restart per Mac every 12 hours.
