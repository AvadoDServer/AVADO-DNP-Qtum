#!/bin/bash
# End-to-end test of the way back to the real chain (build/monitor/chainrepair.js),
# on regtest (no network access needed, about 10 minutes with amd64 emulation).
#
#   test/chain-repair-e2e.sh qtum.avado.dnp.dappnode.eth:0.0.19 [image without the repair]
#
# Two nodes share a chain, then they split, as on a hard fork that one of them
# missed. The wrong chain is the longer one, so a node on it never leaves it by
# itself although it is connected to the real one. Then the package starts on
# the wrong chain's data:
#   repair       goes back, ends on the real chain; the wallet keeps its keys and
#                the coins from before the split, loses the rewards of the wrong chain
#   interrupted  the container is restarted, then qtumd is killed, while it goes back
#   recent       a node whose last block is recent is never touched
#   right        a node on the real chain with an old last block is never touched
#   old          (with a second image) the released package stays stuck
set -euo pipefail
IMAGE=${1:?usage: $0 <image> [image without the repair]}
OLD_IMAGE=${2:-}
ID=qtum-chain-$$
WORK=$(mktemp -d)
P="--platform linux/amd64"
SPLIT=601        # the first block that differs
WRONG=${WRONG_BLOCKS:-2500} # how many blocks the wrong chain has from there
REAL=40          # and the real one
cleanup() {
    docker ps -aq --filter "name=^$ID" | xargs docker rm -f >/dev/null 2>&1 || true
    docker volume ls -q --filter "name=^$ID" | xargs docker volume rm >/dev/null 2>&1 || true
    docker network rm "$ID" >/dev/null 2>&1 || true
    rm -rf "$WORK"
}
trap cleanup EXIT
die() { echo "FAIL $*"; exit 1; }
until_true() { # seconds, command...
    local end=$((SECONDS + $1)); shift
    until "$@" >/dev/null 2>&1; do [ $SECONDS -lt $end ] || return 1; sleep 0.5; done
}
cli() { local c=$1; shift; docker exec "$c" qtum-cli -regtest -rpcport=3889 -rpcuser=avado -rpcpassword=avado1234 "$@"; }
plain_node() { # name volume [options]: qtumd alone, without the package around it
    # (-superstaking as in the package: it adds indexes, without them the package cannot open this data)
    local name=$1 volume=$2; shift 2
    docker run -d $P --name "$name" --network "$ID" -v "$volume:/package/data" --entrypoint qtumd "$IMAGE" \
        -regtest -datadir=/package/data/qtum -rpcport=3889 -rpcuser=avado -rpcpassword=avado1234 -listen=1 -port=3888 -fallbackfee=0.01 -superstaking "$@" >/dev/null
    until_true 120 cli "$name" getblockcount || die "$name does not start"
}
mine() { # node, blocks, address: in lots, so that no call takes too long
    local left=$2
    while [ "$left" -gt 0 ]; do
        local n=$((left > 250 ? 250 : left)); cli "$1" generatetoaddress $n "$3" >/dev/null; left=$((left - n))
    done
}
same_tip() { [ "$(cli "$1" getbestblockhash)" = "$(cli "$2" getbestblockhash)" ]; }

docker network create --internal "$ID" >/dev/null
for v in wrong real; do
    docker volume create "$ID-$v" >/dev/null
    docker run --rm $P -v "$ID-$v:/package/data" --entrypoint sh "$IMAGE" -c '
        awk "/^\[/{s=1} s || !/^(addnode|rpcbind)=/" /package/data/qtum.conf > /tmp/q && cat /tmp/q > /package/data/qtum.conf
        mkdir -p /package/data/qtum'
done
NOW=$(date +%s)
OLD=$((NOW - 20 * 86400))
echo "making the shared chain ($((SPLIT - 1)) blocks), then the wrong one ($WRONG blocks) and the real one ($REAL blocks)"
plain_node "$ID-w" "$ID-wrong" -staking=0 -mocktime=$OLD
cli "$ID-w" createwallet "" >/dev/null
MINE=$(cli "$ID-w" getnewaddress "" legacy)
mine "$ID-w" $((SPLIT - 1)) "$MINE"
BALANCE=$(cli "$ID-w" getbalances | jq -c '.mine')
plain_node "$ID-r" "$ID-real" -staking=0 -mocktime=$OLD -connect="$ID-w:3888"
until_true 180 same_tip "$ID-r" "$ID-w" || die "the two nodes do not share a chain"
cli "$ID-r" createwallet other >/dev/null
OTHER=$(cli "$ID-r" getnewaddress "" legacy)
docker network disconnect "$ID" "$ID-w"
mine "$ID-w" "$WRONG" "$MINE" &
cli "$ID-r" setmocktime $((OLD + 600))
mine "$ID-r" "$REAL" "$OTHER"
wait
SPLIT_HASH=$(cli "$ID-r" getblockhash $SPLIT)
WRONG_HASH=$(cli "$ID-w" getblockhash $SPLIT)
WRONG_TIP=$(cli "$ID-w" getblockcount)
[ "$SPLIT_HASH" != "$WRONG_HASH" ] || die "the chains did not split"
# the real node refuses the wrong chain, as every updated node on mainnet does
# (on regtest both chains follow the rules, so it would take the longer one)
cli "$ID-r" submitheader "$(cli "$ID-w" getblockheader "$WRONG_HASH" false)" >/dev/null
cli "$ID-r" invalidateblock "$WRONG_HASH"
REAL_TIP=$(cli "$ID-r" getbestblockhash)
docker stop -t 120 "$ID-w" >/dev/null; docker rm "$ID-w" >/dev/null
echo "ok   split at block $SPLIT: wrong chain up to $WRONG_TIP, real chain up to $(cli "$ID-r" getblockcount)"

