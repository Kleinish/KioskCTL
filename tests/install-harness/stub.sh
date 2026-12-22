#!/bin/bash
# One recording stub for every system command the installer may reach.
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
case $cmd in
  id|getent) exec "/helpers/$cmd" "$@" ;;
  groupadd) printf 'kiosk:x:804:\n' >> /etc/group ;;
  useradd) printf 'kiosk:x:803:804::/var/lib/kiosk:/usr/sbin/nologin\n' >> /etc/passwd ;;
  groupmod) [[ $# == 3 && $1 == -n ]] && sed -i "s/^$3:/$2:/" /etc/group ;;
  usermod) if [[ $1 == -l ]]; then sed -i "s/^${!#}:/$2:/" /etc/passwd; fi ;;
  install) record_install "$@" ;;
  chown) record_chown "$@" ;;
  kioskctl)
    # Stands in for the binary under test: --version and check-config succeed,
    # print-config emits an optional fixture, enable writes the default marker.
    case " $* " in
      *' print-config '*)
        [[ ! -e /fixture/print-config-fails ]] || exit 1
        if [[ -f /fixture/print-config ]]; then printf '%s\n' "$(< /fixture/print-config)"; fi ;;
      *' enable '*) printf 'enabled\n' > /etc/kioskctl/kiosk.enabled ;;
    esac ;;
  pacman|systemctl|loginctl|openssl|Xwayland) : ;;
  *) exit 127 ;;
esac
