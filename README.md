# Codex Keep

Codex Keep is a tiny macOS menu bar app that backs up selected Codex local state to an iCloud-friendly folder.

Keep uses iCloud Drive/Codex Keep when available. Use Settings > Backups & Restore to choose categories on each Mac. Archives and sync files have no app-level encryption. Anyone with access to this folder can read the contents, including credentials if enabled.

- Every five minutes, Keep checks shared categories for changes and publishes them through Exchange. While both Macs are awake, each checks on its own schedule. iCloud delivery can add time.
- On the first check each local day, Keep also checks both ZIP archives. Core includes skills, instructions, memories, automations, config and enabled development files. Operational includes operational data, other backup-only Markdown folders and optional visualisations.
- Back Up Now checks both archives immediately. A missing or size-mismatched archive triggers a fresh check. Changed content replaces that day's ZIP. Core and Operational each keep their five most recent days with changes. Days without changes do not count towards the limit.
- In iCloud, Keep retains five confirmed ZIPs per category plus any awaiting confirmation. Back Up Now leaves an unconfirmed ZIP for today in place. Run it again once the upload completes to replace that day's archive.
- The menu summarises pending uploads. Expand Delayed uploads to see files still waiting after 30 minutes. An unconfirmed check-in for the same sync generation is refreshed at most every 30 minutes. New generations can still check in immediately.
- On macOS 26 or later, if iCloud reports error 4355 for 30 minutes of consecutive idle checks, Keep can refresh the modification time of a verified local sync file on this Mac. It checks the contents before and after, without moving the file. If a content file stays stuck for another 30 minutes and its folder is also waiting, Keep can refresh that folder. Keep tries each path once while retained, with up to four refreshes per check and one per directory.
- The separate rename retry still requires 30 minutes of idle checks without an error. Keep can briefly rename one fully local dated ZIP per check and verify its SHA-256 when restored. Renaming shared files requires a click on Retry. Each file version gets at most one rename attempt. Keep skips active transfers, paused sync, conflicts and unverifiable files.
- Retry history and interrupted moves are recorded locally. If both names exist after a crash, Keep stops and asks you to inspect the files before it writes another backup.

## Menu bar and settings

The menu bar panel lists this Mac and the machines found in your backup folder, including trusted machines whose backups are unavailable locally. Cards distinguish the local check from iCloud upload status and the last peer check-in received here. A recent local check alone cannot confirm delivery to another Mac. Click Settings or a machine card to open the grouped settings window.

Settings groups the controls into Machines & Sync, Backups & Restore, Automations, Secondary Mac, and General. Primary means Secondary Machine Mode is off; it does not designate a sync leader. Older peer backups show Role unavailable until that Mac runs the updated app and publishes its role.

## Default backup set

- `~/.codex/automations` to `Codex/automations`
- `~/.codex/AGENTS.md` to `Codex/AGENTS.md`
- `~/.codex/config.toml` to `Codex/config.toml`
- `~/.codex/rules` to `Codex/rules`
- `~/.codex/skills` to `Codex/skills`, excluding bundled/system skills
- Optional `~/.codex/visualizations` to `Codex/visualizations`; generated visualizations are off by default
- Optional AWS credentials from `~/.aws/credentials`
- Optional local repo dev files to `Git Repos/<repo identity>`, currently root `.env` and `.env.*` files, `fabfile_local.py`, `local_settings.py`, and `.vscode`
- Markdown-backed top-level `~/.codex` folders to `Codex/<folder>`, excluding known cache, session, log, plugin, database, and worktree folders
- `~/.agents/skills` to `Agents/skills`

Generated dependency, build, virtual-environment, and tool-cache folders such as `node_modules`, `build`, `dist`, `.venv`, `__pycache__`, and `.ruff_cache` are excluded wherever they appear in a backup item.

## Deploying to another Mac

Use `Settings > Backups & Restore > Review Backup…` to seed or update a Mac from a Codex Keep backup. Choose a dated Core or Operational ZIP under the machine’s Archives folder. To recover both groups, review each separately. Older expanded backups with a manifest are still readable.

Codex Keep shows a checklist before it writes files. Repository restores list individual development files and preserve the rest of the checkout.

