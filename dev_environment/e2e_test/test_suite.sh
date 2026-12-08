#!/usr/bin/env bash
set -eux
export GOCOVERDIR="/root/coverdata/int"
# this script needs to run as root account, check it
if [[ $EUID -ne 0 ]]; then
    echo "This script must be run as root"
    exit 1
fi
RED='\033[0;31m'
NC='\033[0m' # No Color
GREEN='\033[0;32m'

close() {
    files=("err" "progids.txt" "tmp" "output.json" "names.txt" "map_names.txt" "l3afd.log")
    for d in ${files[@]}; do
        if test -f $d; then
            rm $d
        fi
    done
}

logerr() {
    str=$1
    close
    printf "${RED} error: ${str} ${NC}\n"
    exit 1
}

logsuc() {
    str=$1
    printf "${GREEN}${str}${NC}\n"
}

# log_has - greps l3afd's stdout for a pattern, bounded so a tty/pipe fd never hangs the suite.
log_has() {
    pattern=$1
    pid=$2
    timeout 5 grep -qE -- "$pattern" /proc/${pid}/fd/1 2>/dev/null
}

# log_readable - true if l3afd's stdout is grep-able (a redirected file, not a tty/pipe).
log_readable() {
    [ -r "/proc/$1/fd/1" ]
}

IP=192.168.15.80
# traffic_gen - optional $2 overrides the ingress target IP and optional $3 the
# egress target IP, i.e. the netns peer (used by stale-interface tests).
traffic_gen() {
    local target_ip=${2:-192.168.15.80}
    local egress_ip=${3:-192.168.15.1}
    if [ $1 == "ingress" ]; then
        ip netns exec bpf bash -c "hey -n 2000 -c 200 http://${target_ip}:8080" >/dev/null
    elif [ $1 == "egress" ]; then
        hey -n 2000 -c 200 http://${egress_ip}:8080 >/dev/null
    else
        echo "Provide valid direction"
        exit 1
    fi
}

validate() {
    exp_output=$1
    api_name=$2
    touch progids.txt tmp output.json names.txt err
    curl -sS http://${IP}:7080/l3af/configs/v1/ibpfbr >output.json 2>&1
    echo >>output.json
    if cmp -s output.json /root/l3af-arch/dev_environment/e2e_test/$exp_output; then
        curl -sS http://${IP}:8899/bpfs/ibpfbr | jq ".[].ProgID" >progids.txt 2>err
        if [ -s err ]; then
            cat err
            logerr "curl request to debug api failed"
        fi
        curl -sS http://$IP:8899/bpfs/ibpfbr | jq ".[].Program.name" >names.txt 2>err
        if [ -s err ]; then
            cat err
            logerr "curl request to debug api failed"
        fi
        curl -sS http://$IP:8899/bpfs/ibpfbr | jq ".[].Program.map_name" >map_names.txt 2>err
        if [ -s err ]; then
            cat err
            log err "curl request to debug api failed"
        fi
        idarray=()
        while IFS= read -r line; do
            idarray+=("$line")
        done <"progids.txt"
        for str in "${idarray[@]}"; do
            bpftool prog show id $str >tmp
            if [ ! -s tmp ]; then
                logerr "Program with ProgID ${str} is not running"
            fi
            cat /dev/null >tmp
        done
        cl_datapath_verification "ingress"
        rl_datapath_verification "ingress"
        tm_datapath_verification "ingress"
        tm_datapath_verification "egress"
        ipfix_datapath_verification "ingress"
        ipfix_datapath_verification "egress"
        logsuc "$api_name API SUCCESS"
        printf "\n"
    else
        diff /root/l3af-arch/dev_environment/e2e_test/$exp_output output.json
        logerr "$api_name API FAILED"
        printf "\n"
    fi
}

# rl_datapath_verification - $1 direction, optional $2 target IP (stale tests). With
# $2 set, requires a strict increase (fresh map after reload) instead of just "changed".
rl_datapath_verification() {
    local direction=$1
    local target_ip=${2:-}
    if [ -n "$target_ip" ] || grep -q "ratelimiting" names.txt; then
        if [ -n "$target_ip" ]; then
            # let metrics publish ticker catch up to the reloaded program's map
            sleep 2
        fi
        before_rl_drop_count=$(curl -sS $IP:8898/metrics | grep rl_drop_count_map_0_scalar | tail -1 | awk '{print $NF}')
        before_rl_drop_count=${before_rl_drop_count:-0}
        for i in {1..100}; do
            traffic_gen "$direction" "$target_ip"
            after_rl_drop_count=$(curl -sS $IP:8898/metrics | grep rl_drop_count_map_0_scalar | tail -1 | awk '{print $NF}')
            after_rl_drop_count=${after_rl_drop_count:-0}
            if [ -n "$target_ip" ]; then
                if [[ $((after_rl_drop_count - before_rl_drop_count)) -gt 0 ]]; then
                    logsuc "ratelimiting updated the metrics maps"
                    return
                fi
            else
                if [[ $((after_rl_drop_count - before_rl_drop_count)) -ne 0 ]]; then
                    logsuc "ratelimiting updated the metrics maps"
                    return
                fi
            fi
            sleep 1
        done
        logerr "ratelimiting not updating maps"
    fi
}

