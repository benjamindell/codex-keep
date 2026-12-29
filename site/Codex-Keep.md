# Codex Keep 0.2.7

Codex Keep can now recover stalled iCloud uploads when Apple rejects a write.

- Keep waits for two hours without activity and honours the longest retry delay Apple reports.
- It checks for ongoing file and deletion work before restarting iCloud Drive.
- A missed check-in alone won’t trigger upload recovery. Restarts are limited to one per Mac every 12 hours.
