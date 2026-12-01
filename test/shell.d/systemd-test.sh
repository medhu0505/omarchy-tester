#!/bin/bash

set -euo pipefail

source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/base-test.sh"

if grep -rlE '^(Path[A-Za-z]+|DirectoryNotEmpty)=.*/usr/share/omarchy/migrations' "$ROOT/default/systemd/user" >/dev/null 2>&1; then
  fail "a user unit watches the migration directory again; the notifier must stay login-only"
fi
pass "no unit watches the migration directory, so package updates cannot trigger the notifier"

# Hyprland lives in session.slice/wayland-wm@hyprland.desktop.service. Marking
# any ancestor of that as a kill candidate puts the compositor back in the
# victim pool, which is the crash this whole thing exists to prevent.
oomd_slice="$ROOT/default/systemd/user/app.slice.d/10-oomd.conf"
candidates=$(grep -rlE '^ManagedOOM(MemoryPressure|Swap)=kill' "$ROOT/default/systemd" "$ROOT/etc/systemd" 2>/dev/null || true)
[[ $candidates == "$oomd_slice" ]] ||
  fail "systemd-oomd kill candidacy must be set on app.slice and nowhere else: $candidates"
pass "only user app scopes are systemd-oomd kill candidates"

recover="$ROOT/bin/omarchy-system-login-recover"
tmpdir=$(mktemp -d)
trap 'rm -rf "$tmpdir"' EXIT

mock_bin="$tmpdir/bin"
call_log="$tmpdir/systemctl-calls"
mkdir -p "$mock_bin"

# DM_STATE is the display manager's: active, failed or inactive.
cat >"$mock_bin/systemctl" <<SH
#!/bin/bash
printf '%s\n' "\$*" >>"$call_log"
case \$1 in
  is-active) [[ \${DM_STATE:-active} == "active" ]] ;;
  is-failed) [[ \${DM_STATE:-active} == "failed" ]] ;;
esac
SH

cat >"$mock_bin/loginctl" <<'SH'
#!/bin/bash
if [[ ${LOGINCTL_FAIL:-0} == "1" ]]; then
  exit 1
fi
printf '%s' "${LOGINCTL_SESSIONS:-}"
SH

chmod +x "$mock_bin/systemctl" "$mock_bin/loginctl"

run_recover() {
  : >"$call_log"
  PATH="$mock_bin:$PATH" "$@" "$recover"
}

run_recover env DM_STATE=active LOGINCTL_SESSIONS=""
grep -Fxq "restart --no-block display-manager.service" "$call_log" ||
  fail "an active display manager with no sessions restarts" "$(<"$call_log")"
pass "an active display manager with no sessions restarts"

run_recover env DM_STATE=failed LOGINCTL_SESSIONS=""
[[ $(grep -v '^is-' "$call_log") == $'reset-failed display-manager.service\nstart --no-block display-manager.service' ]] ||
  fail "a display manager that systemd gave up restarting starts again" "$(<"$call_log")"
pass "a display manager that systemd gave up restarting starts again"

seatless=$'4 1000 viktor - 2199 manager - no -\n'
run_recover env DM_STATE=active LOGINCTL_SESSIONS="$seatless"
grep -Fxq "restart --no-block display-manager.service" "$call_log" ||
  fail "seatless background sessions do not block recovery" "$(<"$call_log")"
pass "seatless background sessions do not block recovery"

seat_session=$'3 1000 viktor seat0 1234 user tty1 no -\n4 1000 viktor - 2199 manager - no -\n'
run_recover env DM_STATE=failed LOGINCTL_SESSIONS="$seat_session"
if grep -q "start" "$call_log"; then
  fail "local seat session skips recovery" "$(<"$call_log")"
fi
pass "local seat session skips recovery"

run_recover env DM_STATE=inactive LOGINCTL_SESSIONS=""
if grep -q "start" "$call_log"; then
  fail "a stopped display manager is left alone" "$(<"$call_log")"
fi
pass "a stopped display manager is left alone"

run_recover env DM_STATE=active LOGINCTL_FAIL=1
if grep -q "start" "$call_log"; then
  fail "failed loginctl query fails closed without restarting" "$(<"$call_log")"