# cl_datapath_verification - see rl_datapath_verification for the optional $2 semantics.
cl_datapath_verification() {
    local direction=$1
    local target_ip=${2:-}
    if [ -n "$target_ip" ] || grep -q "connection-limit" names.txt; then
        if [ -n "$target_ip" ]; then
            sleep 2
        fi
        before_cl_recv_count=$(curl -sS $IP:8898/metrics | grep cl_recv_count_map_0_scalar | tail -1 | awk '{print $NF}')
        before_cl_recv_count=${before_cl_recv_count:-0}
        for i in {1..100}; do
            traffic_gen "$direction" "$target_ip"
            after_cl_recv_count=$(curl -sS $IP:8898/metrics | grep cl_recv_count_map_0_scalar | tail -1 | awk '{print $NF}')
            after_cl_recv_count=${after_cl_recv_count:-0}
            if [ -n "$target_ip" ]; then
                if [[ $((after_cl_recv_count - before_cl_recv_count)) -gt 0 ]]; then
                    logsuc "connection-limit updated the metrics maps"
                    return
                fi
            else
                if [ $((after_cl_recv_count - before_cl_recv_count)) -ne 0 ]; then
                    logsuc "connection-limit updated the metrics maps"
                    return
                fi
            fi
            sleep 1
        done
        logerr "connection-limit not updating the metrics maps"
    fi
}

# ipfix_datapath_verification - $1 direction. Optional $2 interface, $3 ingress
# target IP and $4 egress (netns peer) IP for the stale TC tests; when $2 is set
# the names.txt/map_names.txt gate is bypassed and capture runs on that interface.
ipfix_datapath_verification() {
    local direction=$1
    local capture_iface=${2:-ibpfbr}
    local target_ip=${3:-}
    local egress_ip=${4:-}
    mapname="ipfix_${direction}_jmp_table"
    if [ -n "${2:-}" ] || (grep -q "ipfix-flow-exporter" names.txt && grep -q $mapname map_names.txt); then
        touch first first_err second second_err
        tcpdump -i ${capture_iface} port 8080 -c 2 >first 2>first_err &
        local tcpdump_pid1=$!
        tcpdump -i lo port 49280 -c 2 >second 2>second_err &
        local tcpdump_pid2=$!
        sleep 4
        traffic_gen "$direction" "$target_ip" "$egress_ip"
        for i in {1..100}; do
            if [[ $(cat first | wc -l) -gt 0 ]] && [[ $(cat second | wc -l) -gt 0 ]]; then
                logsuc "ipfix-flow-exporter (${direction}) collector is receiving packets"
                kill $tcpdump_pid1 $tcpdump_pid2 2>/dev/null || true
                rm first second first_err second_err
                return
            fi
            sleep 1
        done
        kill $tcpdump_pid1 $tcpdump_pid2 2>/dev/null || true
        rm first second first_err second_err
        logerr "ipfix-flow-exporter (${direction}) collector not receiving packets"
    fi
}

tm_datapath_verification() {
    mapname="mirroring_$1_jmp_table"
    if grep -q "traffic-mirroring" names.txt && grep -q $mapname map_names.txt; then
        touch tm_first tm_first_err
        touch tm_second tm_second_err
        tcpdump -i gue1 -c 2 >tm_first 2>tm_first_err &
        tcpdump -i lo udp and port 6081 -c 2 >tm_second 2>tm_second_err &
        sleep 4
        traffic_gen $1
        for i in {1..100}; do
            if [[ $(cat tm_first | wc -l) -gt 0 ]] && [[ $(cat tm_second | wc -l) -gt 0 ]]; then
                logsuc "traffic-mirroring ($1) mirroring the packets"
                rm tm_first tm_first_err
                rm tm_second tm_second_err
                return
            fi
            sleep 1
        done
        cat tm_first_err
        cat tm_second_err
        rm tm_first tm_first_err
        rm tm_second tm_second_err
        logerr "traffic-mirroring ($1) not mirroring the packets"
    fi
}

