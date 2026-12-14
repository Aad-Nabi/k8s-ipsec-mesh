#!/usr/bin/env bash
# netns-ipsec-test.sh - load the RENDERED node configs into network namespaces
# and test the IPsec design end to end, without any VM.
#
#   sudo tests/netns-ipsec-test.sh [BUILD_DIR]      (default: build)
#
# Topology built for every node found in BUILD_DIR/<node>/node.env:
#
#   [<node>-pod] --veth-- wl0 [<node>] cluster0 --veth-- br0 [ipsec-lan] -- [attacker]
#
# Each node namespace runs its own charon-systemd with the rendered
# /etc/swanctl and strongswan.d (bind-mounted by `ip netns exec` from
# /etc/netns/<node>/), the rendered nftables guard, and the workload routes
# from the rendered netplan file.
#
#   1  config loads cleanly; every IKE_SA establishes (certificates, IDs,
#      proposals); every CHILD_SA is negotiated with the intended selectors
#      and installed (or, on kernels without ESP, fails ONLY at kernel install)
#   2  node <-> node and pod <-> pod across every pair              [needs ESP]
#   3  a sniffer on the shared LAN sees only ESP and IKE
#   4  every CHILD_SA carried traffic both ways                     [needs ESP]
#   5  a LAN host without IPsec cannot reach any node
#   6  layer independence: trap policies alone (guard removed) leak nothing
#   7  layer independence: the guard alone (charon killed) leaks nothing
#
# Requires root, iproute2, nftables, tcpdump, iputils-ping, netcat-openbsd,
# charon-systemd, strongswan-swanctl. KEEP_LOGS=1 keeps the charon logs;
# REQUIRE_ESP=1 fails (instead of skipping data-plane checks) on kernels without ESP.
set -euo pipefail

BUILD=${1:-build}
SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
WORK=$(mktemp -d /tmp/ipsec-netns.XXXXXX)
LAN=ipsec-lan
ATTACKER=ipsec-attacker
declare -A CHARON_PID=()
NODES=()
PASS=0
FAILED=0
SKIPPED=0
HAVE_ESP=0

log() { printf '\n=== %s\n' "$*"; }
pass() {
  printf '  PASS  %s\n' "$*"
  PASS=$((PASS + 1))
}
fail() {
  printf '  FAIL  %s\n' "$*"
  FAILED=$((FAILED + 1))
}
skip() {
  printf '  SKIP  %s\n' "$*"
  SKIPPED=$((SKIPPED + 1))
}
nsx() {
  local ns=$1
  shift
  ip netns exec "$ns" "$@"
}
vici() { echo "unix:///run/ipsec-test-$1.vici"; }
# swanctl takes --uri after the command: swan <node> --list-sas [opts]
swan() {
  local node=$1 cmd=$2
  shift 2
  nsx "$node" swanctl "$cmd" --uri "$(vici "$node")" "$@"
}
env_of() { (
  # shellcheck disable=SC1090
  source "$BUILD/$1/node.env"
  eval "echo \"\${$2}\""
); }
children_of() { cat "$BUILD/$1/expected-children"; }
# the swanctl file that holds the connections (not the PPK secrets file)
conn_file() { grep -l '^connections {' "$BUILD/$1/etc/swanctl/conf.d/"*.conf; }
tunnels_of() { grep -oE '^    [a-z0-9-]+ \{' "$(conn_file "$1")" | awk '{print $1}'; }
# CHILD_SAs this node initiates (start_action = trap|start)
initiated_by() {
  awk '/^            [a-z0-9-]+ \{/{c=$1} /start_action = trap\|start/{print c}' "$(conn_file "$1")" | sort -u
}
sniff_clear() { tcpdump -nr "$1" 'ip and not esp and not (udp port 500 or udp port 4500)' 2>/dev/null || true; }

cleanup() {
  set +e
  for node in "${!CHARON_PID[@]}"; do kill "${CHARON_PID[$node]}" 2>/dev/null; done
  sleep 1
  for node in "${NODES[@]}"; do
    ip netns del "$node" 2>/dev/null
    ip netns del "$node-pod" 2>/dev/null
    rm -rf "/etc/netns/$node" "/run/ipsec-test-$node.vici"
  done
  ip netns del "$LAN" 2>/dev/null
  ip netns del "$ATTACKER" 2>/dev/null
  if [[ ${KEEP_LOGS:-0} == 1 ]]; then echo "logs kept in $WORK"; else rm -rf "$WORK"; fi
}
trap cleanup EXIT

