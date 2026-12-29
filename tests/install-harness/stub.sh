#!/bin/bash
# One recording stub for every system command the installer may reach.
# id, getent and rm are recorded, then run for real from /helpers.
# /calls receives every invocation. /owners records the owner each install or
# chown would set, because an unprivileged sandbox cannot really change owners.
set -eu
cmd=${0##*/}
printf '%s\n' "$cmd $*" >> /calls
record_install() {
  local owner=root group=root dir=false dest src
  local -a real=() ops=() targets=()
  while (($#)); do
    case $1 in
      -o) owner=$2; shift 2 ;;
      -g) group=$2; shift 2 ;;
      -m) real+=("$1" "$2"); shift 2 ;;
      -d) dir=true; real+=("$1"); shift ;;
      -*) real+=("$1"); shift ;;
      *) ops+=("$1"); real+=("$1"); shift ;;
    esac
  done
  /helpers/install "${real[@]}"
  if $dir; then
    targets=("${ops[@]}")
  else
    dest=${ops[-1]}
    if [[ -d $dest ]]; then
      for src in "${ops[@]:0:${#ops[@]}-1}"; do targets+=("${dest%/}/${src##*/}"); done
    else
      targets=("$dest")
    fi
  fi
  for dest in "${targets[@]}"; do printf '%s - %s\n' "$owner:$group" "$dest" >> /owners; done
}
record_chown() {
  local recursive=- spec
  if [[ $1 == -R ]]; then recursive=-R; shift; fi
  spec=$1; shift
  for dest do printf '%s %s %s\n' "$spec" "$recursive" "$dest" >> /owners; done
}
# usermod [-l NEW] [-d HOME] [-s SHELL] [-a -G GROUPS] USER, as far as the
# installer uses it. Like the real tool it keeps the UID/GID, and a rename
# carries the user's supplementary group memberships over to the new name.
record_usermod() {
  local login='' home='' shell='' groups='' line name pass uid gid gecos dir sh members i out=''
  while (($# > 1)); do
    case $1 in
      -l) login=$2; shift 2 ;;
      -d) home=$2; shift 2 ;;
      -s) shell=$2; shift 2 ;;
      -G) groups=$2; shift 2 ;;
      -a|-m) shift ;;
      *) exit 2 ;;
    esac
  done
  local user=$1
  /helpers/getent passwd "$user" >/dev/null || exit 6
  while IFS=: read -r name pass uid gid gecos dir sh; do
    if [[ $name == "$user" ]]; then name=${login:-$name} dir=${home:-$dir} sh=${shell:-$sh}; fi
    out+="$name:$pass:$uid:$gid:$gecos:$dir:$sh"$'\n'
  done < /etc/passwd
  printf '%s' "$out" > /etc/passwd
  out=''
  while IFS=: read -r name pass gid members; do
    local -a list=()
    IFS=, read -ra list <<< "$members"
    if [[ -n $login ]]; then
      for i in "${!list[@]}"; do [[ ${list[i]} != "$user" ]] || list[i]=$login; done
    fi
    if [[ ,$groups, == *,$name,* && ,$members, != *,${login:-$user},* ]]; then list+=("${login:-$user}"); fi
    line=$(IFS=,; echo "${list[*]}")
    out+="$name:$pass:$gid:$line"$'\n'
  done < /etc/group
  printf '%s' "$out" > /etc/group
}
# systemctl with a unit-state record in /systemd-state ("unit state" lines,
# last one wins). Fixture files make stop or start fail, or make a stop
# return success while the unit keeps running.
unit_state() {
  local unit state result=inactive
  [[ -f /systemd-state ]] || { echo "$result"; return; }
  while read -r unit state; do [[ $unit != "$1" ]] || result=$state; done < /systemd-state
  echo "$result"
}
record_systemctl() {
  local verb=$1 unit state
  shift
  case $verb in
    is-active)
      state=$(unit_state "$1")
      echo "$state"
      [[ $state == active ]] || exit 3 ;;
    stop)
      if [[ -e /fixture/systemctl-stop-fails ]]; then echo "Failed to stop $*: Job failed" >&2; exit 1; fi
      [[ -e /fixture/systemctl-stop-leaves-active ]] && exit 0
      for unit do printf '%s inactive\n' "$unit" >> /systemd-state; done ;;
    disable)  # disable --now also stops the units, like stop
      [[ $1 == --now ]] || exit 0
      shift
      if [[ -e /fixture/systemctl-stop-fails ]]; then echo "Failed to stop $*: Job failed" >&2; exit 1; fi
      [[ -e /fixture/systemctl-stop-leaves-active ]] && exit 0
      for unit do printf '%s inactive\n' "$unit" >> /systemd-state; done ;;
    start|restart|enable)
      [[ $verb != enable || $1 == --now ]] || exit 0
      if [[ -e /fixture/seatd-fails && " $* " == *' seatd.service '* ]]; then echo "Job for seatd.service failed." >&2; exit 1; fi
      if [[ -e /fixture/systemctl-start-fails ]]; then echo "Job for $* failed." >&2; exit 1; fi
      for unit do [[ $unit == --* ]] || printf '%s active\n' "$unit" >> /systemd-state; done ;;
    try-restart)  # restarts running units only; a stopped unit stays stopped
      if [[ -e /fixture/systemctl-start-fails ]]; then echo "Job for $* failed." >&2; exit 1; fi ;;
    daemon-reload) : ;;
    *) exit 2 ;;
  esac
}
case $cmd in
  id|getent|rm) exec "/helpers/$cmd" "$@" ;;
  groupadd) printf 'kiosk:x:804:\n' >> /etc/group ;;
  useradd)
    printf 'kiosk:x:803:804::/var/lib/kiosk:/usr/sbin/nologin\n' >> /etc/passwd
    # --create-home makes the home 0700 and owned by the new account, like useradd.
    if [[ " $* " == *' --create-home '* ]]; then
      /helpers/install -d -m 0700 /var/lib/kiosk
      printf 'kiosk:kiosk - /var/lib/kiosk\n' >> /owners
    fi ;;
  groupmod) [[ $# == 3 && $1 == -n ]] && sed -i "s/^$3:/$2:/" /etc/group ;;
  usermod) record_usermod "$@" ;;
  install) record_install "$@" ;;
  chown) record_chown "$@" ;;
  kioskctl)
    # Stands in for the binary under test: --version and check-config succeed,
    # print-config emits an optional fixture, enable writes the default marker.
    # A /fixture/check-config-fails file makes check-config reject the config.
    case " $* " in
      *' check-config '*) [[ ! -e /fixture/check-config-fails ]] || exit 1 ;;
      *' print-config '*)
        [[ ! -e /fixture/print-config-fails ]] || exit 1
        if [[ -f /fixture/print-config ]]; then printf '%s\n' "$(< /fixture/print-config)"; fi ;;
      *' enable '*) printf 'enabled\n' > /etc/kioskctl/kiosk.enabled ;;
    esac ;;
  systemctl) record_systemctl "$@" ;;
  openssl)
    [[ ! -e /fixture/openssl-fails ]] || exit 1
    # x509 -noout -fingerprint -sha256 -in CERT: a fingerprint derived from
    # the certificate's content; fails like openssl when CERT is not one.
    if [[ $1 == x509 ]]; then
      cert=${*: -1}
      [[ -f $cert && $(< "$cert") == *CERT* ]] || exit 1
      printf 'sha256 Fingerprint=FP:%s\n' "$(< "$cert")"
      exit 0
    fi
    # req -x509 ... -keyout KEY -out CERT: write a pair that differs on every
    # call, so a regenerated pair is detectable.
    while (($#)); do
      case $1 in
        -keyout) printf 'KEY %s-%s\n' "$$" "$RANDOM" > "$2"; shift 2 ;;
        -out) printf 'CERT %s-%s\n' "$$" "$RANDOM" > "$2"; shift 2 ;;
        *) shift ;;
      esac
    done ;;
  pacman|loginctl|Xwayland) : ;;
  *) exit 127 ;;
esac