package() { # case, source volume, image, [extra qtumd options]: the package on a copy of that data
    local name=$ID-$1 src=$2 image=$3; shift 3
    docker volume create "$name" >/dev/null
    docker run --rm $P -v "$src:/from:ro" -v "$name:/to" --entrypoint sh "$IMAGE" -c 'cp -a /from/. /to/ && rm -f /to/qtum/regtest/.lock /to/qtum/regtest/wallets/.walletlock'
    docker run -d $P --name "$name" --network "$ID" -v "$name:/package/data" -e "QTUM_MONITOR_TEST_FORKS=$SPLIT:$SPLIT_HASH" \
        -e "EXTRA_OPTS=-regtest -rpcport=3889 -staking=0 -connect=$ID-r:3888 $*" "$image" >/dev/null
}
# (the monitor itself: nginx does not start here, it needs the certificate from the internet)
status() { docker exec "$1" curl -s -m 10 http://127.0.0.1:3000/walletstatus 2>/dev/null | jq -r "$2" 2>/dev/null; }
is() { [ "$(status "$1" "$2")" = "$3" ]; }
logs_of() { docker logs "$1" 2>&1 > "$WORK/$1.log" 2>&1 || true; cat "$WORK/$1.log"; }
bad() { echo "FAIL $1: $2"; logs_of "$ID-$1" | grep -E "monitor|QTUM_" | tail -15; return 1; }
repaired() { # case: on the real chain, with the wallet as it was before the split
    local c=$ID-$1
    until_true 300 is "$c" .chainRepair.state done || { bad "$1" "the repair did not finish"; return 1; }
    until_true 180 same_tip "$c" "$ID-r" || { bad "$1" "not on the real chain (block $(cli "$c" getblockcount))"; return 1; }
    until_true 120 is "$c" .state ready || { bad "$1" "the wallet is not ready"; return 1; }
    [ "$(cli "$c" getaddressinfo "$MINE" | jq -r .ismine)" = true ] || { bad "$1" "the wallet lost its key"; return 1; }
    local want got
    want=$(jq -r '.trusted + .immature' <<<"$BALANCE"); got=$(cli "$c" getbalances | jq -r '.mine | .trusted + .immature')
    [ "$want" = "$got" ] || { bad "$1" "balance $got, before the split it was $want"; return 1; }
    [ "$(docker exec "$c" sh -c 'ls -d /package/data/wallet-backups/*-before-chain-repair | wc -l')" -eq 1 ] || { bad "$1" "not exactly one wallet copy"; return 1; }
    docker exec "$c" sh -c 'head -c 15 /package/data/wallet-backups/*-before-chain-repair/wallet.dat' | grep -q "SQLite format 3" || { bad "$1" "the wallet copy is not a wallet"; return 1; }
}
checked() { [ "$(logs_of "$1" | grep -c "chain check: nothing to repair" || true)" -ge "$2" ]; }
connected() { cli "$1" getpeerinfo | jq -e 'length > 0'; }
untouched() { # case, tip: still exactly there after the first check, and after a longer look
    local c=$ID-$1
    until_true 300 checked "$c" 1 || { bad "$1" "the chain was not checked"; return 1; }
    until_true 60 connected "$c" || { bad "$1" "not connected to the real node"; return 1; }
    until_true 60 is "$c" '.state + " " + (.chainRepair | tostring)' "ready null" || { bad "$1" "wallet and repair: $(status "$c" '.state, .chainRepair')"; return 1; }
    ! logs_of "$c" | grep -q "QTUM_CHAIN_REPAIR" || { bad "$1" "a repair was started"; return 1; }
    [ "$(cli "$c" getblockcount)" = "$2" ] || { bad "$1" "block $(cli "$c" getblockcount), expected $2"; return 1; }
}

case_repair() {
    package repair "$ID-wrong" "$IMAGE"; local c=$ID-repair
    repaired repair || return 1
    echo "ok   repair: on the real chain; keys, coins from before the split and one wallet copy are there"
    local n; n=$(logs_of "$c" | grep -c "QTUM_CHAIN_REPAIR=running" || true)
    until_true 60 checked "$c" 1 || { bad repair "no check after the repair"; return 1; }
    local checks; checks=$(logs_of "$c" | grep -c "chain check: nothing to repair")
    docker restart -t 180 "$c" >/dev/null
    until_true 300 checked "$c" $((checks + 1)) || { bad repair "the chain was not checked after a restart"; return 1; }
    [ "$(logs_of "$c" | grep -c "QTUM_CHAIN_REPAIR=running" || true)" = "$n" ] || { bad repair "it started again after a restart"; return 1; }
    same_tip "$c" "$ID-r" || { bad repair "left the real chain after a restart"; return 1; }
    echo "ok   repair: a restart changes nothing"
}
killed() { logs_of "$1" | grep -q "exited: qtum (terminated by SIGKILL"; }
going_back() { local b; b=$(cli "$1" getblockcount) && [ "$b" -lt $((WRONG_TIP - $2)) ] && [ "$b" -ge $SPLIT ]; }
case_interrupted() {
    package interrupted "$ID-wrong" "$IMAGE"; local c=$ID-interrupted at
    until_true 300 going_back "$c" 20 || { bad interrupted "never seen going back (make WRONG_BLOCKS larger)"; return 1; }
    docker stop -t 180 "$c" >/dev/null
    at=$(docker run --rm $P -v "$c:/data:ro" --entrypoint cat "$IMAGE" /data/wallet-state.json | jq -r .chainRepair.state)
    [ "$at" = running ] || { bad interrupted "stopped in the middle, and the state is '$at'"; return 1; }
    docker start "$c" >/dev/null
    at=$(docker exec "$c" sh -c 'grep -h "new best=\|UpdateTip" /package/data/qtum/regtest/debug.log | tail -1' | grep -oE 'height=[0-9]+' || true)
    echo "ok   interrupted: container restarted while going back ($at)"
    until_true 120 going_back "$c" 60 || { bad interrupted "not going on after the restart"; return 1; }
    docker exec "$c" supervisorctl -c /etc/supervisord/supervisord.conf signal KILL qtum >/dev/null
    until_true 30 killed "$c" || { bad interrupted "qtumd was not killed"; return 1; }
    echo "ok   interrupted: qtumd killed while going back"
    # Qtum comes back by itself, and so does the repair (not only at the next check, 10 minutes later)
    until_true 120 is "$c" .chainRepair.state done || { bad interrupted "not going on after the kill"; return 1; }
    repaired interrupted || return 1
    [ "$(logs_of "$c" | grep -c "QTUM_CHAIN_REPAIR=running" || true)" -ge 2 ] || { bad interrupted "it was not interrupted"; return 1; }
    echo "ok   interrupted: goes on after it and ends on the real chain, still one wallet copy"
}
case_recent() {
    # the same wrong chain with one block from today on top
    docker volume create "$ID-wrong-recent" >/dev/null
    docker run --rm $P -v "$ID-wrong:/from:ro" -v "$ID-wrong-recent:/to" --entrypoint sh "$IMAGE" -c 'cp -a /from/. /to/ && rm -f /to/qtum/regtest/.lock'
    plain_node "$ID-m" "$ID-wrong-recent" -staking=0 -connect=0
    cli "$ID-m" generatetoaddress 1 "$MINE" >/dev/null; docker stop -t 120 "$ID-m" >/dev/null
    package recent "$ID-wrong-recent" "$IMAGE"
    untouched recent $((WRONG_TIP + 1)) && echo "ok   recent: a node with a recent last block is not touched"
}
case_right() {
    plain_node "$ID-c" "$ID-right-src" -staking=0 -connect="$ID-r:3888"
    cli "$ID-c" createwallet "" >/dev/null
    until_true 180 same_tip "$ID-c" "$ID-r" || die "copy of the real chain"
    docker stop -t 120 "$ID-c" >/dev/null
    docker run --rm $P -v "$ID-wrong:/from:ro" -v "$ID-right-src:/to" --entrypoint cp "$IMAGE" /from/qtum.conf /to/qtum.conf
    package right "$ID-right-src" "$IMAGE"
    untouched right "$(cli "$ID-r" getblockcount)" && echo "ok   right: a node on the real chain is not touched"
}
case_old() {
    package old "$ID-wrong" "$OLD_IMAGE"
    until_true 300 is "$ID-old" .state ready || { bad old "not ready"; return 1; }
    until_true 60 connected "$ID-old" || { bad old "not connected to the real node"; return 1; }
    sleep 25
    [ "$(cli "$ID-old" getblockcount)" = "$WRONG_TIP" ] || { bad old "it left the wrong chain by itself, so this test proves nothing"; return 1; }
    echo "ok   old: the package without the repair stays stuck at $WRONG_TIP, connected to the real chain"
}

docker volume create "$ID-right-src" >/dev/null
docker run --rm $P -v "$ID-right-src:/package/data" --entrypoint mkdir "$IMAGE" -p /package/data/qtum
# the cases are independent of each other (each on its own copy of the data)
pids=()
for t in repair interrupted recent right ${OLD_IMAGE:+old}; do "case_$t" & pids+=($!); done
failed=0
for p in "${pids[@]}"; do wait "$p" || failed=1; done
[ "$(cli "$ID-r" getbestblockhash)" = "$REAL_TIP" ] || { echo "FAIL the real node left the real chain, so the results above prove nothing"; failed=1; }
[ $failed = 0 ] || { echo "SOME CHECKS FAILED"; exit 1; }
echo "all checks passed"
