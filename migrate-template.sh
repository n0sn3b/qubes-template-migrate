#!/usr/bin/env bash
# migrate-template.sh - move Qubes OS 4.3 qubes to new templates, carrying over
# the packages you installed in the old templates, with a network-safe
# stop / repoint / start sequence. Run in dom0.
set -euo pipefail
export LC_ALL=C   # stable sort order for comm

PROG="$(basename "$0")"
APPLY=0
YES=0
SKIP_CAPTURE=0
RESTART_USB=0
NO_EDIT=0
WORKDIR="$(pwd)"
SET_DEFAULT=""
USB_VM=sys-usb
SHUTDOWN_TIMEOUT=120
MAPPINGS=()
EXCLUDE_RE='^(kernel|kernel-core|kernel-modules|kernel-modules-core|kernel-modules-internal|kernel-devel|kernel-headers)(-|$)|-debuginfo$|^gpg-pubkey$|^linux-(image|headers|modules)-'

C_OK=$'\e[1;32m'; C_INFO=$'\e[1;36m'; C_WARN=$'\e[1;33m'; C_ERR=$'\e[1;31m'; C_RST=$'\e[0m'
log()  { echo "${C_OK}[ ok ]${C_RST} $*"; }
info() { echo "${C_INFO}[ .. ]${C_RST} $*"; }
warn() { echo "${C_WARN}[warn]${C_RST} $*" >&2; }
die()  { echo "${C_ERR}[fail]${C_RST} $*" >&2; exit 1; }
confirm() {  # $1 = prompt; aborts unless the user types exactly YES
  local ans
  read -r -p "$1" ans || die "confirmation interrupted"
  [[ "$ans" == "YES" ]] || die "aborted by user"
}
interactive() { [[ $YES -eq 0 && -t 0 ]]; }