stale_interface_detection_test() {
    local iface="stale0"
    local payload_dir="/root/l3af-arch/dev_environment/e2e_test"

    touch stale_err stale_tmp

    curl --max-time 120 -v -X POST http://${IP}:7080/l3af/configs/v1/add \
        -H "Content-Type: application/json" \
        -d "@${payload_dir}/add_stale_payload.json"
    if [ $? -ne 0 ]; then
        rm -f stale_err stale_tmp
        logerr "stale interface test: curl request to the add API failed"
        return
    fi
    sleep 5

    initial_progid=$(curl -sS http://${IP}:8899/bpfs/${iface} | jq ".[0].ProgID" || true)
    if [ -z "$initial_progid" ] || [ "$initial_progid" == "null" ]; then
        rm -f stale_err stale_tmp
        logerr "stale interface test: program failed to attach to ${iface}"
        return
    fi
    bpftool prog show id $initial_progid >stale_tmp 2>stale_err
    if [ ! -s stale_tmp ]; then
        cat stale_err
        rm -f stale_err stale_tmp
        logerr "stale interface test: initial ProgID ${initial_progid} is not running"
        return
    fi
    logsuc "stale interface test: ${iface} attached with ProgID ${initial_progid}"

    # Baseline before staleness is induced.
    rl_datapath_verification "ingress" "192.168.20.80"

    # Rename the live interface out of the way (link/ifindex stay intact) and
    # create a fresh device under the old name, so "stale0" now points at a
    # different ifindex than the link reports - the mismatch isAttachedToInterface()
    # must detect and recover from. IP/peer move with it so traffic can still be driven.
    ip addr flush dev ${iface}
    ip link set dev ${iface} down
    ip link set dev ${iface} name ${iface}-old
    ip link set dev ${iface}-old up
    ip netns exec bpf ip addr flush dev ${iface}-peer || true
    ip netns exec bpf ip link set ${iface}-peer down || true

    ip link add ${iface} type veth peer name ${iface}-new-peer
    ip addr add 192.168.20.80/24 dev ${iface}
    ip link set ${iface} up
    ip link set ${iface}-new-peer netns bpf
    ip netns exec bpf ip addr add 192.168.20.1/24 dev ${iface}-new-peer
    ip netns exec bpf ip link set ${iface}-new-peer up

    new_progid=""
    for i in {1..100}; do
        candidate=$(curl -sS http://${IP}:8899/bpfs/${iface} | jq ".[0].ProgID" 2>/dev/null || true)
        # ProgID is transiently 0 while l3afd stops/restarts the program; wait for a real ID.
        if [[ "$candidate" =~ ^[0-9]+$ ]] && [ "$candidate" -gt 0 ] && [ "$candidate" != "$initial_progid" ]; then
            bpftool prog show id $candidate >stale_tmp 2>stale_err || true
            if [ -s stale_tmp ]; then
                new_progid=$candidate
                break
            fi
        fi
        sleep 1
    done

    l3afdID=$(pgrep l3afd | head -1)
    if [ -z "$new_progid" ]; then
        timeout 5 grep -E "pMonitorWorker|does not match interface|start failed" /proc/${l3afdID}/fd/1 2>/dev/null | tail -20 || true
        rm -f stale_err stale_tmp
        logerr "stale interface detection FAILED: program on ${iface} was not re-attached after ifindex change (still ProgID ${initial_progid})"
        return
    fi
    # Match the specific ifindex-mismatch log message, not IsLoaded()'s generic one.
    if log_readable "$l3afdID"; then
        if ! log_has "does not match interface ${iface}" "$l3afdID"; then
            rm -f stale_err stale_tmp
            logerr "stale interface detection FAILED: ProgID changed to ${new_progid}, but l3afd never logged the ifindex-mismatch warning for ${iface}"
            return
        fi
        logsuc "stale interface detection SUCCESS: ${iface} re-attached, new ProgID ${new_progid}, stale-attachment warning logged"
    else
        logsuc "stale interface detection SUCCESS: ${iface} re-attached, new ProgID ${new_progid} (l3afd stdout not redirected to a file, skipped log assertion)"
    fi

    # Prove the recovered program actually processes traffic again.
    rl_datapath_verification "ingress" "192.168.20.80"

    curl --max-time 120 -v -X POST http://${IP}:7080/l3af/configs/v1/delete \
        -H "Content-Type: application/json" \
        -d "@${payload_dir}/del_stale_payload.json"
    # restore the original stale0/stale0-peer pair
    ip link delete ${iface} || true
    ip link set dev ${iface}-old down || true
    ip link set dev ${iface}-old name ${iface} || true
    ip addr add 192.168.20.80/24 dev ${iface} || true
    ip link set dev ${iface} up || true
    ip netns exec bpf ip addr add 192.168.20.1/24 dev ${iface}-peer || true
    ip netns exec bpf ip link set ${iface}-peer up || true
    rm -f stale_err stale_tmp
}

stale_root_interface_detection_test() {
    local iface="stale1"
    local payload_dir="/root/l3af-arch/dev_environment/e2e_test"

    touch stale_err stale_tmp

    # Requires bpf-chaining-enabled: true - only then does xdp-root exist and own the link.
    curl --max-time 120 -v -X POST http://${IP}:7080/l3af/configs/v1/add \
        -H "Content-Type: application/json" \
        -d "@${payload_dir}/add_stale_root_payload.json"
    if [ $? -ne 0 ]; then
        rm -f stale_err stale_tmp
        logerr "stale root interface test: curl request to the add API failed"
        return
    fi
    sleep 5

    initial_root_progid=$(curl -sS http://${IP}:8899/bpfs/${iface} | jq '[.[] | select(.Program.name=="xdp-root")][0].ProgID' || true)
    if [ -z "$initial_root_progid" ] || [ "$initial_root_progid" == "null" ]; then
        rm -f stale_err stale_tmp
        logerr "stale root interface test: xdp-root program failed to attach to ${iface}"
        return
    fi
    bpftool prog show id $initial_root_progid >stale_tmp 2>stale_err
    if [ ! -s stale_tmp ]; then
        cat stale_err
        rm -f stale_err stale_tmp
        logerr "stale root interface test: initial root ProgID ${initial_root_progid} is not running"
        return
    fi
    logsuc "stale root interface test: xdp-root attached to ${iface} with ProgID ${initial_root_progid}"

    # Baseline before staleness is induced.
    rl_datapath_verification "ingress" "192.168.21.80"
    cl_datapath_verification "ingress" "192.168.21.80"

    # Same rename trick as stale_interface_detection_test, applied to the root's interface.
    ip addr flush dev ${iface}
    ip link set dev ${iface} down
    ip link set dev ${iface} name ${iface}-old
    ip link set dev ${iface}-old up
    ip netns exec bpf ip addr flush dev ${iface}-peer || true
    ip netns exec bpf ip link set ${iface}-peer down || true

    ip link add ${iface} type veth peer name ${iface}-new-peer
    ip addr add 192.168.21.80/24 dev ${iface}
    ip link set ${iface} up
    ip link set ${iface}-new-peer netns bpf
    ip netns exec bpf ip addr add 192.168.21.1/24 dev ${iface}-new-peer
    ip netns exec bpf ip link set ${iface}-new-peer up

    new_root_progid=""
    for i in {1..100}; do
        candidate=$(curl -sS http://${IP}:8899/bpfs/${iface} | jq '[.[] | select(.Program.name=="xdp-root")][0].ProgID' 2>/dev/null || true)
        # ProgID is transiently 0 while l3afd stops/restarts the program; wait for a real ID.
        if [[ "$candidate" =~ ^[0-9]+$ ]] && [ "$candidate" -gt 0 ] && [ "$candidate" != "$initial_root_progid" ]; then
            bpftool prog show id $candidate >stale_tmp 2>stale_err || true
            if [ -s stale_tmp ]; then
                new_root_progid=$candidate
                break
            fi
        fi
        sleep 1
    done

    l3afdID=$(pgrep l3afd | head -1)
    if [ -z "$new_root_progid" ]; then
        timeout 5 grep -E "pMonitorWorker|does not match interface|reload/relink failed|reloaded and relinked" /proc/${l3afdID}/fd/1 2>/dev/null | tail -20 || true
        rm -f stale_err stale_tmp
        logerr "stale root interface detection FAILED: xdp-root on ${iface} was not reloaded after ifindex change (still ProgID ${initial_root_progid})"
        return
    fi
    if log_readable "$l3afdID"; then
        if ! log_has "does not match interface ${iface}" "$l3afdID"; then
            rm -f stale_err stale_tmp
            logerr "stale root interface detection FAILED: root ProgID changed to ${new_root_progid}, but l3afd never logged the ifindex-mismatch warning for ${iface}"
            return
        fi
        if ! log_has "on iface ${iface} .*reloaded and relinked" "$l3afdID"; then
            rm -f stale_err stale_tmp
            logerr "stale root interface detection FAILED: root ProgID changed, but l3afd never logged the root-reload-and-relink success message for ${iface}"
            return
        fi
    else
        logsuc "stale root interface detection: l3afd stdout not redirected to a file, skipped log assertions for ${iface}"
    fi

    # Confirm both children are still present and running after the root reload.
    child_progid=$(curl -sS http://${IP}:8899/bpfs/${iface} | jq '[.[] | select(.Program.name=="ratelimiting")][0].ProgID' || true)
    if [ -z "$child_progid" ] || [ "$child_progid" == "null" ]; then
        rm -f stale_err stale_tmp
        logerr "stale root interface detection FAILED: ratelimiting child program missing from ${iface} after root reload"
        return
    fi
    bpftool prog show id $child_progid >stale_tmp 2>stale_err
    if [ ! -s stale_tmp ]; then
        cat stale_err
        rm -f stale_err stale_tmp
        logerr "stale root interface detection FAILED: ratelimiting child ProgID ${child_progid} is not running after root reload"
        return
    fi

    cl_child_progid=$(curl -sS http://${IP}:8899/bpfs/${iface} | jq '[.[] | select(.Program.name=="connection-limit")][0].ProgID' || true)
    if [ -z "$cl_child_progid" ] || [ "$cl_child_progid" == "null" ]; then
        rm -f stale_err stale_tmp
        logerr "stale root interface detection FAILED: connection-limit child program missing from ${iface} after root reload"
        return
    fi
    bpftool prog show id $cl_child_progid >stale_tmp 2>stale_err
    if [ ! -s stale_tmp ]; then
        cat stale_err
        rm -f stale_err stale_tmp
        logerr "stale root interface detection FAILED: connection-limit child ProgID ${cl_child_progid} is not running after root reload"
        return
    fi

    logsuc "stale root interface detection SUCCESS: xdp-root on ${iface} reloaded and relinked, new ProgID ${new_root_progid}, children ${child_progid}/${cl_child_progid} still running"

    # Prove traffic tail-calls through to both chained programs again.
    rl_datapath_verification "ingress" "192.168.21.80"
    cl_datapath_verification "ingress" "192.168.21.80"

    curl --max-time 120 -v -X POST http://${IP}:7080/l3af/configs/v1/delete \
        -H "Content-Type: application/json" \
        -d "@${payload_dir}/del_stale_root_payload.json"
    ip link delete ${iface} || true
    ip link set dev ${iface}-old down || true
    ip link set dev ${iface}-old name ${iface} || true
    ip addr add 192.168.21.80/24 dev ${iface} || true
    ip link set dev ${iface} up || true
    ip netns exec bpf ip addr add 192.168.21.1/24 dev ${iface}-peer || true
    ip netns exec bpf ip link set ${iface}-peer up || true
    rm -f stale_err stale_tmp
}

# chain_relink_after_ratelimiting_removal_test: externally deletes xdp-root's
# tail-call entry for ratelimiting, confirms that breaks the datapath, then
# drives l3afd's config-driven relink (delete+re-add) and confirms recovery.
# Not spontaneous self-healing - pMonitorWorker never checks tail-call wiring
# for chained children - this exercises the config-reapply recovery path instead.
chain_relink_after_ratelimiting_removal_test() {
    local iface="stale1"
    local payload_dir="/root/l3af-arch/dev_environment/e2e_test"
    local root_map_pin="/sys/fs/bpf/${iface}/xdp-root/latest/xdp_root_array"

    touch stale_err stale_tmp

    # fresh chain; the previous test already tore its instance down
    curl --max-time 120 -v -X POST http://${IP}:7080/l3af/configs/v1/add \
        -H "Content-Type: application/json" \
        -d "@${payload_dir}/add_stale_root_payload.json"
    if [ $? -ne 0 ]; then
        rm -f stale_err stale_tmp
        logerr "chain relink test: curl request to the add API failed"
        return
    fi
    sleep 5

    root_progid=$(curl -sS http://${IP}:8899/bpfs/${iface} | jq '[.[] | select(.Program.name=="xdp-root")][0].ProgID' || true)
    rl_progid=$(curl -sS http://${IP}:8899/bpfs/${iface} | jq '[.[] | select(.Program.name=="ratelimiting")][0].ProgID' || true)
    cl_progid=$(curl -sS http://${IP}:8899/bpfs/${iface} | jq '[.[] | select(.Program.name=="connection-limit")][0].ProgID' || true)
    if [ -z "$root_progid" ] || [ "$root_progid" == "null" ] || \
       [ -z "$rl_progid" ] || [ "$rl_progid" == "null" ] || \
       [ -z "$cl_progid" ] || [ "$cl_progid" == "null" ]; then
        rm -f stale_err stale_tmp
        logerr "chain relink test: chain failed to attach to ${iface} (root=${root_progid} rl=${rl_progid} cl=${cl_progid})"
        return
    fi
    logsuc "chain relink test: chain attached to ${iface} (root=${root_progid} rl=${rl_progid} cl=${cl_progid})"

    # Baseline before tampering.
    rl_datapath_verification "ingress" "192.168.21.80"
    cl_datapath_verification "ingress" "192.168.21.80"

    # externally sever root's tail-call entry into ratelimiting (program itself untouched)
    if ! bpftool map delete pinned ${root_map_pin} key 0 0 0 0; then
        rm -f stale_err stale_tmp
        logerr "chain relink test: failed to delete key 0 from root's tail-call map ${root_map_pin}"
        return
    fi
    logsuc "chain relink test: externally deleted xdp-root's tail-call entry at ${root_map_pin}"

    # let the metrics exporter catch up with pre-tamper traffic, otherwise the stale
    # baseline makes the flat-count check below report a false increase
    sleep 10

    # confirm the tamper actually broke the datapath (bounded flat-count check, not a retry loop)
    before_break_rl_recv=$(curl -sS $IP:8898/metrics | grep rl_recv_count_map_0_scalar | tail -1 | awk '{print $NF}')
    before_break_rl_recv=${before_break_rl_recv:-0}
    for i in {1..15}; do
        traffic_gen "ingress" "192.168.21.80"
        sleep 1
    done
    after_break_rl_recv=$(curl -sS $IP:8898/metrics | grep rl_recv_count_map_0_scalar | tail -1 | awk '{print $NF}')
    after_break_rl_recv=${after_break_rl_recv:-0}
    if [[ $((after_break_rl_recv - before_break_rl_recv)) -ne 0 ]]; then
        rm -f stale_err stale_tmp
        logerr "chain relink test FAILED: ratelimiting still received traffic (recv count ${before_break_rl_recv} -> ${after_break_rl_recv}) after its tail-call entry was deleted; tamper did not take effect"
        return
    fi
    logsuc "chain relink test: confirmed datapath is broken (ratelimiting recv count flat at ${after_break_rl_recv})"

    # trigger the config-driven relink: delete then re-add ratelimiting
    curl --max-time 120 -v -X POST http://${IP}:7080/l3af/configs/v1/delete \
        -H "Content-Type: application/json" \
        -d "@${payload_dir}/del_stale_rl_payload.json"
    if [ $? -ne 0 ]; then
        rm -f stale_err stale_tmp
        logerr "chain relink test: curl request to delete ratelimiting failed"
        return
    fi
    sleep 2

    curl --max-time 120 -v -X POST http://${IP}:7080/l3af/configs/v1/add \
        -H "Content-Type: application/json" \
        -d "@${payload_dir}/add_stale_rl_payload.json"
    if [ $? -ne 0 ]; then
        rm -f stale_err stale_tmp
        logerr "chain relink test: curl request to re-add ratelimiting failed"
        return
    fi
    sleep 5

    new_rl_progid=$(curl -sS http://${IP}:8899/bpfs/${iface} | jq '[.[] | select(.Program.name=="ratelimiting")][0].ProgID' || true)
    if [ -z "$new_rl_progid" ] || [ "$new_rl_progid" == "null" ]; then
        rm -f stale_err stale_tmp
        logerr "chain relink test FAILED: ratelimiting did not come back on ${iface} after delete+re-add"
        return
    fi
    bpftool prog show id $new_rl_progid >stale_tmp 2>stale_err
    if [ ! -s stale_tmp ]; then
        cat stale_err
        rm -f stale_err stale_tmp
        logerr "chain relink test FAILED: re-added ratelimiting ProgID ${new_rl_progid} is not running"
        return
    fi

    # confirm connection-limit wasn't knocked over by the relink
    still_cl_progid=$(curl -sS http://${IP}:8899/bpfs/${iface} | jq '[.[] | select(.Program.name=="connection-limit")][0].ProgID' || true)
    if [ -z "$still_cl_progid" ] || [ "$still_cl_progid" == "null" ]; then
        rm -f stale_err stale_tmp
        logerr "chain relink test FAILED: connection-limit missing from ${iface} after ratelimiting delete+re-add"
        return
    fi
    bpftool prog show id $still_cl_progid >stale_tmp 2>stale_err
    if [ ! -s stale_tmp ]; then
        cat stale_err
        rm -f stale_err stale_tmp
        logerr "chain relink test FAILED: connection-limit ProgID ${still_cl_progid} is not running after ratelimiting delete+re-add"
        return
    fi

    logsuc "chain relink test SUCCESS: ratelimiting re-added with ProgID ${new_rl_progid}, connection-limit still running with ProgID ${still_cl_progid}"

    # prove traffic flows end-to-end through the re-linked chain
    rl_datapath_verification "ingress" "192.168.21.80"
    cl_datapath_verification "ingress" "192.168.21.80"

    curl --max-time 120 -v -X POST http://${IP}:7080/l3af/configs/v1/delete \
        -H "Content-Type: application/json" \
        -d "@${payload_dir}/del_stale_root_payload.json"
    rm -f stale_err stale_tmp
}

# stale_fail - clean up the stale-test temp files, then fail the suite.
stale_fail() {
    rm -f stale_err stale_tmp
    logerr "$1"
}

# prog_is_live - true if bpftool can show program id $1.
prog_is_live() {
    bpftool prog show id "$1" >stale_tmp 2>stale_err || true
    [ -s stale_tmp ]
}

# tc_prog_id - prints the ProgID of the program named $2 whose next-prog map is
# $3 on interface $1 ("null" if absent). tc-root and ipfix-flow-exporter exist
# once per direction under the same name, so the map name tells them apart.
tc_prog_id() {
    curl -sS http://${IP}:8899/bpfs/$1 | jq --arg n "$2" --arg m "$3" '[.[] | select(.Program.name==$n and .Program.map_name==$m)][0].ProgID' 2>/dev/null || true
}

# stale_tc_root_interface_detection_test: TC counterpart of
# stale_root_interface_detection_test. With chaining enabled, tc-root owns the TC
# attachment in each direction and ipfix-flow-exporter is chained behind it. After
# the interface is replaced under the same name, both tc-root programs must be
# reloaded and relinked, the ipfix children must survive, and IPFIX records must
# flow again in both directions.
stale_tc_root_interface_detection_test() {
    local iface="stale2"
    local host_ip="192.168.22.80"
    local peer_ip="192.168.22.1"
    local payload_dir="/root/l3af-arch/dev_environment/e2e_test"
    local root_ing_map="tc_ingress_root_array"
    local root_egr_map="tc_egress_root_array"
    local ipfix_ing_map="ipfix_ingress_jmp_table"
    local ipfix_egr_map="ipfix_egress_jmp_table"

    touch stale_err stale_tmp

    # Requires bpf-chaining-enabled: true - only then do the tc-root programs exist.
    curl --max-time 120 -v -X POST http://${IP}:7080/l3af/configs/v1/add \
        -H "Content-Type: application/json" \
        -d "@${payload_dir}/add_stale_tc_payload.json"
    if [ $? -ne 0 ]; then
        stale_fail "stale TC root interface test: curl request to the add API failed"
        return
    fi
    sleep 5

    local initial_root_ing initial_root_egr
    initial_root_ing=$(tc_prog_id ${iface} tc-root ${root_ing_map})
    initial_root_egr=$(tc_prog_id ${iface} tc-root ${root_egr_map})
    for id in "$initial_root_ing" "$initial_root_egr"; do
        if [ -z "$id" ] || [ "$id" == "null" ]; then
            stale_fail "stale TC root interface test: tc-root failed to attach to ${iface} (ingress=${initial_root_ing} egress=${initial_root_egr})"
            return
        fi
        if ! prog_is_live "$id"; then
            cat stale_err
            stale_fail "stale TC root interface test: initial tc-root ProgID ${id} is not running"
            return
        fi
    done
    logsuc "stale TC root interface test: tc-root attached to ${iface}, ProgIDs ingress=${initial_root_ing} egress=${initial_root_egr}"

    # Baseline before staleness is induced.
    ipfix_datapath_verification "ingress" "${iface}" "${host_ip}" "${peer_ip}"
    ipfix_datapath_verification "egress" "${iface}" "${host_ip}" "${peer_ip}"

    # Same rename trick as the XDP stale tests: the name stays, the ifindex changes.
    ip addr flush dev ${iface}
    ip link set dev ${iface} down
    ip link set dev ${iface} name ${iface}-old
    ip link set dev ${iface}-old up
    ip netns exec bpf ip addr flush dev ${iface}-peer || true
    ip netns exec bpf ip link set ${iface}-peer down || true

    ip link add ${iface} type veth peer name ${iface}-new-peer
    ip addr add ${host_ip}/24 dev ${iface}
    ip link set ${iface} up
    ip link set ${iface}-new-peer netns bpf
    ip netns exec bpf ip addr add ${peer_ip}/24 dev ${iface}-new-peer
    ip netns exec bpf ip link set ${iface}-new-peer up

    # Wait for BOTH tc-root programs (each direction has its own monitor worker) to
    # be reloaded. ProgID is transiently 0 mid-reload; wait for a real, live, new ID.
    local new_root_ing="" new_root_egr="" candidate
    for i in {1..100}; do
        if [ -z "$new_root_ing" ]; then
            candidate=$(tc_prog_id ${iface} tc-root ${root_ing_map})
            if [[ "$candidate" =~ ^[0-9]+$ ]] && [ "$candidate" -gt 0 ] && [ "$candidate" != "$initial_root_ing" ] && prog_is_live "$candidate"; then
                new_root_ing=$candidate
            fi
        fi
        if [ -z "$new_root_egr" ]; then
            candidate=$(tc_prog_id ${iface} tc-root ${root_egr_map})
            if [[ "$candidate" =~ ^[0-9]+$ ]] && [ "$candidate" -gt 0 ] && [ "$candidate" != "$initial_root_egr" ] && prog_is_live "$candidate"; then
                new_root_egr=$candidate
            fi
        fi
        if [ -n "$new_root_ing" ] && [ -n "$new_root_egr" ]; then
            break
        fi
        sleep 1
    done

    local l3afdID
    l3afdID=$(pgrep l3afd | head -1)
    if [ -z "$new_root_ing" ] || [ -z "$new_root_egr" ]; then
        timeout 5 grep -E "pMonitorWorker|does not match interface|reload/relink failed|reloaded and relinked" /proc/${l3afdID}/fd/1 2>/dev/null | tail -20 || true
        stale_fail "stale TC root interface detection FAILED: tc-root on ${iface} was not reloaded after ifindex change (ingress ${initial_root_ing} -> '${new_root_ing}', egress ${initial_root_egr} -> '${new_root_egr}')"
        return
    fi

    if log_readable "$l3afdID"; then
        if ! log_has "does not match interface ${iface}" "$l3afdID"; then
            stale_fail "stale TC root interface detection FAILED: tc-root ProgIDs changed, but l3afd never logged the ifindex-mismatch warning for ${iface}"
            return
        fi
        for dir in ingress egress; do
            if ! log_has "root BPF program tc-root on iface ${iface} direction ${dir} reloaded and relinked" "$l3afdID"; then
                stale_fail "stale TC root interface detection FAILED: l3afd never logged the tc-root reload-and-relink success message for ${iface} (${dir})"
                return
            fi
        done
    else
        logsuc "stale TC root interface detection: l3afd stdout not redirected to a file, skipped log assertions for ${iface}"
    fi

    # Both chained ipfix children must still be present and running after the root reload.
    local ipfix_ing ipfix_egr
    ipfix_ing=$(tc_prog_id ${iface} ipfix-flow-exporter ${ipfix_ing_map})
    ipfix_egr=$(tc_prog_id ${iface} ipfix-flow-exporter ${ipfix_egr_map})
    for id in "$ipfix_ing" "$ipfix_egr"; do
        if [ -z "$id" ] || [ "$id" == "null" ]; then
            stale_fail "stale TC root interface detection FAILED: ipfix-flow-exporter child missing from ${iface} after root reload (ingress=${ipfix_ing} egress=${ipfix_egr})"
            return
        fi
        if ! prog_is_live "$id"; then
            cat stale_err
            stale_fail "stale TC root interface detection FAILED: ipfix-flow-exporter child ProgID ${id} is not running after root reload"
            return
        fi
    done

    logsuc "stale TC root interface detection SUCCESS: tc-root on ${iface} reloaded and relinked, new ProgIDs ingress=${new_root_ing} egress=${new_root_egr}, ipfix children ${ipfix_ing}/${ipfix_egr} still running"

    # Prove packets tail-call through the reloaded roots to ipfix in both directions.
    ipfix_datapath_verification "ingress" "${iface}" "${host_ip}" "${peer_ip}"
    ipfix_datapath_verification "egress" "${iface}" "${host_ip}" "${peer_ip}"

    curl --max-time 120 -v -X POST http://${IP}:7080/l3af/configs/v1/delete \
        -H "Content-Type: application/json" \
        -d "@${payload_dir}/del_stale_tc_payload.json"
    ip link delete ${iface} || true
    ip link set dev ${iface}-old down || true
    ip link set dev ${iface}-old name ${iface} || true
    ip addr add ${host_ip}/24 dev ${iface} || true
    ip link set dev ${iface} up || true
    ip netns exec bpf ip addr add ${peer_ip}/24 dev ${iface}-peer || true
    ip netns exec bpf ip link set ${iface}-peer up || true
    rm -f stale_err stale_tmp
}

api_runner() {
    api_name=$1
    payload="/root/l3af-arch/dev_environment/e2e_test/$2"
    exp_output=$3
    curl --max-time 120 -v -X POST http://${IP}:7080/l3af/configs/v1/${api_name} -H "Content-Type: application/json" -d "@${payload}"
    if [ $? -ne 0 ]; then
        logerr "curl request to the ${api_name} API falied"
        return
    fi
    validate $exp_output $api_name
    close
}

do_graceful_restart() {
    payload="/root/l3af-arch/dev_environment/e2e_test/restart.json"
    old_pid=$(cat /var/run/l3afd.pid)
    curl --max-time 120 -v -X PUT http://${IP}:7080/l3af/configs/v1/restart -H "Content-Type: application/json" -d "@${payload}"
    if [ $? -ne 0 ]; then
        logerr "curl request to the restart API falied"
        return 
    fi
    sleep 5
    if [ $(cat /var/run/l3afd.pid) -eq $old_pid ]; then
        logerr "curl request to the restart API falied"
        return 
    fi
    logsuc "Restart API is successful"
}
sleep 5
echo "with chaining"
api_runner "add" "add_payload.json" "exp_output_1.json"
sleep 2
do_graceful_restart
sleep 5
api_runner "update" "upd_payload.json" "exp_output_2.json"
sleep 2
api_runner "add" "add_tm_payload.json" "exp_output_3.json"
sleep 2
do_graceful_restart
sleep 5
api_runner "delete" "del_ipfix_payload.json" "exp_output_4.json"
sleep 2
api_runner "delete" "del_payload.json" "exp_output_nil.json"

echo "stale root interface detection"
# requires with-chaining phase: xdp-root only exists then
stale_root_interface_detection_test

echo "chain relink after externally-deleted tail-call entry"
chain_relink_after_ratelimiting_removal_test

echo "stale TC root interface detection"
# requires with-chaining phase: tc-root only exists then
stale_tc_root_interface_detection_test

l3afdID=$(pgrep l3afd)
kill -2 $l3afdID
rm -f /var/l3afd/l3af-config.json
sed -i --follow-symlinks 's/bpf-chaining-enabled: true/bpf-chaining-enabled: false/' $(readlink -f /usr/local/l3afd/latest/l3afd.cfg)

/usr/local/l3afd/latest/l3afd --config /usr/local/l3afd/latest/l3afd.cfg >l3afd.log 2>&1 &
sleep 5

echo "without chaining"
api_runner "add" "add_without_chaining_payload.json" "exp_output_5.json"
sleep 2
do_graceful_restart
sleep 5
api_runner "update" "upd_without_chaining_payload.json" "exp_output_6.json"
sleep 2
api_runner "delete" "del_without_chaining_payload.json" "exp_output_nil.json"
sleep 2
api_runner "add" "add_tm_payload.json" "exp_output_7.json"
sleep 2
api_runner "delete" "del_tm_payload.json" "exp_output_nil.json"

echo "stale interface detection"
# requires no-chaining phase: isAttachedToInterface's ifindex check needs the program's own link
stale_interface_detection_test

l3afdID=$(pgrep l3afd)
kill -2 $l3afdID


# TEST COVERAGE
TESTCOVERAGE_THRESHOLD=50
echo "Quality Gate: checking test coverage is above threshold ..."
echo "Threshold             : $TESTCOVERAGE_THRESHOLD %"

cd /root/l3afd
EXCLUDE_DIRS="docs|mocks|models|config|pidfile|routes|stats|utils"
# race check runs standalone: -race's "atomic" counters can't merge with the "set" mode ones
/usr/local/go/bin/go test -race $(go list ./... | grep -Ev "${EXCLUDE_DIRS}")
/usr/local/go/bin/go test -cover $(go list ./... | grep -Ev "${EXCLUDE_DIRS}") -args -test.gocoverdir="/root/coverdata/unit"
/usr/local/go/bin/go tool covdata merge -i=/root/coverdata/int,/root/coverdata/unit -o /root/coverdata/combined
/usr/local/go/bin/go tool covdata textfmt -i=/root/coverdata/combined -o profile.txt
cov=$(go tool cover -func=profile.txt | grep total | awk '{print $3}' | tr -d %)
rm -rf profile.txt
totalCoverage=$(echo "($cov+0.5)/1" | bc)
echo "Current test coverage : $totalCoverage %"

if [[ $totalCoverage -ge $TESTCOVERAGE_THRESHOLD ]]; then
	logsuc "OK"
else
	logerr "Current test coverage is below threshold. Please add more unit tests or adjust threshold to a lower value."
	logerr "Failed"
	close
	exit 1

fi
logsuc "TEST COMPLETED"
close