fi
pass "failed loginctl query fails closed without restarting"

wait_drm_src="$ROOT/bin/omarchy-system-wait-drm"
wait_drm="$tmpdir/omarchy-system-wait-drm"
simplefb_dir="$tmpdir/simple-framebuffer"
dri_dir="$tmpdir/dri"
udev_log="$tmpdir/udevadm-calls"
udev_on_removed="$tmpdir/udev-on-removed"
udev_on_monitor="$tmpdir/udev-on-monitor"

adopt_marker="$tmpdir/adopt"

sed \
  -e "s|^SIMPLEFB_DIR=.*|SIMPLEFB_DIR=$simplefb_dir|" \
  -e "s|^DRI_DIR=.*|DRI_DIR=$dri_dir|" \
  -e "s|^ADOPT_MARKER=.*|ADOPT_MARKER=$adopt_marker|" \
  "$wait_drm_src" >"$wait_drm"
chmod +x "$wait_drm"

cat >"$mock_bin/udevadm" <<'SH'
#!/bin/bash
printf '%s\n' "$*" >>"$UDEV_LOG"
if [[ $1 == "wait" && $* == *" --removed "* && -x ${UDEV_ON_REMOVED:-} ]]; then
  "$UDEV_ON_REMOVED"
fi
if [[ $1 == "monitor" ]]; then
  if [[ -x ${UDEV_ON_MONITOR:-} ]]; then
    "$UDEV_ON_MONITOR"
  fi
  printf 'UDEV - the event which udev sends out after rule processing\n'
fi
SH
chmod +x "$mock_bin/udevadm"

run_wait_drm() {
  local on_removed="${1:-}"
  : >"$udev_log"
  rm -f "$udev_on_removed"
  if [[ -n $on_removed ]]; then
    cat >"$udev_on_removed" <<SH
#!/bin/bash
$on_removed
SH
    chmod +x "$udev_on_removed"
  fi
  PATH="$mock_bin:$PATH" UDEV_LOG="$udev_log" UDEV_ON_REMOVED="$udev_on_removed" UDEV_ON_MONITOR="$udev_on_monitor" "$wait_drm"
}

# Early KMS: no simpledrm bound, waits directly for existing /dev/dri/card0.
rm -rf "$simplefb_dir" "$dri_dir" "$adopt_marker"
mkdir -p "$simplefb_dir" "$dri_dir"
: >"$dri_dir/card0"
run_wait_drm
[[ $(<"$udev_log") == "wait --timeout=10 --initialized=true $dri_dir/card0" ]] ||
  fail "early-KMS boot waits only for /dev/dri/card0" "$(<"$udev_log")"
pass "early-KMS boot waits only for /dev/dri/card0"

# Adopt shortcut: skips udevadm wait when a native card is held and no simpledrm is bound.
: >"$adopt_marker"
run_wait_drm
[[ ! -s $udev_log ]] ||
  fail "adopt marker with native card and no simpledrm skips udevadm wait" "$(<"$udev_log")"
pass "adopt marker with native card and no simpledrm skips udevadm wait"

# Adopt with simpledrm still bound must NOT skip the handoff wait.
mkdir -p "$simplefb_dir/simple-framebuffer.0"
run_wait_drm "rm -rf '$simplefb_dir/simple-framebuffer.0'"
grep -Fq "wait --timeout=5 --removed $simplefb_dir/simple-framebuffer.0" "$udev_log" ||
  fail "adopt marker with simpledrm still bound waits for native GPU handoff" "$(<"$udev_log")"
pass "adopt marker with simpledrm still bound waits for native GPU handoff"
rm -f "$adopt_marker"

