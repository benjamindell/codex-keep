# Codex Keep 0.2.6

Codex Keep can now restart iCloud Drive on this Mac when a server rejection blocks sync on macOS 26 or later.

- Keep waits for two hours without progress and respects Apple’s retry delay.
- It checks for ongoing work and limits restarts to once every 12 hours per Mac.
- Open Settings → General to see the latest recovery result or turn off automatic recovery.