- Automations are shown individually so mature daily jobs can move to an always-on Mac without pulling every automation away from your main machine.
- Shared items like `AGENTS.md`, config, rules, and skills are shown as broader items.
- New and changed items are selected by default; unchanged items are left unchecked.
- A restore safety snapshot of the selected local items is written under `Restore Safety` before anything is replaced.

## Direct sync over Tailscale

One pair of trusted Macs can use an existing SSH connection over Tailscale for live sync. Daily archives and explicit automation moves still use the configured backup folder. Leave direct sync unconfigured to keep using the shared folder for everything.

The initiating Mac connects every five minutes. Its peer runs the installed app in exchange mode over SSH. Both exchange only their current sync selections, using the same conflict review, safety snapshots and deletion rules as shared-folder sync. The first exchange copies the selected content. Each later exchange reuses verified files and requests missing or damaged ones. Both Macs need to be awake and reachable. Allow a further five-minute check for the receiving app to apply a change.

### Pairing

1. Install the same release in `/Applications/Codex Keep.app` on both Macs. Confirm mutual trust, check the Sync column in Backups & Restore on each Mac and quit Keep before editing its settings. Both Macs must use the same short username.
2. On the initiating Mac, confirm non-interactive SSH access to the peer's Tailscale IPv4 address. Save its independently verified host key in `~/Library/Application Support/Codex Keep/direct_hosts` in OpenSSH known_hosts format. Keep requires an exact address match and does not learn keys on first use.
3. Save a local copy of each Mac's `~/Library/Application Support/Codex Keep/settings.json`. In that file add a `directSync` object on each Mac. Set `peer` to the other Mac's trusted Keep machine name, `address` to its Tailscale IPv4 address and `initiates` to true on one Mac and false on the other. Keep uses only this pair in direct mode.
4. Launch Keep on the receiving Mac first. Check Machines & Sync for the peer's check-in, then verify an actual file on both Macs. The initiating Mac logs transfer counts in `~/Library/Logs/Codex Keep/last-run.log`. Turning off automatic sync stops automatic application. Remove trust to stop the exchange.

With iCloud as the backup destination, direct generations and peer check-ins live in the app's private Local directory under Direct. The iCloud upload indicator covers ZIPs only. Keep leaves the old Exchange folders in place and never uses them as a fallback. Before switching back to shared-folder sync, preserve both machines' current files, pause automatic application on both and reconcile changes against the shared copies. Remove `directSync` on both Macs while Keep is closed, then review before re-enabling automatic sync.

## Syncing trusted Macs

Use `Settings > Machines & Sync` to choose which other Codex Keep machine folders this Mac should trust. Then use `Review…` to inspect file-level differences from those machines.

- Non-conflicting peer creates and updates are selected by default.
- Automatic trusted-machine sync applies only non-conflicting file creates and updates.
- Upgrade both Macs to 0.2.0 or later. Each publishes a small check-in on every successful run. A new sync manifest is written only when its contents or role change. Each file is stored by SHA-256 so unchanged files are reused.
- The default shared categories are custom skills, agent skills, rules, global AGENTS.md, memories, memories_v2, prompts and instructions. New Markdown folders are backup-only until enabled on both Macs. Automations, operational data, config and visualisations cannot be synced.
- AWS credentials and repository development files inherit the former combined opt-in. You can now configure each separately. A matching local checkout is required for repository sync.
- Keep holds a skill or folder for review if over 100 files change, the changes exceed 25 MiB, or one changed file exceeds 10 MiB. Outgoing approval covers that version only. Incoming large changes need separate review. Other categories continue to sync.
- Readers can use an earlier readable generation while iCloud delivers the latest one. Automatic sync requests unavailable files and retries on a later run. Keep normally retains seven manifests. Cleanup waits until all generations are readable and iCloud confirms their manifests and referenced content.
- Conflicts are never overwritten automatically; reviewing a conflict saves the peer copy beside the local file with a `.conflict-<machine>-<timestamp>` suffix.
- Peer deletions require review and create tombstones so the deletion can propagate deliberately.
- A local tombstone prevents an older peer backup from automatically restoring the deleted file while that review is pending.
- Before applying changes, Keep writes a safety snapshot under `Sync Safety` before local files are changed or deleted. Backups retain every safety snapshot from the last seven days and at least the newest 20, pruning expired history in bounded batches.

## Managing automations

