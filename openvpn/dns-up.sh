#!/bin/bash
# Runs when Tunnelblick connects or disconnects. OpenVPN 2.5 has no "dns" option,
# so this registers one macOS resolver: int.innometrica.pro goes to dnsmasq on
# k3s-d (10.10.3.10). Other names stay on the laptop's normal DNS.
# Does not edit /etc/hosts.
#
# Tunnelblick runs this only when Set DNS/WINS is "Do not set nameserver".
# Put this file in the same folder as config.ovpn inside the .tblk.

domain="int.innometrica.pro"
dns="10.10.3.10"
key="State:/Network/Service/innometrica-openvpn/DNS"

if [ "${script_type}" = "down" ]; then
  /usr/sbin/scutil >/dev/null <<EOF
remove ${key}
EOF
else
  /usr/sbin/scutil >/dev/null <<EOF
d.init
d.add ServerAddresses * ${dns}
d.add SupplementalMatchDomains * ${domain}
d.add SupplementalMatchDomainsNoSearch # 1
set ${key}
EOF
  /usr/bin/dscacheutil -flushcache >/dev/null 2>&1 || true
  /usr/bin/killall -HUP mDNSResponder >/dev/null 2>&1 || true
fi

exit 0