[[ $EUID -eq 0 ]] || {
  echo "run as root (network namespaces, nftables, xfrm)" >&2
  exit 1
}
for bin in ip nft tcpdump ping nc swanctl charon-systemd; do
  command -v "$bin" >/dev/null || {
    echo "missing: $bin" >&2
    exit 1
  }
done

for d in "$BUILD"/*/; do
  [[ -f $d/node.env ]] && NODES+=("$(basename "$d")")
done
[[ ${#NODES[@]} -ge 2 ]] || {
  echo "no rendered nodes in $BUILD (run: make render)" >&2
  exit 1
}

# Can this kernel install ESP SAs at all? (CONFIG_INET_ESP + AES-GCM)
ip netns add ipsec-probe
if ip -n ipsec-probe xfrm state add src 192.0.2.1 dst 192.0.2.2 proto esp spi 0x100 mode transport \
  aead 'rfc4106(gcm(aes))' 0x0102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f2021222324 128 2>/dev/null; then
  HAVE_ESP=1
fi
ip netns del ipsec-probe
if [[ ${REQUIRE_ESP:-0} == 1 && $HAVE_ESP == 0 ]]; then
  echo "REQUIRE_ESP=1 but this kernel cannot install ESP SAs (CONFIG_INET_ESP / AES-GCM missing)" >&2
  exit 1
fi
echo "nodes: ${NODES[*]}   kernel ESP (AES-GCM): $([[ $HAVE_ESP == 1 ]] && echo yes || echo 'NO - data-plane checks are skipped')"

# --- namespaces -----------------------------------------------------------------
log "Building namespaces"
ip netns add "$LAN"
nsx "$LAN" ip link add br0 type bridge
nsx "$LAN" ip link set br0 up
nsx "$LAN" ip link set lo up

i=0
for node in "${NODES[@]}"; do
  i=$((i + 1))
  # shellcheck disable=SC1090
  source "$BUILD/$node/node.env"
  ip netns add "$node"
  ip netns add "$node-pod"
  nsx "$node" ip link set lo up
  nsx "$node-pod" ip link set lo up
  nsx "$node" sysctl -qw net.ipv4.ip_forward=1

  # cluster interface on the shared LAN
  ip link add "lan$i" netns "$LAN" type veth peer name "$IF_CLUSTER" netns "$node"
  nsx "$LAN" ip link set "lan$i" master br0 up
  nsx "$node" ip addr add "$CLUSTER_IP/$CLUSTER_PREFIX" dev "$IF_CLUSTER"
  nsx "$node" ip link set "$IF_CLUSTER" up

  # workload bridge and one "pod" with two addresses (.250 and .10) so that
  # split selectors (/25 halves in the hub-transit example) are both used
  nsx "$node" ip link add "$IF_WORKLOAD" type bridge
  nsx "$node" ip addr add "$WORKLOAD_GW/$WORKLOAD_PREFIX" dev "$IF_WORKLOAD"
  nsx "$node" ip link set "$IF_WORKLOAD" up
  ip link add "vp$i" netns "$node" type veth peer name net1 netns "$node-pod"
  nsx "$node" ip link set "vp$i" master "$IF_WORKLOAD" up
  nsx "$node-pod" ip addr add "$PROBE_IP/$WORKLOAD_PREFIX" dev net1
  nsx "$node-pod" ip addr add "${PROBE_IP%.*}.10/$WORKLOAD_PREFIX" dev net1
  nsx "$node-pod" ip link set net1 up
  nsx "$node-pod" ip route add 10.251.0.0/16 via "$WORKLOAD_GW"

  # routes from the rendered netplan file ("- to: X" followed by "via: Y")
  np=("$BUILD/$node/etc/netplan/60-"*-workload.yaml)
  awk '/- to:/{to=$3} /via:/{print to, $2}' "${np[0]}" | while read -r to via; do
    nsx "$node" ip route add "$to" via "$via" dev "$IF_CLUSTER"
  done

  # strongSwan config, bind-mounted over /etc by `ip netns exec`
  mkdir -p "/etc/netns/$node" "$WORK/$node"
  cp -a "$BUILD/$node/etc/swanctl" "/etc/netns/$node/swanctl"
  for sub in bliss ecdsa pkcs12 pkcs8 pubkey rsa x509aa x509ac x509crl x509ocsp; do
    mkdir -p "/etc/netns/$node/swanctl/$sub"
  done
  [[ -f /etc/netns/$node/swanctl/swanctl.conf ]] || cp /etc/swanctl/swanctl.conf "/etc/netns/$node/swanctl/"
  cp -a /etc/strongswan.d "/etc/netns/$node/strongswan.d"
  cp "$BUILD/$node/etc/strongswan.d/"zz-*.conf "/etc/netns/$node/strongswan.d/"
  cat >"/etc/netns/$node/strongswan.d/zzz-test.conf" <<EOF
charon-systemd {
    journal {
        default = -1
    }
    filelog {
        test {
            path = $WORK/$node/charon.log
            time_format = %T
            flush_line = yes
            default = 1
            ike = 2
            cfg = 2
        }
    }
}
charon {
    plugins {
        vici {
            socket = $(vici "$node")
        }
    }
}
EOF
done

log "Loading the rendered nftables guards"
for node in "${NODES[@]}"; do
  g="$BUILD/$node/etc/ipsec-guard/guard.nft"
  if nsx "$node" nft -c -f "$g" && nsx "$node" nft -f "$g" && nsx "$node" nft -f "$g"; then
    pass "$node: guard validates, loads, and reloads idempotently"
  else
    fail "$node: guard did not load"
  fi
done

# a host on the LAN with no IPsec at all
ip netns add "$ATTACKER"
ip link add lanx netns "$LAN" type veth peer name eth0 netns "$ATTACKER"
nsx "$LAN" ip link set lanx master br0 up
nsx "$ATTACKER" ip addr add "$(env_of "${NODES[0]}" CLUSTER_IP | awk -F. '{print $1"."$2"."$3".99"}')/$(env_of "${NODES[0]}" CLUSTER_PREFIX)" dev eth0
nsx "$ATTACKER" ip link set eth0 up

# --- charon -------------------------------------------------------------------------
log "Starting charon in every node namespace"
for node in "${NODES[@]}"; do
  ip netns exec "$node" charon-systemd >"$WORK/$node/stdout.log" 2>&1 &
  CHARON_PID[$node]=$!
done
for node in "${NODES[@]}"; do
  for _ in $(seq 50); do
    [[ -S /run/ipsec-test-$node.vici ]] && break
    sleep 0.2
  done
  out=$(swan "$node" --load-all --noprompt 2>&1) || {
    echo "$out"
    fail "$node: swanctl --load-all"
    continue
  }
  if grep -qiE 'warning|failed|error' <<<"$out"; then
    echo "$out"
    fail "$node: swanctl --load-all reported problems"
  else
    pass "$node: loaded $(grep -c 'loaded connection' <<<"$out") connections, $(grep -c 'loaded certificate' <<<"$out") certificates, $(grep -c 'private key' <<<"$out") private key, $(grep -ci 'ppk' <<<"$out") PPKs"
  fi
done

# Same bring-up the playbook performs: an initiator that loaded its config
# before its responder (boot race -> NO_PROPOSAL_CHOSEN) re-initiates every
# CHILD_SA that is not installed yet.
bring_up() {
  local node c sas
  for node in "${NODES[@]}"; do
    [[ -n ${CHARON_PID[$node]:-} ]] || continue
    sas=$(swan "$node" --list-sas 2>/dev/null || true)
    for c in $(initiated_by "$node"); do
      grep -Eq "^[[:space:]]+$c: #[0-9]+, reqid [0-9]+, INSTALLED" <<<"$sas" ||
        swan "$node" --initiate --child "$c" --timeout 5 >/dev/null 2>&1 || true
    done
  done
}

# --- 1 -------------------------------------------------------------------------------
log "1. IKE_SAs, CHILD_SA negotiation and installation"
bring_up
sleep 1
for node in "${NODES[@]}"; do
  sas=$(swan "$node" --list-sas 2>/dev/null || true)
  for t in $(tunnels_of "$node"); do
    if grep -Eq "^$t: #[0-9]+, ESTABLISHED, IKEv2" <<<"$sas"; then
      algo=$(grep -A4 -E "^$t: #" <<<"$sas" | grep -oE 'AES_GCM[^ ]+' | head -n1)
      pass "$node: IKE_SA $t ESTABLISHED ($algo)"
    else
      fail "$node: IKE_SA $t not established"
    fi
  done
done

if [[ $HAVE_ESP == 1 ]]; then
  for node in "${NODES[@]}"; do
    missing=()
    for _ in $(seq 20); do
      sas=$(swan "$node" --list-sas 2>/dev/null || true)
      missing=()
      for c in $(children_of "$node"); do
        grep -Eq "^[[:space:]]+$c: #[0-9]+, reqid [0-9]+, INSTALLED" <<<"$sas" || missing+=("$c")
      done
      [[ ${#missing[@]} -eq 0 ]] && break
      bring_up
      sleep 1
    done
    if [[ ${#missing[@]} -eq 0 ]]; then
      pass "$node: CHILD_SAs installed: $(children_of "$node")"
    else
      fail "$node: CHILD_SAs missing: ${missing[*]}"
    fi
  done
else
  # Without ESP in the kernel every CHILD_SA fails at SAD install (and the
  # responder then answers NO_PROPOSAL_CHOSEN). Prove that this is the ONLY
  # failure: every child was matched by its responder with the intended
  # selectors, and no responder rejected anything for policy reasons.
  errors='TS_UNACCEPTABLE|no acceptable proposal|AUTHENTICATION_FAILED|no matching CHILD_SA config|constraint check failed|traffic selectors unacceptable'
  for node in "${NODES[@]}"; do
    for c in $(children_of "$node"); do
      if grep -qh "found matching child config \"$c\"" "$WORK"/*/charon.log; then
        pass "$node: $c negotiated by its responder (fails only at kernel SAD install)"
      else
        fail "$node: $c never matched by a responder"
      fi
    done
    bad=$(grep -cE "$errors" "$WORK/$node/charon.log" || true)
    if [[ $bad -eq 0 ]]; then
      pass "$node: no selector/proposal/authentication rejections in the charon log"
    else
      fail "$node: $bad selector/proposal/authentication rejections in the charon log"
      grep -E "$errors" "$WORK/$node/charon.log" | head -5
    fi
  done
