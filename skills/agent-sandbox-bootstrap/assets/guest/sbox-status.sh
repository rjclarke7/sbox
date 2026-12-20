#!/bin/bash
# sbox-status: fixed, read-only guest report served on /run/sbox-status.sock
# (systemd Accept=yes). Never reads its input. Format, one item per line:
#   sbox-status v1
#   key=value lines: sudo_model, root_mode, root_unlocked, root_expires_in
#   --- nft      then `nft list table inet agent_sandbox`
#   --- sshd     then the security-relevant lines of `sshd -T`
#   --- end
set -uo pipefail
export PATH=/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C
exec 2>/dev/null

mode="$(head -c 32 /etc/sbox/root-mode | tr -cd 'a-z')"
unlocked=no
expires_in=0
if [[ "$mode" == "open" ]]; then
  unlocked=yes
elif [[ -f /etc/sudoers.d/99-sbox-temp ]]; then
  now="$(date +%s)"
  until_ts="$(head -c 32 /etc/sbox/root-unlock-until | tr -cd '0-9')"
  if [[ -n "$until_ts" ]] && (( until_ts > now )); then
    unlocked=yes
    expires_in=$((until_ts - now))
  fi
fi

printf 'sbox-status v1\n'
printf 'sudo_model=root-toggle-v1\n'
printf 'root_mode=%s\n' "${mode:-locked}"
printf 'root_unlocked=%s\n' "$unlocked"
printf 'root_expires_in=%s\n' "$expires_in"
printf -- '--- nft\n'
timeout 5 nft list table inet agent_sandbox | head -n 200
printf -- '--- sshd\n'
timeout 5 sshd -T | grep -iE '^(allowtcpforwarding|allowstreamlocalforwarding|allowagentforwarding|x11forwarding|permittunnel|gatewayports|permituserenvironment|permitrootlogin|maxsessions|subsystem) '
printf -- '--- end\n'
