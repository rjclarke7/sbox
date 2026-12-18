#!/bin/bash
# sbox-status: fixed, read-only guest report served on /run/sbox-status.sock
# (systemd Accept=yes). Never reads its input. Format, one item per line:
#   sbox-status v1
#   key=value lines: sudo_model, sudo_mode, plugin_loaded, failsafe,
#                    approvald, signer_fingerprint, vm_id
#   --- nft      then `nft list table inet agent_sandbox`
#   --- sshd     then the security-relevant lines of `sshd -T`
#   --- end
set -uo pipefail
export PATH=/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C
exec 2>/dev/null

mode="$(head -c 32 /etc/sbox/sudo-mode | tr -cd 'a-z')"
plugin=no
if timeout 5 sudo -V | grep -qx 'sbox approval plugin version 1'; then
  plugin=yes
fi
failsafe=no
[[ -e /etc/sudoers.d/99-sbox-failsafe ]] && failsafe=yes
approvald="$(systemctl is-active sbox-approvald.service | head -n1 | tr -cd 'a-z-')"
fp="$(python3 -I -c '
import base64, hashlib
try:
    with open("/etc/sbox/approval_signers", "r", encoding="ascii") as fh:
        blob = base64.b64decode(fh.read(4096).split()[-1], validate=True)
    print("SHA256:" + base64.b64encode(hashlib.sha256(blob).digest()).decode().rstrip("="))
except Exception:
    print("none")
')"
vm_id="$(head -c 64 /etc/sbox/vm-id | tr -cd 'A-Za-z0-9._-')"

printf 'sbox-status v1\n'
printf 'sudo_model=approve-v1\n'
printf 'sudo_mode=%s\n' "${mode:-unset}"
printf 'plugin_loaded=%s\n' "$plugin"
printf 'failsafe=%s\n' "$failsafe"
printf 'approvald=%s\n' "${approvald:-unknown}"
printf 'signer_fingerprint=%s\n' "${fp:-none}"
printf 'vm_id=%s\n' "${vm_id:-unset}"
printf -- '--- nft\n'
timeout 5 nft list table inet agent_sandbox | head -n 200
printf -- '--- sshd\n'
timeout 5 sshd -T | grep -iE '^(allowtcpforwarding|allowstreamlocalforwarding|allowagentforwarding|x11forwarding|permittunnel|gatewayports|permituserenvironment|maxsessions|subsystem) '
printf -- '--- end\n'