usage() {
  cat <<EOF
$PROG - migrate Qubes OS 4.3 qubes between templates without losing the
packages you installed, with a network-safe order for sys-net/sys-firewall.
Works with Fedora (dnf5) and Debian (apt) templates; old and new template of
a mapping must use the same package manager.

Order of operations (with --apply):
  1. capture the key apps of each old template: packages installed on
     request that nothing else depends on (Fedora: dnf --userinstalled and
     --leaves; Debian: apt-mark showmanual filtered by apt-cache rdepends);
     dependencies are left out because they are pulled in again
  2. show / edit / confirm the packages missing from each new template,
     install them (dnf --skip-unavailable / apt-get), report anything that did not
     install, then shut the new template down and wait until it is halted
  3. stop every affected qube plus every running qube that depends on it
     (netvm clients, disposables), in one 'qvm-shutdown --wait' call;
     preloaded disposables are paused via preload-dispvm-max=0 and restored
  4. repoint the affected qubes to their new template (all halted, verified)
  5. start again every qube that was running before (qvm-start
     --skip-if-running; Qubes brings up the netvm chain by itself)
  6. check that networking works from a restarted qube
  7. with --restart-sys-usb: same stop/repoint/start for the USB qube and,
     if it is a disposable, its disposable template
  8. check each restarted qube reports the new template's release
  9. stop the old templates this script started, optional default
     template, .sls files

The USB qube ($USB_VM by default, --usb-vm to change) is NEVER stopped unless
you pass --restart-sys-usb. If it (or its disposable template) uses an old
template, it is left on the old template and reported at the end.

Usage: $PROG [options]

Options:
  --apply               execute (default is dry-run: show the plan, change nothing)
  --yes                 no interactive prompts (aborts on anything suspicious)
  --old OLD=NEW         template mapping, repeatable
                        defaults: fedora-43=fedora-44-gnome
                                  fedora-43-minimal=fedora-44-minimal
                        e.g. Debian: --old debian-12-xfce=debian-13-xfce
  --skip-capture        do not capture/install packages (only repoint);
                        an existing <workdir>/capture/<old>.packages.txt is still used
  --usb-vm NAME         the USB qube (default: sys-usb)
  --restart-sys-usb     also migrate/restart the USB qube (USB devices,
                        including a USB keyboard, drop for a few seconds)
  --no-edit             do not open the package list in an editor
  --set-default TPL     set the global default template to TPL (qubes-prefs)
  --workdir DIR         where package lists, manifest and .sls files go (default: cwd)
  -h, --help            this help

Rollback of one qube:  qvm-shutdown --wait <vm> && qvm-prefs <vm> template <old-template>
Every repoint is recorded in <workdir>/migration-manifest.txt.
Run 'qubes backup' before using --apply.
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --apply) APPLY=1 ;;
    --yes) YES=1 ;;
    --skip-capture) SKIP_CAPTURE=1 ;;
    --restart-sys-usb) RESTART_USB=1 ;;
    --no-edit) NO_EDIT=1 ;;
    --usb-vm) [[ $# -ge 2 ]] || die "missing value for $1"; USB_VM="$2"; shift ;;
    --set-default) [[ $# -ge 2 ]] || die "missing value for $1"; SET_DEFAULT="$2"; shift ;;
    --workdir) [[ $# -ge 2 ]] || die "missing value for $1"; WORKDIR="$2"; shift ;;
    --old) [[ $# -ge 2 ]] || die "missing value for $1"; MAPPINGS+=("$2"); shift ;;
    -h|--help) usage; exit 0 ;;
    *) usage; die "unknown option: $1" ;;
  esac
  shift
done
[[ ${#MAPPINGS[@]} -gt 0 ]] || MAPPINGS=(fedora-43=fedora-44-gnome fedora-43-minimal=fedora-44-minimal)

for c in qvm-prefs qvm-run qvm-start qvm-shutdown qvm-kill qvm-unpause qvm-check qvm-ls qvm-features qubes-prefs python3; do
  command -v "$c" >/dev/null 2>&1 || die "$c not found - run this script in dom0"
done

# --- inventory ---------------------------------------------------------------
# One line per qube: name|state|template|netvm|class|is_preload|template_for_dispvms
# ('|' rather than tab: bash 'read' collapses consecutive tabs, which shifted
# columns whenever a field was empty.)
VM_TABLE="$(python3 - <<'PYEOF'
import qubesadmin

app = qubesadmin.Qubes()

def prop(vm, name):
    try:
        value = getattr(vm, name)
    except Exception:
        return ""
    return "" if value is None else str(value)

for vm in sorted(app.domains, key=lambda v: v.name):
    if vm.klass == "AdminVM":
        continue
    print("|".join([
        vm.name,
        vm.get_power_state(),
        prop(vm, "template"),
        prop(vm, "netvm"),
        vm.klass,
        "1" if prop(vm, "is_preload") == "True" else "0",
        "1" if prop(vm, "template_for_dispvms") == "True" else "0",
    ]))
PYEOF
)" || die "could not list qubes via qubesadmin"

col()          { awk -F'|' -v n="$1" -v c="$2" '$1==n{print $c; exit}' <<<"$VM_TABLE"; }
vm_exists()    { [[ -n "$(col "$1" 1)" ]]; }
initial_state(){ col "$1" 2; }
template_of()  { col "$1" 3; }
netvm_of()     { col "$1" 4; }
klass_of()     { col "$1" 5; }
is_preload()   { [[ "$(col "$1" 6)" == 1 ]]; }
is_dvm()       { [[ "$(col "$1" 7)" == 1 ]]; }
was_active()   { local s; s="$(initial_state "$1")"; [[ -n "$s" && "$s" != Halted ]]; }
net_clients()  { awk -F'|' -v d="$1" '$4==d{print $1}' <<<"$VM_TABLE"; }
dispvms_of()   { awk -F'|' -v d="$1" '$3==d && $5=="DispVM"{print $1}' <<<"$VM_TABLE"; }
exists_now()   { qvm-check -q -- "$1" >/dev/null 2>&1; }
state_now() {  # Halted | Running | Paused | Transient | ... | Gone
  if ! exists_now "$1"; then echo Gone; return; fi
  qvm-ls --raw-data --fields STATE -- "$1" 2>/dev/null || echo Unknown
}

# qvm-run in argument mode (no shell in the qube, so no quoting problems) and
# without GUI forwarding (no wait for a GUI session).
vmrun()      { local vm="$1"; shift; qvm-run --pass-io --no-gui "$vm" -- "$@" </dev/null; }
vmrun_root() { local vm="$1"; shift; qvm-run --pass-io --no-gui --user root "$vm" -- "$@" </dev/null; }
wait_ready() {
  local _
  for _ in $(seq 1 30); do vmrun "$1" true >/dev/null 2>&1 && return 0; sleep 2; done
  return 1
}
os_release() {  # $1 vm, $2 = extra qvm-run flag (e.g. --no-autostart) or empty
  local vm="$1" flag="${2:-}" out
  out="$(qvm-run --pass-io --no-gui ${flag:+"$flag"} "$vm" -- grep -h '^PRETTY_NAME=' /etc/os-release </dev/null 2>/dev/null || true)"
  printf '%s\n' "$out" | sed -E 's/^PRETTY_NAME=//; s/"//g' | tail -1
}
# --- package-manager backends (Fedora: dnf5, Debian: apt) ---------------------
pkg_family() {  # $1 running template -> dnf | apt | unknown
  if vmrun "$1" test -x /usr/bin/dnf >/dev/null 2>&1; then echo dnf
  elif vmrun "$1" test -x /usr/bin/apt-get >/dev/null 2>&1; then echo apt
  else echo unknown; fi
}
clean_names() { grep -E '^[A-Za-z0-9._+-]+$' | sort -u || true; }
installed_names() {  # $1 vm, $2 family -> every installed package
  # shellcheck disable=SC2016  # ${...} below is a dpkg-query format, not a shell variable
  case "$2" in
    dnf) { vmrun "$1" rpm -qa --qf '%{NAME}\n' 2>/dev/null || true; } | clean_names ;;
    apt) { vmrun "$1" dpkg-query -W -f '${db:Status-Abbrev} ${Package}\n' 2>/dev/null || true; } \
           | awk '$1=="ii"{print $2}' | clean_names ;;
  esac
}
user_names() {  # $1 vm, $2 family -> packages installed on request (not as dependencies)
  case "$2" in
    dnf) { vmrun_root "$1" dnf -q repoquery --installed --userinstalled --qf '%{name}\n' 2>/dev/null || true; } | clean_names ;;
    apt) { vmrun "$1" apt-mark showmanual 2>/dev/null || true; } | clean_names ;;
  esac
}
leaf_names() {  # $1 vm, $2 family, $3 file of candidates -> those no installed package depends on
  local vm="$1" fam="$2" cand=()
  case "$fam" in
    dnf) { vmrun_root "$vm" dnf -q repoquery --installed --leaves --qf '%{name}\n' 2>/dev/null || true; } | clean_names ;;
    apt)
      # apt has no 'leaves'; ask for installed reverse dependencies (Depends,
      # Pre-Depends, Recommends) of each candidate and keep those with none.
      mapfile -t cand < "$3"
      [[ ${#cand[@]} -gt 0 ]] || return 0
      { vmrun "$vm" apt-cache rdepends --installed --no-suggests --no-conflicts --no-breaks \
          --no-replaces --no-enhances "${cand[@]}" 2>/dev/null || true; } \
        | awk '/^[^ ]/ && $0 != "Reverse Depends:" {cur=$1; seen[cur]=1; next}
               /^ / && cur != "" {has[cur]=1}
               END {for (p in seen) if (!has[p]) print p}' | clean_names ;;
  esac
}
install_pkgs() {  # $1 vm, $2 family, $3 file of names; the caller checks the result
  local vm="$1" fam="$2" file="$3" pkgs=() p
  mapfile -t pkgs < "$file"
  case "$fam" in
    dnf) vmrun_root "$vm" dnf -y install --skip-unavailable "${pkgs[@]}" ;;
    apt)
      local apt=(env DEBIAN_FRONTEND=noninteractive apt-get -y -q
                 -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold)
      vmrun_root "$vm" "${apt[@]}" update || warn "apt-get update failed in $vm; using cached package lists"
      # apt-get install fails as a whole on one unknown name: drop names apt
      # does not know, and fall back to one package at a time if it still fails.
      { vmrun "$vm" apt-cache pkgnames 2>/dev/null || true; } | clean_names > "$file.known"
      mapfile -t pkgs < <(comm -12 "$file" "$file.known")
      [[ ${#pkgs[@]} -gt 0 ]] || return 1
      if ! vmrun_root "$vm" "${apt[@]}" install "${pkgs[@]}"; then
        warn "apt-get install failed as a batch; retrying one package at a time"
        for p in "${pkgs[@]}"; do
          vmrun_root "$vm" "${apt[@]}" install "$p" >/dev/null 2>&1 || warn "  could not install: $p"
        done
      fi ;;
  esac
}

# --- plan ----------------------------------------------------------------------
declare -A NEW_FOR=() OLD_FOR=()
for m in "${MAPPINGS[@]}"; do
  [[ "$m" =~ ^[A-Za-z0-9._-]+=[A-Za-z0-9._-]+$ ]] || die "bad mapping (want OLD=NEW): $m"
  new="${m#*=}"
  vm_exists "$new" || die "new template '$new' not installed (qvm-template install it first)"
  [[ "$(klass_of "$new")" == TemplateVM ]] || die "'$new' is not a TemplateVM"
done

affected=()
while IFS='|' read -r name _state tmpl _rest; do
  [[ -n "$tmpl" ]] || continue
  for m in "${MAPPINGS[@]}"; do
    if [[ "$tmpl" == "${m%%=*}" ]]; then
      affected+=("$name"); NEW_FOR["$name"]="${m#*=}"; OLD_FOR["$name"]="${m%%=*}"
    fi
  done
done <<<"$VM_TABLE"

# The USB qube, or the disposable template it is based on, is handled apart.
usb_tpl=""
vm_exists "$USB_VM" && usb_tpl="$(template_of "$USB_VM")"
main=(); deferred=()
for vm in "${affected[@]}"; do
  if [[ "$vm" == "$USB_VM" || ( -n "$usb_tpl" && "$vm" == "$usb_tpl" && "$(klass_of "$USB_VM")" == DispVM ) ]]; then
    deferred+=("$vm")
  else
    main+=("$vm")
  fi
done

# Print every qube that must be halted to repoint the given roots: the roots
# plus, recursively, their running netvm clients and disposables. The USB qube
# is only included when ALLOW_USB=1.
ALLOW_USB=0
collect_stop_set() {
  local -A seen=()
  local queue=("$@") vm dep
  while [[ ${#queue[@]} -gt 0 ]]; do
    vm="${queue[0]}"; queue=("${queue[@]:1}")
    [[ -z "${seen[$vm]:-}" ]] || continue
    seen["$vm"]=1
    printf '%s\n' "$vm"
    while IFS= read -r dep; do
      [[ -n "$dep" ]] || continue
      [[ "$dep" == "$USB_VM" && $ALLOW_USB -eq 0 ]] && continue
      if was_active "$dep"; then queue+=("$dep"); fi
    done < <(net_clients "$vm"; dispvms_of "$vm")
  done
}

info "mappings:"
for m in "${MAPPINGS[@]}"; do echo "     ${m%%=*}  ->  ${m#*=}"; done
info "qubes to repoint (${#affected[@]}):"
for vm in "${affected[@]}"; do echo "     $vm  ->  ${NEW_FOR[$vm]}  ($(initial_state "$vm"))"; done
[[ ${#affected[@]} -gt 0 ]] || { warn "no qubes use the old templates; nothing to do"; exit 0; }

if [[ ${#main[@]} -gt 0 ]]; then
  ALLOW_USB=0
  mapfile -t preview < <(collect_stop_set "${main[@]}")
  info "qubes that will be halted (running ones are restarted afterwards):"
  for vm in "${preview[@]}"; do
    note=""
    is_preload "$vm" && note=" [preloaded disposable, recreated by Qubes]"
    [[ "$(klass_of "$vm")" == DispVM ]] && ! is_preload "$vm" && note=" [disposable]"
    was_active "$vm" && echo "     $vm  ($(initial_state "$vm"))$note"
  done
  unnamed=0
  for vm in "${preview[@]}"; do
    [[ "$(klass_of "$vm")" == DispVM ]] && was_active "$vm" && ! is_preload "$vm" && unnamed=1
  done
  [[ $unnamed -eq 0 ]] || warn "running disposables listed above are destroyed if unnamed (save their work first)"
fi
if [[ ${#deferred[@]} -gt 0 ]]; then
  if [[ $RESTART_USB -eq 1 ]]; then
    info "USB step (--restart-sys-usb): ${deferred[*]} will be repointed and $USB_VM restarted"
  else
    warn "left on the old template because the USB qube depends on them: ${deferred[*]}"
    warn "  (rerun later with --restart-sys-usb to migrate them)"
  fi
fi

if [[ $APPLY -eq 0 ]]; then
  warn "dry-run mode: nothing was changed (rerun with --apply to execute)"
  exit 0
fi
if [[ $YES -eq 0 ]]; then
  warn "about to repoint ${#affected[@]} qubes; networking is down for a few minutes"
  warn "make sure a 'qubes backup' exists before continuing"
  confirm "Type YES to continue: "
fi

mkdir -p "$WORKDIR"
CAPTURE_DIR="$WORKDIR/capture"
MANIFEST="$WORKDIR/migration-manifest.txt"
mkdir -p "$CAPTURE_DIR"
DEFAULT_DISPVM="$(qubes-prefs default_dispvm 2>/dev/null || true)"

# --- failure safety ----------------------------------------------------------------
declare -A PRELOAD_SAVED=()
RESTART=()          # qubes to bring back if we abort after stopping them
RESTORE_NEEDED=0
restore_preload() {
  local t
  for t in "${!PRELOAD_SAVED[@]}"; do
    if qvm-features "$t" preload-dispvm-max "${PRELOAD_SAVED[$t]}"; then
      log "restored preload-dispvm-max=${PRELOAD_SAVED[$t]} on $t"
    else
      warn "could not restore preload-dispvm-max=${PRELOAD_SAVED[$t]} on $t; set it by hand"
    fi
    unset 'PRELOAD_SAVED[$t]'
  done
}
on_exit() {
  local rc=$? vm
  [[ $rc -ne 0 ]] || return 0
  restore_preload || true
  if [[ $RESTORE_NEEDED -eq 1 ]]; then
    warn "aborted mid-migration: restarting the qubes that were running"
    for vm in "${RESTART[@]}"; do
      exists_now "$vm" && { qvm-start --skip-if-running "$vm" || warn "could not start $vm"; }
    done
    warn "see $MANIFEST for what was already repointed"
  fi
}
trap on_exit EXIT

zero_preload() {  # stop Qubes from keeping preloaded disposables of $1 during the switch
  local t="$1" v
  [[ -z "${PRELOAD_SAVED[$t]:-}" ]] || return 0
  v="$(qvm-features "$t" preload-dispvm-max 2>/dev/null || true)"
  [[ -n "$v" && "$v" != 0 ]] || return 0
  PRELOAD_SAVED["$t"]="$v"
  info "disabling preloaded disposables of $t during the switch (was $v)"
  qvm-features "$t" preload-dispvm-max 0
}

# --- 1. capture ------------------------------------------------------------------
declare -A OLD_STARTED=() FAMILY=()
if [[ $SKIP_CAPTURE -eq 0 ]]; then
  for m in "${MAPPINGS[@]}"; do
    old="${m%%=*}"
    list="$CAPTURE_DIR/$old.packages.txt"
    if ! vm_exists "$old"; then
      warn "template $old not found; skipping capture (put a list in $list to still install it)"
      continue
    fi
    if [[ "$(state_now "$old")" == Halted ]]; then OLD_STARTED["$old"]=1; fi
    qvm-start --skip-if-running "$old"
    wait_ready "$old" || die "'$old' does not answer qvm-run (did it boot?)"
    fam="$(pkg_family "$old")"
    [[ "$fam" != unknown ]] || die "'$old' has neither dnf nor apt-get; only Fedora and Debian templates are supported"
    FAMILY["$old"]="$fam"
    # Key apps = packages installed on request that nothing else depends on.
    # Everything else is a dependency the package manager pulls in again.
    info "capturing installed apps from $old ($fam)"
    installed_names "$old" "$fam" > "$CAPTURE_DIR/$old.installed.txt"
    user_names "$old" "$fam" > "$CAPTURE_DIR/$old.userinstalled.txt"
    ui="$CAPTURE_DIR/$old.userinstalled.txt"; lv="$CAPTURE_DIR/$old.leaves.txt"
    [[ -s "$ui" ]] || { warn "no user-installed list from $old; using all installed packages"; ui="$CAPTURE_DIR/$old.installed.txt"; }
    leaf_names "$old" "$fam" "$ui" > "$lv"
    if [[ -s "$lv" ]]; then
      comm -12 "$ui" "$lv" > "$CAPTURE_DIR/$old.apps.txt"
    else
      warn "no leaf list from $old; dependencies will not be filtered out"
      cp "$ui" "$CAPTURE_DIR/$old.apps.txt"
    fi
    src="$CAPTURE_DIR/$old.apps.txt"
    info "$old: $(wc -l < "$CAPTURE_DIR/$old.installed.txt") installed, $(wc -l < "$ui") user-installed, $(wc -l < "$src") key apps"
    { grep -vE "$EXCLUDE_RE" "$src" || true; } | sort -u > "$list"
    if [[ ! -s "$list" ]]; then
      warn "captured 0 packages from '$old'; repointing would drop every app installed in it"
      [[ $YES -eq 0 ]] || die "empty capture for '$old' with --yes; refusing to continue"
      confirm "Continue anyway with an empty capture for '$old'? (type YES): "
    else
      log "captured $(wc -l < "$list") packages from $old"
    fi
  done
fi

# --- 2. install into the new templates, then halt them ---------------------------
declare -A REF_RELEASE=()
for m in "${MAPPINGS[@]}"; do
  old="${m%%=*}"; new="${m#*=}"
  list="$CAPTURE_DIR/$old.packages.txt"
  qvm-start --skip-if-running "$new"
  wait_ready "$new" || die "'$new' does not answer qvm-run (did it boot?)"
  REF_RELEASE["$new"]="$(os_release "$new")"
  info "$new provides: ${REF_RELEASE[$new]:-unknown release}"

  if [[ -s "$list" ]]; then
    fam="$(pkg_family "$new")"
    [[ "$fam" != unknown ]] || die "'$new' has neither dnf nor apt-get"
    if [[ -n "${FAMILY[$old]:-}" && "${FAMILY[$old]}" != "$fam" ]]; then
      die "$old uses ${FAMILY[$old]} but $new uses $fam: package names do not carry over (use --skip-capture to only repoint)"
    fi
    installed_names "$new" "$fam" > "$CAPTURE_DIR/$new.installed.txt"
    todo="$CAPTURE_DIR/$new.install.txt"
    comm -13 "$CAPTURE_DIR/$new.installed.txt" "$list" > "$todo"
    if [[ -s "$todo" ]]; then
      info "packages to add to $new ($(wc -l < "$todo")):"
      sed 's/^/    /' "$todo"
      if [[ $NO_EDIT -eq 0 ]] && interactive; then
        editor="${EDITOR:-$(command -v nano || command -v vi || true)}"
        if [[ -n "$editor" ]]; then
          info "edit the list (delete a line to skip a package, add one to include): $todo"
          $editor "$todo" || warn "editor exited with an error; using the list as it is"
        fi
      fi
      { grep -E '^[A-Za-z0-9._+-]+$' "$todo" || true; } | sort -u > "$todo.clean"
      mv "$todo.clean" "$todo"
    fi
    if [[ -s "$todo" ]]; then
      if interactive; then
        info "final list for $new ($(wc -l < "$todo")):"
        sed 's/^/    /' "$todo"
        confirm "Install these into '$new'? (type YES): "
      fi
      info "installing into $new ($fam output follows)"
      install_pkgs "$new" "$fam" "$todo" \
        || warn "$fam reported an error; checking what actually got installed"
      installed_names "$new" "$fam" > "$CAPTURE_DIR/$new.installed-after.txt"
      comm -23 "$todo" "$CAPTURE_DIR/$new.installed-after.txt" > "$CAPTURE_DIR/$new.missing.txt"
      n_todo=$(wc -l < "$todo"); n_miss=$(wc -l < "$CAPTURE_DIR/$new.missing.txt")
      if [[ $n_miss -eq $n_todo ]]; then
        die "none of the $n_todo packages got installed into $new; aborting before any qube is touched"
      fi
      log "installed $((n_todo - n_miss)) of $n_todo packages into $new"
      if [[ $n_miss -gt 0 ]]; then
        warn "not installed into $new ($n_miss, renamed or retired in the new release?):"
        sed 's/^/    /' "$CAPTURE_DIR/$new.missing.txt" >&2
        warn "list saved to $CAPTURE_DIR/$new.missing.txt"
        if interactive; then confirm "Continue the migration without them? (type YES): "; fi
      fi
    else
      log "nothing to add to $new"
    fi
  fi

  # Qubes only exposes template changes to qubes started after the template has
  # fully shut down, so wait for it and verify.
  info "shutting down $new so its changes are committed"
  qvm-shutdown --wait --timeout "$SHUTDOWN_TIMEOUT" "$new" || true
  [[ "$(state_now "$new")" == Halted ]] || die "'$new' did not halt; aborting before any qube is touched"
done

# --- 3-5. stop, repoint, restart ------------------------------------------------------
if [[ -s "$MANIFEST" ]]; then mv -- "$MANIFEST" "$MANIFEST.bak"; info "previous manifest saved as $MANIFEST.bak"; fi
{
  echo "# migration manifest created $(date -u +%Y-%m-%dT%H:%M:%SZ) by $PROG"
  printf '# vm\told_template\tnew_template\twas_active\n'
} > "$MANIFEST"
record_repoint() {
  local a=0
  was_active "$1" && a=1
  printf '%s\t%s\t%s\t%s\n' "$1" "${OLD_FOR[$1]}" "${NEW_FOR[$1]}" "$a" >> "$MANIFEST"
}

RESTARTED=()
migrate_group() {  # $1 = include the USB qube (0/1); rest = qubes to repoint
  ALLOW_USB="$1"; shift
  local roots=("$@") set=() live=() vm s
  mapfile -t set < <(collect_stop_set "${roots[@]}")

  # Keep Qubes from preloading new disposables while we stop things: for every
  # dvm being repointed, and every dvm whose preloaded disposables we stop.
  local dvms=() t
  for vm in "${roots[@]}"; do if is_dvm "$vm"; then dvms+=("$vm"); fi; done
  for vm in "${set[@]}"; do if is_preload "$vm"; then dvms+=("$(template_of "$vm")"); fi; done
  for t in $(printf '%s\n' "${dvms[@]}" | sort -u); do
    zero_preload "$t"
    if [[ -n "$DEFAULT_DISPVM" && "$t" == "$DEFAULT_DISPVM" ]]; then zero_preload dom0; fi
  done

  RESTART=()
  for vm in "${set[@]}"; do
    if was_active "$vm" && ! is_preload "$vm"; then RESTART+=("$vm"); fi
  done
  RESTORE_NEEDED=1

  for vm in "${set[@]}"; do
    s="$(state_now "$vm")"
    case "$s" in Halted|Gone) continue ;; esac
    if is_preload "$vm"; then qvm-kill "$vm" >/dev/null 2>&1 || true; continue; fi
    if [[ "$s" == Paused ]]; then qvm-unpause "$vm"; fi
    live+=("$vm")
  done
  if [[ ${#live[@]} -gt 0 ]]; then
    info "stopping: ${live[*]}"
    qvm-shutdown --wait --timeout "$SHUTDOWN_TIMEOUT" "${live[@]}" \
      || warn "qvm-shutdown reported an error; checking states"
  fi
  for vm in "${set[@]}"; do
    s="$(state_now "$vm")"
    [[ "$s" == Halted || "$s" == Gone ]] \
      || die "'$vm' is still $s (a qube outside this list may still use it as netvm); aborting before repointing"
  done

  for vm in "${roots[@]}"; do
    qvm-prefs "$vm" template "${NEW_FOR[$vm]}"
    log "repointed $vm: template -> ${NEW_FOR[$vm]}"
    record_repoint "$vm"
  done
  restore_preload

  for vm in "${RESTART[@]}"; do
    exists_now "$vm" || continue   # unnamed disposables are gone for good
    log "starting $vm"
    if qvm-start --skip-if-running "$vm"; then RESTARTED+=("$vm"); else warn "could not start $vm; start it by hand"; fi
  done
  RESTORE_NEEDED=0
}

if [[ ${#main[@]} -gt 0 ]]; then
  info "switching qubes to the new templates"
  migrate_group 0 "${main[@]}"
fi
if [[ ${#deferred[@]} -gt 0 && $RESTART_USB -eq 1 ]]; then
  warn "USB step: devices attached to $USB_VM (including a USB keyboard) drop for a few seconds"
  migrate_group 1 "${deferred[@]}"
fi

# --- 6. network check (dom0 has no network; test from a restarted qube) ---------------
probe=""
for vm in "${RESTARTED[@]}"; do
  if [[ -n "$(netvm_of "$vm")" && "$(klass_of "$vm")" == AppVM ]] && ! is_dvm "$vm"; then probe="$vm"; break; fi
done
if [[ -n "$probe" ]]; then
  info "checking networking from $probe"
  ok=0
  for _ in $(seq 1 30); do
    if qvm-run --pass-io --no-gui --no-autostart "$probe" -- getent hosts qubes-os.org </dev/null >/dev/null 2>&1; then ok=1; break; fi
    sleep 2
  done
  if [[ $ok -eq 1 ]]; then log "networking works from $probe"; else warn "no DNS from $probe after 60s - check the sys-net/sys-firewall chain"; fi
fi

# --- 8. release check -------------------------------------------------------------
info "checking that restarted qubes run the new release"
for vm in "${RESTARTED[@]}"; do
  new="${NEW_FOR[$vm]:-}"
  if [[ -z "$new" ]]; then
    t="$(template_of "$vm")"
    if [[ -n "$t" ]]; then new="${NEW_FOR[$t]:-}"; fi
  fi
  [[ -n "$new" && -n "${REF_RELEASE[$new]:-}" ]] || continue
  rel="$(os_release "$vm" --no-autostart)"
  if [[ "$rel" == "${REF_RELEASE[$new]}" ]]; then
    log "$vm: $rel"
  else
    warn "$vm reports '${rel:-nothing}' but $new provides '${REF_RELEASE[$new]}'"
    warn "  fix: qvm-shutdown --wait $new; qvm-shutdown --wait $vm; qvm-start $vm"
  fi
done

# --- 9. cleanup and extras -------------------------------------------------------------
for old in "${!OLD_STARTED[@]}"; do
  log "stopping $old (it was halted before the migration)"
  qvm-shutdown "$old" || warn "could not stop $old; stop it when convenient"
done

if [[ -n "$SET_DEFAULT" ]]; then
  log "setting the global default template to $SET_DEFAULT"
  qubes-prefs default_template "$SET_DEFAULT" || warn "could not set it; use Qubes Global Settings"
fi

for m in "${MAPPINGS[@]}"; do
  old="${m%%=*}"; new="${m#*=}"
  src="$CAPTURE_DIR/$old.packages.txt"
  [[ -s "$src" ]] || continue
  sls="$WORKDIR/$new.packages.sls"
  {
    echo "template_${new}_packages:"
    echo "  pkg.installed:"
    echo "    - pkgs:"
    sed 's/^/      - /' "$src"
  } > "$sls"
  log "wrote $sls"
done

info "done"
echo "     repointed:     $(cut -f1 "$MANIFEST" | grep -v '^#' | paste -sd' ' -)"
echo "     manifest:      $MANIFEST"
echo "     package lists: $CAPTURE_DIR/"
if [[ ${#deferred[@]} -gt 0 && $RESTART_USB -eq 0 ]]; then
  echo "     NOT migrated (USB qube depends on them): ${deferred[*]}"
  echo "       rerun with --restart-sys-usb when a short USB drop is acceptable"
fi
echo "     rollback one qube: qvm-shutdown --wait <vm> && qvm-prefs <vm> template <old-template>"
echo "     keep the old templates until you have checked your apps (and have a backup)"