fi

# Trap policies are installed by the kernel even without ESP support.
for node in "${NODES[@]}"; do
  pols=$(swan "$node" --list-pols 2>/dev/null || true)
  missing=()
  for c in $(children_of "$node"); do
    # format: "<ike>/<child>, TUNNEL|TRANSPORT"
    grep -Eq "^[^/]+/$c, (TUNNEL|TRANSPORT)" <<<"$pols" || missing+=("$c")
  done
  if [[ ${#missing[@]} -eq 0 ]]; then
    pass "$node: trap policy for every CHILD_SA ($(ip -n "$node" xfrm policy | grep -c '^src') kernel xfrm policies)"
  else
    fail "$node: no trap policy for ${missing[*]}"
  fi
done

# --- traffic helper ------------------------------------------------------------------
traffic() {
  local a b dst
  for a in "${NODES[@]}"; do
    for b in "${NODES[@]}"; do
      [[ $a == "$b" ]] && continue
      dst=$(env_of "$b" CLUSTER_IP)
      if nsx "$a" ping -c 2 -i 0.2 -W 1 -q "$dst" >/dev/null 2>&1; then echo "ok node $a -> $b $dst"; else echo "no node $a -> $b $dst"; fi
      for dst in "$(env_of "$b" PROBE_IP)" "$(env_of "$b" PROBE_IP | sed 's/\.[0-9]*$/.10/')"; do
        if nsx "$a-pod" ping -c 2 -i 0.2 -W 1 -q "$dst" >/dev/null 2>&1; then echo "ok pod $a -> $b $dst"; else echo "no pod $a -> $b $dst"; fi
      done
    done
  done
}

# --- 2 + 3 -------------------------------------------------------------------------
log "2./3. Traffic across every pair while sniffing the LAN"
nsx "$LAN" timeout 60 tcpdump -U -ni br0 -w "$WORK/lan.pcap" ip >/dev/null 2>&1 &
sniffer=$!
sleep 1
results=$(traffic)
if [[ $HAVE_ESP == 1 ]]; then
  while read -r st kind rest; do
    if [[ $st == ok ]]; then pass "$kind $rest"; else fail "$kind $rest"; fi
  done <<<"$results"
  b=${NODES[1]}
  b_ip=$(env_of "$b" CLUSTER_IP)
  nsx "$b" timeout 15 nc -l 5001 >"$WORK/tcp.out" 2>/dev/null &
  listener=$!
  sleep 0.5
  head -c 2000000 /dev/urandom | nsx "${NODES[0]}" timeout 10 nc -N "$b_ip" 5001 2>/dev/null || true
  wait "$listener" 2>/dev/null || true
  got=$(stat -c %s "$WORK/tcp.out")
  if [[ $got -eq 2000000 ]]; then pass "TCP 2 MB ${NODES[0]} -> $b (full-size segments under ESP)"; else fail "TCP ${NODES[0]} -> $b received $got of 2000000 bytes"; fi
else
  blocked=$(grep -c '^no' <<<"$results" || true)
  passed=$(grep -c '^ok' <<<"$results" || true)
  if [[ $passed -eq 0 ]]; then
    skip "reachability needs ESP; all $blocked flows were held back by the trap policies (correct without SAs)"
  else
    fail "$passed flows passed although no SA could be installed"
  fi
fi
sleep 1
kill "$sniffer" 2>/dev/null || true
wait "$sniffer" 2>/dev/null || true
total=$( (tcpdump -nr "$WORK/lan.pcap" 2>/dev/null || true) | wc -l)
esp=$( (tcpdump -nr "$WORK/lan.pcap" esp 2>/dev/null || true) | wc -l)
clear=$(sniff_clear "$WORK/lan.pcap" | wc -l)
if [[ $clear -eq 0 ]]; then
  pass "LAN capture: $total IPv4 packets, $esp ESP, 0 clear text"
else
  fail "LAN capture: $total IPv4 packets, $esp ESP, $clear CLEAR TEXT"
  sniff_clear "$WORK/lan.pcap" | head
fi

# --- 4 -------------------------------------------------------------------------------
log "4. Every CHILD_SA carried traffic in both directions"
if [[ $HAVE_ESP == 1 ]]; then
  for node in "${NODES[@]}"; do
    raw=$(swan "$node" --list-sas --raw 2>/dev/null)
    for c in $(children_of "$node"); do
      blk=$(grep -oE "name=$c [^}]*" <<<"$raw" | head -n1)
      bin=$(grep -oE 'bytes-in=[0-9]+' <<<"$blk" | cut -d= -f2)
      bout=$(grep -oE 'bytes-out=[0-9]+' <<<"$blk" | cut -d= -f2)
      if [[ ${bin:-0} -gt 0 && ${bout:-0} -gt 0 ]]; then
        pass "$node: $c in=${bin}B out=${bout}B"
      else
        fail "$node: $c in=${bin:-?}B out=${bout:-?}B"
      fi
    done
  done
else
  skip "per-SA byte counters need ESP"
fi

# --- 5 -------------------------------------------------------------------------------
log "5. A LAN host without IPsec cannot reach the nodes"
for node in "${NODES[@]}"; do
  ip_=$(env_of "$node" CLUSTER_IP)
  if nsx "$ATTACKER" ping -c 2 -W 1 -q "$ip_" >/dev/null 2>&1; then
    fail "attacker reached $node ($ip_)"
  else
    pass "attacker -> $node ($ip_) dropped"
  fi
done
n=$(nsx "${NODES[0]}" nft list table inet ipsec_guard | grep 'clear text received' | grep -oE 'packets [0-9]+' | awk '{print $2}')
if [[ ${n:-0} -gt 0 ]]; then pass "${NODES[0]} guard input counter: $n clear-text packets dropped"; else fail "${NODES[0]} guard input counter is ${n:-0}"; fi

# --- 6 -------------------------------------------------------------------------------
n0=${NODES[0]}
log "6. Trap policies alone: guard removed on $n0, charon running"
nsx "$n0" nft delete table inet ipsec_guard
nsx "$LAN" timeout 30 tcpdump -U -ni br0 -w "$WORK/lan-noguard.pcap" ip >/dev/null 2>&1 &
sniffer=$!
sleep 1
for b in "${NODES[@]:1}"; do
  nsx "$n0" ping -c 2 -W 1 -q "$(env_of "$b" CLUSTER_IP)" >/dev/null 2>&1 || true
  nsx "$n0-pod" ping -c 2 -W 1 -q "$(env_of "$b" PROBE_IP)" >/dev/null 2>&1 || true
done
sleep 1
kill "$sniffer" 2>/dev/null || true
wait "$sniffer" 2>/dev/null || true
n0_ip=$(env_of "$n0" CLUSTER_IP | sed 's/\./\\./g')
leak=$(sniff_clear "$WORK/lan-noguard.pcap" | grep -cE "IP ($n0_ip|10\.251\.)[ .]" || true)
if [[ $leak -eq 0 ]]; then
  pass "$n0 without guard: no clear text from $n0 (trap policies cover every selector)"
else
  fail "$n0 without guard: $leak clear-text packets from $n0"
  sniff_clear "$WORK/lan-noguard.pcap" | head
fi
nsx "$n0" nft -f "$BUILD/$n0/etc/ipsec-guard/guard.nft"

# --- 7 -------------------------------------------------------------------------------
victim=${NODES[-1]}
log "7. Guard alone: charon stopped on $victim (it flushes its policies and SAs)"
kill "${CHARON_PID[$victim]}"
wait "${CHARON_PID[$victim]}" 2>/dev/null || true
unset "CHARON_PID[$victim]"
sleep 1
remaining=$(ip -n "$victim" xfrm policy | grep -c '^src' || true)
if [[ $remaining -eq 0 ]]; then pass "$victim: no xfrm policies left - only the guard stands"; else skip "$victim: $remaining xfrm policies still present"; fi
nsx "$LAN" timeout 30 tcpdump -U -ni br0 -w "$WORK/lan-down.pcap" ip >/dev/null 2>&1 &
sniffer=$!
sleep 1
for b in "${NODES[@]:0:${#NODES[@]}-1}"; do
  if nsx "$victim" ping -c 2 -W 1 -q "$(env_of "$b" CLUSTER_IP)" >/dev/null 2>&1; then
    fail "$victim reached $b without IPsec"
  else
    pass "$victim -> $b blocked"
  fi
  if nsx "$victim-pod" ping -c 2 -W 1 -q "$(env_of "$b" PROBE_IP)" >/dev/null 2>&1; then
    fail "$victim pod reached $b pod without IPsec"
  else
    pass "$victim pod -> $b pod blocked"
  fi
done
sleep 1
kill "$sniffer" 2>/dev/null || true
wait "$sniffer" 2>/dev/null || true
v_ip=$(env_of "$victim" CLUSTER_IP | sed 's/\./\\./g')
leak=$(sniff_clear "$WORK/lan-down.pcap" | grep -cE "IP ($v_ip|10\.251\.)[ .]" || true)
if [[ $leak -eq 0 ]]; then
  pass "no clear text from $victim on the LAN with its IKE daemon dead"
else
  fail "$leak clear-text packets from $victim on the LAN"
  sniff_clear "$WORK/lan-down.pcap" | head
fi
for rule in 'clear text would leave' 'workload traffic must leave in ESP'; do
  n=$(nsx "$victim" nft list table inet ipsec_guard | grep "$rule" | grep -oE 'packets [0-9]+' | awk '{print $2}')
  if [[ ${n:-0} -gt 0 ]]; then pass "$victim guard \"$rule\": $n packets dropped"; else fail "$victim guard \"$rule\": counter is ${n:-0}"; fi
done

# --- verify script --------------------------------------------------------------------
log "scripts/verify-ipsec.sh on $n0"
mapfile -t n0_children < <(children_of "$n0" | tr ' ' '\n')
if [[ $HAVE_ESP == 1 ]]; then
  alive=()
  sas=$(swan "$n0" --list-sas)
  for c in "${n0_children[@]}"; do
    grep -Eq "^[[:space:]]+$c: .*INSTALLED" <<<"$sas" && alive+=("$c")
  done
  if nsx "$n0" "$SCRIPT_DIR/../scripts/verify-ipsec.sh" -u "$(vici "$n0")" -t 3 "${alive[@]}"; then
    pass "verify-ipsec.sh exit 0"
  else
    fail "verify-ipsec.sh exit non-zero"
  fi
else
  out=$(nsx "$n0" "$SCRIPT_DIR/../scripts/verify-ipsec.sh" -u "$(vici "$n0")" -t 3 "${n0_children[@]}" || true)
  while IFS= read -r line; do printf '        %s\n' "$line"; done <<<"$out"
  if grep -q '^OK    nft table' <<<"$out" && grep -q '^OK    no clear-text egress' <<<"$out" && grep -q '^FAIL' <<<"$out"; then
    pass "verify-ipsec.sh: guard and egress checks OK; uninstalled SAs reported as FAIL"
  else
    fail "verify-ipsec.sh output unexpected"
  fi
fi

log "Result: $PASS passed, $FAILED failed, $SKIPPED skipped (kernel ESP: $([[ $HAVE_ESP == 1 ]] && echo yes || echo no))"
[[ $FAILED -eq 0 ]]
