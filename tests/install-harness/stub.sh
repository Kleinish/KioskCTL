#!/bin/bash
set -eu
cmd=${0##*/}
printf '%s\n' "$cmd $*" >> /calls
case $cmd in
  id|getent) exec "/helpers/$cmd" "$@" ;;
  groupadd) printf 'kiosk:x:804:\n' >> /etc/group ;;
  useradd) printf 'kiosk:x:803:804::/var/lib/kiosk:/usr/sbin/nologin\n' >> /etc/passwd ;;
  groupmod) [[ $# == 3 && $1 == -n ]] && sed -i "s/^$3:/$2:/" /etc/group ;;
  usermod) if [[ $1 == -l ]]; then sed -i "s/^${!#}:/$2:/" /etc/passwd; fi ;;
  install) exec /helpers/install "$@" ;;
  pacman|systemctl|loginctl|openssl|chown|kioskctl) : ;;
  *) exit 127 ;;
esac
