# qubes-template-migrate

Migrate Qubes OS qubes between templates (e.g. `fedora-43` → `fedora-44-gnome`)
without losing the packages you installed — with a network-safe stop / repoint /
start sequence, and a matching rollback script.

Works with Fedora (dnf5) and Debian (apt) templates. Run in **dom0**.

## Why this exists

When a Qubes template is upgraded (Fedora 43 → 44, Debian 12 → 13), the qubes
that use it keep pointing at the old template, and the packages installed on top
of that template are not carried over automatically. `migrate-template.sh`
captures the applications you actually installed in the old template, installs
them into the new template, and switches the qubes over — in an order that
respects the `sys-net` / `sys-firewall` chain.

## How it works

`migrate-template.sh` (dry-run by default — nothing changes without `--apply`):

1. **Capture** — for each old template, the *key apps* are determined: packages
   installed on request that nothing else depends on (Fedora:
   `dnf repoquery --userinstalled` ∩ `--leaves`; Debian: `apt-mark showmanual`
   filtered by installed reverse dependencies). Plain dependencies are left out
   on purpose — the package manager re-resolves them against the new release.
2. **Install** — show (and optionally open in an editor) the packages missing
   from each new template, install them in one batch as root
   (`qvm-run --user root`), then verify against the actual installed database
   and report anything that did not land. If *none* of the packages install,
   the script aborts before touching any qube.
3. **Stop** — compute the full stop set (affected qubes plus their running
   netvm clients and disposables), un-pause paused qubes, handle preloaded
   disposables (`preload-dispvm-max` is saved, disabled, and restored), shut
   everything down in one `qvm-shutdown --wait --timeout` call, and verify each
   qube is actually halted.
4. **Repoint** — switch every affected qube to its new template (all halted;
   Qubes only exposes a template change to qubes started after the new template
   has fully shut down, so this is a hard gate).
5. **Restart** — bring back exactly the qubes that were running, then check
   networking and the OS release from a restarted qube.
6. **Record** — every repoint is written to `migration-manifest.txt` (this is
   what `revert-template.sh` reads).

If the script dies mid-migration, an `EXIT` trap restarts the qubes it had
stopped and restores the preload settings it changed — the machine ends up
where it started.

`revert-template.sh` reads the manifest, repoints each recorded qube back to
its old template, and restarts what was running in a network-safe order. Qubes
whose template was changed manually after the migration are skipped with a
warning.

## Requirements

- Qubes OS 4.2 or newer (`qvm-check`, `qvm-ls --raw-data`,
  `qvm-shutdown --wait --timeout`, the `preload-dispvm-max` feature)
- Run in **dom0** as a regular user — `qvm-run --user root` is used for
  in-template commands, so `sudo` is not required anywhere
- Old and new template of each mapping must use the same package manager
  (both Fedora or both Debian)

## Usage

```bash
# 1. dry run (default): shows the plan, changes nothing
migrate-template.sh
migrate-template.sh --old fedora-43=fedora-44-gnome --old fedora-43-minimal=fedora-44-minimal

# 2. execute: confirmation prompts + an editable package list per template
migrate-template.sh --apply

# 3. also migrate the USB qube (USB devices, including a USB keyboard,
#    drop for a few seconds)
migrate-template.sh --restart-sys-usb --apply

# 4. roll a completed migration back
revert-template.sh --manifest ~/migration-manifest.txt
```

Debian example: `--old debian-12-xfce=debian-13-xfce`.

### Options — migrate-template.sh

| Option | Description |
| --- | --- |
| `--apply` | execute (default is dry-run: show the plan, change nothing) |
| `--yes` | no interactive prompts (aborts on anything suspicious) |
| `--old OLD=NEW` | template mapping, repeatable. Defaults: `fedora-43=fedora-44-gnome`, `fedora-43-minimal=fedora-44-minimal` |
| `--skip-capture` | do not capture/install packages (only repoint); an existing `capture/<old>.packages.txt` is still used |
| `--usb-vm NAME` | the USB qube that stays running (default: `sys-usb`) |
| `--restart-sys-usb` | also migrate/restart the USB qube at the end |
| `--no-edit` | do not open the package list in an editor |
| `--set-default TPL` | set the global default template (`qubes-prefs`) |
| `--workdir DIR` | where package lists, manifest and `.sls` files go (default: cwd) |

### Options — revert-template.sh

| Option | Description |
| --- | --- |
| `--manifest FILE` | manifest to read (default: `$WORKDIR/migration-manifest.txt`) |
| `--workdir DIR` | base directory for the default manifest (default: cwd) |
| `--usb-vm NAME` | USB qube that must never be stopped (default: `sys-usb`) |
| `--yes` | skip the interactive confirmation |

## Safety notes

- **Back up first:** run `qubes backup` before `--apply`.
- The USB qube is never stopped unless you pass `--restart-sys-usb`; if it (or
  its disposable template) is left on the old template, it is reported at the end.
- Your data is never touched: AppVM root changes are volatile in Qubes, only
  `/rw` (home, config) persists, and repointing never modifies it.
- Disposable VMs based on a repointed dvm are stopped; the next time they are
  created they come up on the new base.
- Keep the old templates around until you have checked your apps (and have a
  backup); remove them once you are confident.
- Per-qube rollback at any time:
  `qvm-shutdown --wait <vm> && qvm-prefs <vm> template <old-template>`.

## License

[MIT](LICENSE) © n0sn3b
