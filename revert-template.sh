#!/usr/bin/env bash
set -euo pipefail

PROG="$(basename "$0")"
YES=0
USB_VM=sys-usb
MANIFEST=""
WORKDIR="$(pwd)"

C_OK=$'\e[1;32m'; C_INFO=$'\e[1;36m'; C_WARN=$'\e[1;33m'; C_ERR=$'\e[1;31m'; C_RST=$'\e[0m'
log()  { echo "${C_OK}[ ok ]${C_RST} $*"; }
info() { echo "${C_INFO}[ .. ]${C_RST} $*"; }
warn() { echo "${C_WARN}[warn]${C_RST} $*" >&2; }
die()  { echo "${C_ERR}[fail]${C_RST} $*" >&2; exit 1; }

usage() {
  cat <<EOF
$PROG - roll back a template migration performed by migrate-template.sh.

Reads the manifest written by migrate-template.sh (one line per repointed VM:
  vm <TAB> old_template <TAB> new_template <TAB> was_active
) and repoints each VM back to its old template, then restarts what was
running, in a network-safe order:
  1. disposable templates (-dvm)
  2. running dependents of the rebased disposable templates
     (e.g. sys-firewall) - the USB qube is never touched
  3. sys-net* VMs
  4. the other sys-* qubes
  5. the remaining AppVMs

VMs whose current template is neither the old nor the new one are skipped
with a warning (they were changed manually after the migration).

Usage: $PROG [options]

Options:
  --manifest FILE   manifest to read (default: \$WORKDIR/migration-manifest.txt)
  --workdir DIR     base directory for the default manifest (default: cwd)
  --usb-vm NAME     the USB qube that must never be stopped (default: sys-usb)
  --yes             skip the interactive confirmation
  -h, --help        this help
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --yes) YES=1 ;;
    --usb-vm) [[ $# -ge 2 ]] || die "missing value for $1"; USB_VM="$2"; shift ;;
    --manifest) [[ $# -ge 2 ]] || die "missing value for $1"; MANIFEST="$2"; shift ;;
    --workdir) [[ $# -ge 2 ]] || die "missing value for $1"; WORKDIR="$2"; shift ;;
    -h|--help) usage; exit 0 ;;
    *) usage; die "unknown option: $1" ;;
  esac
  shift
done

[[ -n "$MANIFEST" ]] || MANIFEST="$WORKDIR/migration-manifest.txt"
[[ -f "$MANIFEST" ]] || die "manifest not found: $MANIFEST (it is written by migrate-template.sh --apply)"

for c in qvm-prefs qvm-start qvm-shutdown; do
  command -v "$c" >/dev/null 2>&1 || die "$c not found - run this script in dom0"
done
command -v python3 >/dev/null 2>&1 || die "python3 not found"
python3 -c 'import qubesadmin' 2>/dev/null || die "qubesadmin python module not found - run this script in dom0"

VM_TABLE="$(python3 - <<'PYEOF' || die "failed to enumerate Qubes VMs via qubesadmin (see error above)"
import importlib
import pkgutil
import sys

import qubesadmin
for _sub in ("app", "base"):
    try:
        importlib.import_module("qubesadmin.%s" % _sub)
    except Exception:
        pass

IMPORT_ERRORS = []

def _instantiate(cls):
    try:
        return cls()
    except Exception:
        return None

def _walk(pred, module_hint=None):
    try:
        modules = list(pkgutil.walk_packages(qubesadmin.__path__, prefix="qubesadmin."))
    except Exception as e:
        IMPORT_ERRORS.append("walk: %s" % e)
        return None
    for mi in modules:
        if module_hint is not None and mi.name.rsplit(".", 1)[-1] != module_hint:
            continue
        try:
            mod = importlib.import_module(mi.name)
        except Exception as e:
            IMPORT_ERRORS.append("%s: %s" % (mi.name, e))
            continue
        for name in dir(mod):
            if name.startswith("_"):
                continue
            obj = getattr(mod, name)
            if isinstance(obj, type) and pred(name, obj):
                inst = _instantiate(obj)
                if inst is not None:
                    return inst
    return None

def _find_db():
    for modname in ("qubesadmin.app.qubesdb", "qubesadmin.base.qubesdb"):
        try:
            mod = importlib.import_module(modname)
        except Exception as e:
            IMPORT_ERRORS.append("%s: %s" % (modname, e))
            continue
        for name in dir(mod):
            if name.startswith("_"):
                continue
            obj = getattr(mod, name)
            if isinstance(obj, type) and "qubesdb" in name.lower():
                inst = _instantiate(obj)
                if inst is not None:
                    return inst
    return _walk(lambda n, o: "qubesdb" in n.lower(), module_hint="qubesdb")

def _find_app():
    for modname in ("qubesadmin.app", "qubesadmin.base", "qubesadmin"):
        try:
            mod = importlib.import_module(modname)
        except Exception:
            continue
        cls = getattr(mod, "Qubes", None)
        if isinstance(cls, type):
            inst = _instantiate(cls)
            if inst is not None:
                return inst
    return _walk(lambda n, o: n == "Qubes")

def _layout_dump():
    lines = ["qubesadmin layout (paste this if the error persists):"]
    try:
        lines.append("  qubesadmin: %s" % getattr(qubesadmin, "__file__", "?"))
    except Exception:
        pass
    for sub in ("app", "base", "app.qubesdb", "base.qubesdb"):
        try:
            m = importlib.import_module("qubesadmin.%s" % sub)
            lines.append("  qubesadmin.%s: %s" % (sub, getattr(m, "__file__", "?")))
            lines.append("    attrs: %s" % [a for a in dir(m) if not a.startswith("_")][:30])
        except Exception as e:
            lines.append("  qubesadmin.%s: %s" % (sub, e))
    for e in IMPORT_ERRORS[:5]:
        lines.append("  import failed: %s" % e)
    return "\n".join(lines)

app = _find_app()
rows = []
if app is not None:
    try:
        d = app.domains
        it = d.values() if isinstance(d, dict) else d
        for vm in it:
            running = 1 if vm.is_running() else 0
            active = 1 if (running or vm.is_paused()) else 0
            t = getattr(vm, "templatevm", None)
            if t is None:
                t = getattr(vm, "template", None) or ""
            tname = t.name if hasattr(t, "name") else (t if isinstance(t, str) else "")
            n = getattr(vm, "netvm", None)
            nname = n.name if hasattr(n, "name") else (n if isinstance(n, str) else "")
            rows.append((vm.name, running, active, tname, nname, getattr(vm, "klass", "") or ""))
        if not any(r[3] for r in rows):
            rows = []
    except Exception:
        rows = []
if not rows:
    db = _find_db()
    if db is not None:
        try:
            items = None
            if hasattr(db, "items"):
                try:
                    items = list(db.items())
                except Exception:
                    items = None
            if items is None:
                items = [(k, db[k]) for k in db.keys()]
            info = {}
            for k, v in items:
                if not isinstance(k, str) or not k.startswith("/vms/"):
                    continue
                name, _, prop = k[5:].partition("/")
                info.setdefault(name, {})[prop] = v
            for name, d in info.items():
                state = d.get("state", "Halted")
                rows.append((name, 1 if state == "Running" else 0,
                             1 if state in ("Running", "Paused") else 0,
                             d.get("template", ""), d.get("netvm", ""), d.get("klass", "")))
        except Exception as e:
            IMPORT_ERRORS.append("QubesDb unusable: %s" % e)
if not rows:
    sys.stderr.write(_layout_dump() + "\n")
    sys.stderr.write("no usable qubesadmin API found\n")
    sys.exit(1)
for r in sorted(rows, key=lambda x: x[0]):
    print("\t".join(str(x) for x in r))
PYEOF
)"

vm_exists()  { printf '%s\n' "$VM_TABLE" | cut -f1 | grep -qx -- "$1"; }
vm_active()  { printf '%s\n' "$VM_TABLE" | awk -F'\t' -v n="$1" '$1==n{print $3; exit}'; }
vm_template(){ printf '%s\n' "$VM_TABLE" | awk -F'\t' -v n="$1" '$1==n{print $4; exit}'; }
deps_of()    { printf '%s\n' "$VM_TABLE" | awk -F'\t' -v d="$1" '$4==d{print $1}'; }
net_deps_of(){ printf '%s\n' "$VM_TABLE" | awk -F'\t' -v d="$1" '$5==d{print $1}'; }
vm_running_now() {
  local out
  out="$(qvm-status "$1" 2>/dev/null)"
  if [[ -z "$out" ]]; then
    out="$(qvm-ls "$1" 2>/dev/null)"
  fi
  if [[ -z "$out" ]]; then
    die "cannot determine state of '$1' (qvm-status and qvm-ls both failed)"
  fi
  if printf '%s' "$out" | grep -qw "Running"; then echo 1; else echo 0; fi
}


REVERT=()
declare -A OLD_TPL=() NEW_TPL=() WAS_ACTIVE=()
while IFS=$'\t' read -r vm old new active; do
  [[ -z "${vm:-}" || "$vm" == "#"* ]] && continue
  if [[ -z "${old:-}" || -z "${new:-}" ]]; then
    warn "skipping malformed manifest line: $vm"
    continue
  fi
  if ! vm_exists "$vm"; then
    warn "VM $vm from the manifest no longer exists; skipping"
    continue
  fi
  if [[ "$vm" == "$USB_VM" ]]; then
    warn "$vm is the USB qube; not touching it"
    continue
  fi
  cur="$(vm_template "$vm")"
  if [[ "$cur" == "$old" ]]; then
    log "$vm is already on its old template ($old); skipping"
    continue
  fi
  if [[ "$cur" != "$new" ]]; then
    warn "$vm is on template '$cur' (expected '$new'); it was changed after the migration - skipping"
    continue
  fi
  REVERT+=("$vm")
  OLD_TPL["$vm"]="$old"
  NEW_TPL["$vm"]="$new"
  WAS_ACTIVE["$vm"]="${active:-0}"
done < "$MANIFEST"

[[ ${#REVERT[@]} -gt 0 ]] || { log "nothing to revert"; exit 0; }

for vm in "${REVERT[@]}"; do
  old="${OLD_TPL[$vm]}"
  vm_exists "$old" || die "old template $old is not installed; cannot revert $vm (reinstall the template or restore it from a 'qubes backup' first)"
done

info "reverting ${#REVERT[@]} VMs:"
for vm in "${REVERT[@]}"; do
  state=Stopped
  [[ "$(vm_active "$vm")" == 1 ]] && state=Active
  echo "     $vm:  ${NEW_TPL[$vm]}  ->  ${OLD_TPL[$vm]}   (state now: $state)"
done

if [[ $YES -eq 0 ]]; then
  warn "dom0 will be without network for a few minutes during the revert"
  read -r -p "Type YES to continue: " ans
  [[ "$ans" == "YES" ]] || die "aborted"
fi

# Determine the template property name on this Qubes release
TPL_PROP=""
probe_vm="${REVERT[0]}"
if qvm-prefs "$probe_vm" templatevm >/dev/null 2>&1; then TPL_PROP=templatevm
elif qvm-prefs "$probe_vm" template >/dev/null 2>&1; then TPL_PROP=template
else die "cannot determine the template property name on $probe_vm (tried 'templatevm' and 'template'); aborting"
fi
info "template property on this Qubes release: $TPL_PROP"

# Same dependency-aware stop as the migration: qvm-shutdown refuses to stop a
# net VM while other VMs are still connected to it, and can exit 0 while the VM
# keeps running - so stop dependents first and verify the VM actually stopped.
declare -A STOPPING=()
stop_vm() {
  local vm="$1" state i dep
  state="$(vm_running_now "$vm")" || die "cannot check whether '$vm' is running"
  [[ "$state" == 1 ]] || return 0
  [[ -n "${STOPPING[$vm]:-}" ]] && return 0
  STOPPING["$vm"]=1
  # first stop every VM connected to $vm (its netvm dependents) - they block it
  while IFS= read -r dep; do
    [[ -n "$dep" && "$dep" != "$USB_VM" ]] || continue
    stop_vm "$dep"
  done < <(net_deps_of "$vm")
  log "stopping $vm"
  qvm-shutdown "$vm" || warn "qvm-shutdown '$vm' reported an error; verifying it actually stopped"
  i=0
  while :; do
    state="$(vm_running_now "$vm")" || die "cannot check whether '$vm' is running"
    [[ "$state" != 1 ]] && break
    i=$((i + 1))
    [[ $i -ge 15 ]] && die "could not stop '$vm' (still running after 30s); aborting"
    sleep 2
  done
  # then stop its dispVM dependents (they do not block $vm, and $vm is now down)
  while IFS= read -r dep; do
    [[ -n "$dep" && "$dep" != "$USB_VM" ]] || continue
    stop_vm "$dep"
  done < <(deps_of "$vm")
  unset 'STOPPING[$vm]'
}

info "stopping VMs (their running dependents first, to satisfy the netvm chain)"
for vm in "${REVERT[@]}"; do stop_vm "$vm"; done

info "repointing VMs back to their old templates (all stopped now)"
for vm in "${REVERT[@]}"; do
  log "repointing $vm: $TPL_PROP -> ${OLD_TPL[$vm]}"
  qvm-prefs "$vm" "$TPL_PROP" "${OLD_TPL[$vm]}"
done

declare -A STARTED=() VISITING=()
# A VM should be restarted if it was active before the migration (manifest) or is
# active now (post-migration). The manifest only records the repointed VMs, so
# the dependents (firewalls, their AppVM clients) are recovered from the current
# state - the migration restarts exactly the dependents that were running.
should_start() {
  [[ "${WAS_ACTIVE[$1]:-0}" == 1 || "$(vm_active "$1")" == 1 ]]
}
# start a VM if it should be, then recurse into the VMs that depend on it.
# VISITING guards against dependency cycles (a dvm whose netvm is one of its
# own dispVM dependents), which would otherwise recurse forever.
start_tree() {
  local vm="$1" dep
  [[ "$vm" == "$USB_VM" ]] && return 0
  [[ -n "${VISITING[$vm]:-}" ]] && return 0
  VISITING["$vm"]=1
  if [[ -z "${STARTED[$vm]:-}" ]] && should_start "$vm"; then
    log "starting $vm"
    qvm-start "$vm"
    STARTED["$vm"]=1
  fi
  while IFS= read -r dep; do
    [[ -n "$dep" && "$dep" != "$USB_VM" ]] || continue
    start_tree "$dep"
  done < <(net_deps_of "$vm")
  while IFS= read -r dep; do
    [[ -n "$dep" && "$dep" != "$USB_VM" ]] || continue
    start_tree "$dep"
  done < <(deps_of "$vm")
  unset 'VISITING[$vm]'
}
info "starting network VMs on the old base"
for vm in "${REVERT[@]}"; do
  [[ "$vm" == sys-* && "$vm" != *-dvm && "$vm" != "$USB_VM" ]] || continue
  should_start "$vm" || continue
  log "starting $vm"
  qvm-start "$vm"
  STARTED["$vm"]=1
done
info "starting disposable templates so their root rebuilds from the old template"
for vm in "${REVERT[@]}"; do
  [[ "$vm" == *-dvm ]] || continue
  log "starting $vm (rebuilds its root from the old template)"
  qvm-start "$vm"
  STARTED["$vm"]=1
done
info "restarting dependents on the old base (firewalls, the AppVMs that use them, ...)"
for vm in "${REVERT[@]}"; do
  start_tree "$vm"
done

info "waiting for dom0 network"
i=0
until ping -c1 -W2 1.1.1.1 >/dev/null 2>&1; do
  i=$((i + 1))
  [[ $i -ge 30 ]] && { warn "no network 60s after the revert - check the sys-net/sys-firewall chain (qvm-ls)"; break; }
  sleep 2
done
[[ $i -lt 30 ]] && log "dom0 network is up"

info "done. summary:"
echo "     reverted VMs:   ${REVERT[*]}"
echo "     manifest:       $MANIFEST"
echo "     note: $USB_VM (if it was running) stays on its current base until its next restart"
echo "     re-run the migration at any time:  migrate-template.sh --apply"