# Late KMS: simpledrm bound, then unbound before real card1 is registered.
rm -rf "$simplefb_dir" "$dri_dir"
mkdir -p "$simplefb_dir/simple-framebuffer.0" "$dri_dir"
: >"$dri_dir/card0"
cat >"$udev_on_monitor" <<SH
#!/bin/bash
: >"$dri_dir/card1"
SH
chmod +x "$udev_on_monitor"
run_wait_drm "rm -rf '$simplefb_dir/simple-framebuffer.0' '$dri_dir/card0'"
expected_handoff=$(printf '%s\n%s\n%s' \
  "wait --timeout=5 --removed $simplefb_dir/simple-framebuffer.0" \
  "monitor --udev --subsystem-match=drm" \
  "wait --timeout=10 --initialized=true $dri_dir/card1")
[[ $(<"$udev_log") == "$expected_handoff" ]] ||
  fail "late-KMS handoff waits for simpledrm removal then card1 initialization" "$(<"$udev_log")"
pass "late-KMS handoff waits for simpledrm removal then card1 initialization"

# Mid-handoff: card1 appears after the initial empty scan.
rm -rf "$simplefb_dir" "$dri_dir"
mkdir -p "$simplefb_dir" "$dri_dir"
run_wait_drm
expected_mid_handoff=$(printf '%s\n%s' \
  "monitor --udev --subsystem-match=drm" \
  "wait --timeout=10 --initialized=true $dri_dir/card1")
[[ $(<"$udev_log") == "$expected_mid_handoff" ]] ||
  fail "mid-handoff empty /dev/dri waits for the card that appears" "$(<"$udev_log")"
pass "mid-handoff empty /dev/dri waits for the card that appears"

# Non-card0 device: waits on the existing card1 instead of timing out on card0.
rm -rf "$simplefb_dir" "$dri_dir"
mkdir -p "$simplefb_dir" "$dri_dir"
: >"$dri_dir/card1"
run_wait_drm
[[ $(<"$udev_log") == "wait --timeout=10 --initialized=true $dri_dir/card1" ]] ||
  fail "waits on existing card1 when card0 is absent" "$(<"$udev_log")"
pass "waits on existing card1 when card0 is absent"

wait_soundwire="$ROOT/bin/omarchy-hw-wait-soundwire"
sdw_dir="$tmpdir/soundwire"
sleep_log="$tmpdir/sleep-calls"

cat >"$mock_bin/sleep" <<SH
#!/bin/bash
printf '%s\n' "\$*" >>"$sleep_log"
/usr/bin/sleep "\$@"
SH
chmod +x "$mock_bin/sleep"

make_sdw_device() {
  local name="$1" status="$2" dev_num="$3" bound="${4:-1}"
  mkdir -p "$sdw_dir/$name"
  printf '%s\n' "$status" >"$sdw_dir/$name/status"
  printf '%s\n' "$dev_num" >"$sdw_dir/$name/device_number"
  if (( bound )); then
    mkdir -p "$sdw_dir/$name/driver"
  else
    rm -rf "$sdw_dir/$name/driver"
  fi
}

: >"$sleep_log"
PATH="$mock_bin:$PATH" OMARCHY_SOUNDWIRE_DEVICES_PATH="$tmpdir/no-soundwire" OMARCHY_SOUNDWIRE_TRIES=5 OMARCHY_SOUNDWIRE_DELAY=0.01 "$wait_soundwire"
[[ ! -s $sleep_log ]] || fail "missing SoundWire bus exits without waiting" "$(<"$sleep_log")"
pass "missing SoundWire bus exits without waiting"

rm -rf "$sdw_dir"
make_sdw_device "sdw:0:0:025d:1321:01:0" "Unattached" "0" 0
: >"$sleep_log"
PATH="$mock_bin:$PATH" OMARCHY_SOUNDWIRE_DEVICES_PATH="$sdw_dir" OMARCHY_SOUNDWIRE_TRIES=5 OMARCHY_SOUNDWIRE_DELAY=0.01 "$wait_soundwire"
[[ ! -s $sleep_log ]] || fail "unbound SoundWire peripheral is skipped without waiting" "$(<"$sleep_log")"
pass "unbound SoundWire peripheral is skipped without waiting"

