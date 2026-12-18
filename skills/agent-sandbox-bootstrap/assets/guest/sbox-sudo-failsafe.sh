#!/bin/bash
# sbox-sudo-failsafe: runs before cloud-init and Lima's boot scripts. If sudo
# cannot run a command as root (for example the approval plugin no longer
# loads), restore the stock sudo.conf and deny the guest user in sudoers, so
# Lima's `sudo -iu` boot steps keep working. Provisioning re-tests and
# reinstalls the plugin later in the same boot.
set -uo pipefail
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
if timeout 10 sudo -u root /bin/true >/dev/null 2>&1; then
  exit 0
fi
logger -t sbox-sudo "sudo self-test failed; denying the guest user, then restoring stock sudo.conf" || true
mkdir -p /etc/sbox
printf 'deny\n' > /etc/sbox/sudo-mode.tmp && mv -f /etc/sbox/sudo-mode.tmp /etc/sbox/sudo-mode
# Deny first: the stock sudo.conf has no approval plugin, so it must never be
# in place while the guest user still has a working NOPASSWD grant.
denied=no
uid="$(awk -F: '$3 >= 500 && $3 < 65000 && $1 != "nobody" {print $3}' /etc/passwd | sort -n | head -n1)"
if [[ -n "$uid" ]]; then
  printf '# sbox fail-safe: the approval plugin failed its self-test\n#%s ALL=(ALL:ALL) !ALL\n' "$uid" > /etc/sudoers.d/.99-sbox-failsafe.tmp
  chmod 0440 /etc/sudoers.d/.99-sbox-failsafe.tmp
  if visudo -cqf /etc/sudoers.d/.99-sbox-failsafe.tmp; then
    mv -f /etc/sudoers.d/.99-sbox-failsafe.tmp /etc/sudoers.d/99-sbox-failsafe
    denied=yes
  else
    rm -f /etc/sudoers.d/.99-sbox-failsafe.tmp
  fi
fi
if [[ "$denied" != yes ]]; then
  # No valid deny rule: take the grants away instead of leaving sudo open.
  logger -t sbox-sudo "fail-safe deny rule could not be installed; removing the guest user's sudo grants" || true
  rm -f /etc/sudoers.d/90-cloud-init-users /etc/sudoers.d/99-sbox
fi
if [[ -f /etc/sbox/sudo.conf.stock ]]; then
  cp -f /etc/sbox/sudo.conf.stock /etc/sudo.conf.sbox-tmp && mv -f /etc/sudo.conf.sbox-tmp /etc/sudo.conf
else
  rm -f /etc/sudo.conf
fi
exit 0