Use `Settings > Automations > Manage…` to move local automations to another trusted Mac. Codex Keep writes a pending move package into the target machine folder, saves an `Automation Move Safety` snapshot on the source Mac, and then removes the selected local automation folders.

The target Mac installs pending incoming moves automatically at its next sync check, using only the automation IDs listed in the approved move manifest. `Manage Automations...` also shows pending incoming moves and can install them manually. If an installed automation replaces an existing local automation, Codex Keep saves an automation move safety snapshot on the target Mac first. Automations are still excluded from trusted-machine sync, so scheduled jobs do not duplicate across Macs.

For recovery, use Review Backup on the source Mac and choose the dated `Automation Move Safety` folder. To recover elsewhere, transfer that folder first. The review lists only the automations included in that move.

Each sync and backup check writes phase diagnostics to `~/Library/Logs/Codex Keep/last-run.log` so long-running saves can be traced to the exact step.

Scheduled runs request unavailable iCloud content and retry it later instead of waiting. If a backup still takes longer than ten minutes, Codex Keep reports the last logged phase but keeps the run active until its worker finishes, preventing overlapping backups and preserving any late successful state.

## Secondary Machine Mode

Enable `Settings > Secondary Mac > Secondary Machine Mode` on always-on Macs that should stay ready for remote Codex work.

- Every 30 minutes, Codex Keep updates Git repositories in `~/Repositories`.
- If a repository only has generated artifact changes with `.md`, `.yml`, `.yaml`, `.csv`, `.xls`, or `.xlsx` extensions, Codex Keep commits those changes before integrating upstream updates and pushes once the branch is safe to push.
- Repositories with other local changes, missing upstreams, or merge conflicts are skipped and logged.
- Once per day at 5:00 a.m. local time, Codex Keep checks `/Applications/Codex.app` for a Sparkle update and installs it silently only if Codex does not appear to be running local work.
- Codex app updates are skipped when Codex Keep is backing up or pulling repositories, or when Codex has active work processes such as `codex app-server --listen stdio://` or `kernel.js`.
- Codex app update diagnostics are written to `~/Library/Logs/Codex Keep/codex-app-updates.log`.

## Development

```sh
swift test
./script/build_and_run.sh
```

Build an app bundle:

```sh
chmod +x Packaging/make_app.sh
Packaging/make_app.sh
```

The built app bundle is written to `.build/release/Codex Keep.app`. The Codex Run button uses `script/build_and_run.sh`, which builds the bundle, restarts the app, and supports `--verify`, `--debug`, `--logs`, and `--telemetry`.

## Updates

Codex Keep uses Sparkle for update checks.

- Feed: `https://codexkeep.app/appcast.xml`
- Current download: `https://codexkeep.app/downloads/Codex-Keep.zip`
- Use `Settings > General > Check for Updates…` to check manually.
- Automatic checks are enabled through `SUEnableAutomaticChecks`.

Release archives are signed with Sparkle's EdDSA key. The public key is embedded in `Packaging/Info.plist`; the private key is stored in the local macOS Keychain.

Sparkle release notes should be specific to the version being shipped. Keep `site/Codex-Keep.md` and `site/downloads/Codex-Keep.md` short: one practical summary sentence and two to four bullets about the current change. Avoid repeating old "keeps previous behavior" bullets unless that preserved behavior is the point of the release.

After updating `site/appcast.xml` and `site/downloads/Codex-Keep.zip`, deploy the static site from the linked Vercel project:

```sh
cd site
npx vercel@latest --prod --yes --scope benjamin-dell
```

Verify the live Sparkle feed and archive before testing from the menu bar:

```sh
curl -fsSL https://codexkeep.app/appcast.xml
curl -fsSI https://codexkeep.app/downloads/Codex-Keep.zip
```

## Backup layout

```text
Codex Keep/
  <machine-name>/
    Archives/
      Core/yyyy-MM-dd.zip
      Operational/yyyy-MM-dd.zip
    Exchange/
      CheckIn.json
      Generations/<timestamp>-<uuid>.json
      Blobs/<first two hex digits>/<sha256>
```

Each ZIP includes a manifest. With iCloud Drive, Keep stages files and stores receipts and safety snapshots under `~/Library/Application Support/Codex Keep/Local`. Legacy `latest`, `Snapshots` and `Sync` folders are left in place. Automatic sync reads only Exchange.
