#!/usr/bin/env bash
# verify-ipsec.sh - prove that a node's cluster interface carries only IPsec.
#
#   verify-ipsec.sh [-i IFACE] [-t SECONDS] CHILD_SA_NAME...
#
# Checks, on the node it runs on:
#   1. every named CHILD_SA is INSTALLED (swanctl --list-sas)
#   2. the fail-closed nftables guard table is loaded
#   3. nothing leaves IFACE in clear text for SECONDS (tcpdump -Q out).
#      Only egress is sniffed: the kernel re-injects decrypted inbound
#      packets, so tcpdump shows them on the interface even though they
#      arrived as ESP.
# Exit code 0 = all checks passed.
set -euo pipefail

IFACE=cluster0
SNIFF_SECONDS=15
GUARD_TABLE=ipsec_guard
VICI_URI=""

usage() {
  sed -n '2,13p' "$0" | sed 's/^# \{0,1\}//'
  exit 64
}

while getopts ":i:t:u:h" opt; do
  case "$opt" in
    i) IFACE=$OPTARG ;;
    t) SNIFF_SECONDS=$OPTARG ;;
    u) VICI_URI=$OPTARG ;; # alternative vici socket (tests)
    h | *) usage ;;
  esac
done
shift $((OPTIND - 1))
[[ $# -ge 1 ]] || usage

fail=0
ok() { printf 'OK    %s\n' "$*"; }
bad() {
  printf 'FAIL  %s\n' "$*"
  fail=1
}

# 1. CHILD_SAs -----------------------------------------------------------------
uri_opt=()
[[ -n $VICI_URI ]] && uri_opt=(--uri "$VICI_URI")
if ! sas=$(swanctl --list-sas "${uri_opt[@]}" 2>&1); then
  bad "cannot query charon over vici (is strongswan.service running?): $sas"
  exit 2
fi
for child in "$@"; do
  line=$(grep -E "^[[:space:]]+${child}: #[0-9]+, reqid [0-9]+, INSTALLED" <<<"$sas" | head -n1 || true)
  if [[ -n $line ]]; then
    # "  name: #1, reqid 1, INSTALLED, TRANSPORT, ESP:AES_GCM_16-256/ECP_384"
    mode=$(awk -F', ' '{print $4}' <<<"$line")
    algo=$(awk -F', ' '{print $5}' <<<"$line")
    ok "$(printf '%-22s %-9s %s' "$child" "$mode" "$algo")"
  else
    bad "$(printf '%-22s not installed' "$child")"
  fi
done

# 2. Guard ---------------------------------------------------------------------
if nft list table inet "$GUARD_TABLE" >/dev/null 2>&1; then
  drops=$(nft list table inet "$GUARD_TABLE" | grep -Eo 'counter packets [0-9]+' | awk '{s+=$3} END {print s+0}')
  ok "nft table inet $GUARD_TABLE loaded ($drops packets dropped since load)"
else
  bad "nft table inet $GUARD_TABLE is missing - the cluster network is not fail-closed"
fi

# 3. Clear-text egress -------------------------------------------------------
if command -v tcpdump >/dev/null 2>&1; then
  set +e
  leak=$(timeout "$SNIFF_SECONDS" tcpdump -ni "$IFACE" -Q out -c 1 -q -l \
    'ip and not esp and not (udp port 500 or udp port 4500)' 2>/dev/null)
  rc=$?
  set -e
  case $rc in
    124) ok "no clear-text egress on $IFACE in ${SNIFF_SECONDS}s" ;;
    0) bad "clear-text egress on $IFACE: $leak" ;;
    *) bad "tcpdump failed on $IFACE (rc=$rc)" ;;
  esac
else
  bad "tcpdump not installed - cannot check for clear-text egress"
fi

exit "$fail"