rm -rf "$sdw_dir"
make_sdw_device "sdw:0:0:025d:1321:01:0" "Attached" "2" 1
make_sdw_device "sdw:0:1:025d:0713:01" "Alert" "1" 1
: >"$sleep_log"
PATH="$mock_bin:$PATH" OMARCHY_SOUNDWIRE_DEVICES_PATH="$sdw_dir" OMARCHY_SOUNDWIRE_TRIES=5 OMARCHY_SOUNDWIRE_DELAY=0.01 "$wait_soundwire"
[[ ! -s $sleep_log ]] || fail "attached and alerting SoundWire peripherals with device numbers return immediately" "$(<"$sleep_log")"
pass "attached and alerting SoundWire peripherals with device numbers return immediately"

rm -rf "$sdw_dir"
make_sdw_device "sdw:0:0:025d:1321:01:1" "Attached" "1" 1
make_sdw_device "sdw:0:0:025d:1321:01:0" "Unattached" "0" 1
: >"$sleep_log"
(
  /usr/bin/sleep 0.05
  printf 'Attached\n' >"$sdw_dir/sdw:0:0:025d:1321:01:0/status"
  printf '2\n' >"$sdw_dir/sdw:0:0:025d:1321:01:0/device_number"
) &
updater_pid=$!
PATH="$mock_bin:$PATH" OMARCHY_SOUNDWIRE_DEVICES_PATH="$sdw_dir" OMARCHY_SOUNDWIRE_TRIES=50 OMARCHY_SOUNDWIRE_DELAY=0.01 "$wait_soundwire"
wait "$updater_pid"
sleeps=$(wc -l <"$sleep_log")
(( sleeps > 0 && sleeps < 49 )) || fail "waits for unattached SoundWire peripheral to enumerate and stops once ready" "sleeps=$sleeps"
pass "waits for unattached SoundWire peripheral to enumerate and stops once ready"

rm -rf "$sdw_dir"
make_sdw_device "sdw:0:0:025d:1321:01:0" "Attached" "0" 1
: >"$sleep_log"
PATH="$mock_bin:$PATH" OMARCHY_SOUNDWIRE_DEVICES_PATH="$sdw_dir" OMARCHY_SOUNDWIRE_TRIES=4 OMARCHY_SOUNDWIRE_DELAY=0.01 "$wait_soundwire"
sleeps=$(wc -l <"$sleep_log")
(( sleeps == 3 )) || fail "attached peripheral without a device number times out cleanly" "sleeps=$sleeps"
pass "attached peripheral without a device number times out cleanly"

# default/session/prepare-env: uwsm precedence, safe sourcing without set -u,
# syntax/backup filtering, unset propagation, and no login-shell var leakage.
prep_data="$tmpdir/prep-data"
prep_cfg="$tmpdir/prep-cfg"
prep_home="$tmpdir/prep-home"
prep_rt="$tmpdir/prep-rt"
prep_sc_log="$tmpdir/prep-systemctl.log"
mkdir -p "$prep_data/uwsm/env.d" "$prep_cfg/uwsm/env-hyprland.d" "$prep_home/uwsm" "$prep_rt"

cat >"$prep_data/uwsm/env" <<'SH'
export ORDER=data-env
export UNSET_REF="prefix:${DEFINITELY_UNSET_VAR}"
export TO_DROP=keep
SH
cat >"$prep_data/uwsm/env.d/10-test" <<'SH'
export ORDER="${ORDER}:data-envd"
SH
cat >"$prep_data/uwsm/env.d/20-skip.bak" <<'SH'
export LEAKED_BAK=1
SH
cat >"$prep_data/uwsm/env.d/30-broken" <<'SH'
if then fi (
SH
cat >"$prep_cfg/uwsm/env-hyprland" <<'SH'
export ORDER="${ORDER}:cfg-hypr"
SH
cat >"$prep_cfg/uwsm/env-hyprland.d/10-final" <<'SH'
export ORDER="${ORDER}:cfg-hyprd"
unset PREEXISTING_VAR
SH
cat >"$prep_home/uwsm/env" <<'SH'
echo "loading user env"
export USER_VAR=from-home
SH

prep_bin="$tmpdir/prep-bin"
mkdir -p "$prep_bin"
cat >"$prep_bin/systemctl" <<'SH'
#!/bin/bash
printf '%s\n' "$*" >>"$PREP_SC_LOG"
SH
chmod +x "$prep_bin/systemctl"

: >"$prep_sc_log"
PATH="$prep_bin:$PATH" \
  PREP_SC_LOG="$prep_sc_log" \
  XDG_DATA_DIRS="$prep_data" \
  XDG_CONFIG_DIRS="$prep_cfg" \
  XDG_CONFIG_HOME="$prep_home" \
  XDG_RUNTIME_DIR="$prep_rt" \
  PREEXISTING_VAR="old" \
  TERM="xterm-256color" \
  OMARCHY_SESSION_LOGGED="1" \
  "$ROOT/default/session/prepare-env" 2>/dev/null

grep -Fq "ORDER=data-env:data-envd:cfg-hypr:cfg-hyprd" "$prep_sc_log" ||
  fail "prepare-env sources uwsm directories and files in uwsm order" "$(<"$prep_sc_log")"
grep -Fq "UNSET_REF=prefix:" "$prep_sc_log" ||
  fail "prepare-env expands unset variables without failing under set -u" "$(<"$prep_sc_log")"
grep -Fq "USER_VAR=from-home" "$prep_sc_log" ||
  fail "prepare-env imports user uwsm env overrides" "$(<"$prep_sc_log")"
! grep -Fq "loading user env" "$prep_sc_log" ||
  fail "prepare-env keeps stdout from sourced env files out of set-environment" "$(<"$prep_sc_log")"
! grep -Fq "LEAKED_BAK=" "$prep_sc_log" ||
  fail "prepare-env skips backup env files" "$(<"$prep_sc_log")"
! grep -Fq "TERM=" "$prep_sc_log" && ! grep -Fq "OMARCHY_SESSION_LOGGED=" "$prep_sc_log" ||
  fail "prepare-env does not leak login-shell variables" "$(<"$prep_sc_log")"
grep -Fq "unset-environment" "$prep_sc_log" && grep -Fq "PREEXISTING_VAR" "$prep_sc_log" ||
  fail "prepare-env propagates unset variables to systemd" "$(<"$prep_sc_log")"
[[ -e $prep_rt/uwsm/env_prepared ]] ||
  fail "prepare-env marks runtime env_prepared"
[[ -e $prep_rt/uwsm/env_imported ]] ||
  fail "prepare-env records imported variable names for logout cleanup"

# Logout cleanup unsets user-imported variables as well as Wayland session vars.
: >"$prep_sc_log"
PATH="$prep_bin:$PATH" PREP_SC_LOG="$prep_sc_log" XDG_RUNTIME_DIR="$prep_rt" \
  "$ROOT/default/session/cleanup-env"
grep -Fq "unset-environment" "$prep_sc_log" && grep -Fq "USER_VAR" "$prep_sc_log" && grep -Fq "WAYLAND_DISPLAY" "$prep_sc_log" ||
  fail "cleanup-env unsets user-imported and Wayland session variables" "$(<"$prep_sc_log")"
[[ ! -e $prep_rt/uwsm/env_prepared && ! -e $prep_rt/uwsm/env_imported ]] ||
  fail "cleanup-env removes runtime marker files"

rm -f "$prep_rt/uwsm/env_prepared"
cat >"$prep_bin/systemctl" <<'SH'
#!/bin/bash
[[ $1 == "--user" && $2 == "set-environment" ]] && exit 1
exit 0
SH
chmod +x "$prep_bin/systemctl"
if PATH="$prep_bin:$PATH" XDG_DATA_DIRS="$prep_data" XDG_CONFIG_DIRS="$prep_cfg" XDG_CONFIG_HOME="$prep_home" XDG_RUNTIME_DIR="$prep_rt" "$ROOT/default/session/prepare-env" 2>/dev/null; then
  fail "prepare-env fails when systemctl set-environment fails"
fi
[[ ! -e $prep_rt/uwsm/env_prepared ]] ||
  fail "prepare-env does not mark env_prepared after set-environment failure"
pass "prepare-env matches uwsm precedence, filters bad files, and propagates unsets"
