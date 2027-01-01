#!/bin/bash
set -eou pipefail

function timestamp() {
    date +"%Y/%m/%d %T"
}
function log() {
    local type="$1"
    local msg="$2"
    echo "$(timestamp) [$type] $msg"
}

function setUpSentinelArgs() {
    if [[ "${SENTINEL_PASSWORD:-0}" != 0 ]]; then
        log "Sentinel_Args" "Setting up Sentinel auth args"
        sentinel_auth_args=("${sentinel_auth_args[@]} -a ${SENTINEL_PASSWORD} --no-auth-warning")
    fi
    if [[ "${SENTINEL_TLS:-0}" == "ON" ]]; then
        log "Sentinel_Args" "Setting up Sentinel TLS Args"
        ca_crt=/certs/ca.crt
        client_cert=/certs/client.crt
        client_key=/certs/client.key
        if [[ ! -f "$ca_crt" ]] || [[ ! -f "$client_cert" ]] || [[ ! -f "$client_key" ]]; then
            log "TLs is enabled, but $ca_crt, $client_cert or $client_key file does not exists "
            exit 1
        fi
        sentinel_tls_args=("--tls --cert ${client_cert} --key ${client_key} --cacert ${ca_crt}")
        # redis-cli 8.12+ checks that the server certificate matches the host it
        # connects to, and other pods are reached by IP, which the certificates don't
        # carry. Skip only that host check when this redis-cli supports it; the CA is
        # still verified. Older redis-cli versions don't check the host at all.
        if redis-cli --help 2>&1 | grep -q -- --no-verify-hostname; then
            sentinel_tls_args=("${sentinel_tls_args[0]} --no-verify-hostname")
        fi
    fi
    sentinel_args=("${sentinel_auth_args[@]} ${sentinel_tls_args[@]}")
}
function setUpRedisArgs() {
    if [ "${REDISCLI_AUTH:-0}" != 0 ]; then
        if printf '%s' "$REDISCLI_AUTH" | grep -q '^vs://'; then
            secret_path=$(printf '%s\n' "$REDISCLI_AUTH" | sed 's#^vs://##')
            if [ ! -f "$secret_path" ]; then
                log "ARGS" "Auth path '$secret_path' does not exist"
                exit 1
            fi
            # Trim trailing newline to avoid redis-cli auth issues
            secret_value=$(tr -d '\r\n' < "$secret_path")
            if [ -z "$secret_value" ]; then
                log "ARGS" "Auth file '$secret_path' is empty"
                exit 1
            fi
            redis_auth_args=("${redis_auth_args[@]} -a ${secret_value} --no-auth-warning")
            log "ARGS" "Loaded auth from '$secret_path'"
        else
            redis_auth_args=("${redis_auth_args[@]} -a ${REDISCLI_AUTH} --no-auth-warning")
            log "ARGS" "Using inline auth"
        fi
    fi

    if [[ "${TLS:-0}" == "ON" ]]; then
        log "Redis_Args" "Setting Up Redis TLS Args"
        ca_crt=/certs/ca.crt
        client_cert=/certs/client.crt
        client_key=/certs/client.key
        if [[ ! -f "$ca_crt" ]] || [[ ! -f "$client_cert" ]] || [[ ! -f "$client_key" ]]; then
            log "TLs is enabled, but $ca_crt, $client_cert or $client_key file does not exists "
            exit 1
        fi
        redis_tls_args=("--tls --cert ${client_cert} --key ${client_key} --cacert ${ca_crt}")
        # redis-cli 8.12+ checks that the server certificate matches the host it
        # connects to, and other pods are reached by IP, which the certificates don't
        # carry. Skip only that host check when this redis-cli supports it; the CA is
        # still verified. Older redis-cli versions don't check the host at all.
        if redis-cli --help 2>&1 | grep -q -- --no-verify-hostname; then
            redis_tls_args=("${redis_tls_args[0]} --no-verify-hostname")
        fi
    fi
    redis_args=("${redis_auth_args[@]} ${redis_tls_args[@]}")
}

function setUpInitialThings() {
    setUpSentinelArgs
    setUpRedisArgs
    down=5000
    timeout=5000

    sentinel_file_name="sentinel_replicas.txt"
    cd /scripts && ./redis-node-finder run --mode="sentinel" --sentinel-file="$sentinel_file_name"
    sentinel_replica_count=$(cat "/tmp/$sentinel_file_name")

    log "Sentinel" "Sentinel Replica Count : $sentinel_replica_count"
    sentinel_quorum_val=$(((sentinel_replica_count + 1) / 2))
    cp /usr/local/etc/redis/default.conf /data/default.conf

    echo "replica-announce-ip $HOSTNAME.$DATABASE_GOVERNING_SERVICE" >>/data/default.conf
}

function waitForSentinelToBeReady() {
    log "INFO" "Wait for $1.$2 sentinel to be ready!"
    while true; do
        timeout 3 redis-cli -h "$1.$2" -p 26379 ${sentinel_args[@]} ping &>/dev/null && break
        sleep 1
    done
}

function waitForRedisToBeReady() {
    log "INFO" "Wait for $1 redis to be ready"
    while true; do
        timeout 3 redis-cli -h "$1" -p 6379 ${redis_args[@]} ping &>/dev/null && break
        sleep 2
    done
}

function resetSentinel() {
    waitForSentinelToBeReady "$1" "$SENTINEL_GOVERNING_SERVICE"
    log "INFO" "Resetting Sentinel $1.$SENTINEL_GOVERNING_SERVICE"
    redis-cli -h "$1".$SENTINEL_GOVERNING_SERVICE -p 26379 ${sentinel_args[@]} sentinel reset "$REDIS_CLUSTER_REGISTERED_NAME" &>/dev/null
}

function removeClusterFromSpecificSentinel() {
    waitForSentinelToBeReady "$1" "$SENTINEL_GOVERNING_SERVICE"
    RESP=$(timeout 3 redis-cli -h "$1".$SENTINEL_GOVERNING_SERVICE -p 26379 ${sentinel_args[@]} SENTINEL REMOVE "$REDIS_CLUSTER_REGISTERED_NAME")

    log "SENTINEL" "Remove Master from $SENTINEL_NAME-$i : $RESP"
}
function removeMasterGroupFromAllSentinel() {
    for ((i = 0; i < $sentinel_replica_count; i++)); do
        removeClusterFromSpecificSentinel "$SENTINEL_NAME-$i"
    done
}

function findSDownStateForAllReplicasInfo() {
    local found=0
    local name=0
    s_down="false"
    for line in $REPLICAS_INFO_FROM_SENTINEL; do
        if [[ "$line" == "name" ]]; then
            name=1
            continue
        fi

        if [[ "$name" == "1" ]]; then
            if [ "$line" == "$1:6379" ]; then
                name=2
            else
                name=0
            fi
            continue
        fi

        if [ "$name" == "2" ]; then
            if [[ "$line" == "flags" ]]; then
                found=1
                continue
            fi

            if [[ "$found" == "1" ]]; then
                state=$line
                if [[ "$state" =~ .*"s_down".* || "$state" =~ .*"o_down".* || "$state" =~ .*"disconnected".* ]]; then
                    s_down="true"
                else
                    s_down="false"
                fi
                break
            fi
        fi
    done
}

function waitToSyncSentinelConfig() {
    log "INFO" "Checking if all sentinel's configuration are up-to-date..."
    for ((j = 0; j < $sentinel_replica_count; j++)); do
        REPLICAS_INFO_FROM_SENTINEL=$(redis-cli -h "$SENTINEL_NAME-$j".$SENTINEL_GOVERNING_SERVICE -p 26379 ${sentinel_args[@]} sentinel replicas "$REDIS_CLUSTER_REGISTERED_NAME" 2>/dev/null)
        if [[ "${#REPLICAS_INFO_FROM_SENTINEL}" == "0" ]]; then
            # if there is no replica is available yet , then again check the same sentinel, that's why j--
            log "INFO" "No replica available yet"
            resetSentinel "$SENTINEL_NAME-$j"
        else
            findSDownStateForAllReplicasInfo "$HOSTNAME.$DATABASE_GOVERNING_SERVICE" "$REPLICAS_INFO_FROM_SENTINEL"
            if [ "$s_down" == "true" ]; then
                resetSentinel "$SENTINEL_NAME-$j"
            fi
        fi
        sleep 1
    done
    log "INFO" "All sentinel's configuration are up-to-date!!"

}

function addConfigurationWithSpecificSentinel() {
    waitForSentinelToBeReady "$1" "$SENTINEL_GOVERNING_SERVICE"
    log "SENTINEL" "Setting up Configuration for $1"
    RESP=$(timeout 3 redis-cli -h "$1".$SENTINEL_GOVERNING_SERVICE -p 26379 ${sentinel_args[@]} SENTINEL MONITOR $REDIS_CLUSTER_REGISTERED_NAME "$2" 6379 $sentinel_quorum_val 2>/dev/null)
    log "CONF" "Monitor Master: $RESP"
    if [[ "${REDISCLI_AUTH:-0}" != 0 ]]; then
        timeout 3 redis-cli -h "$1".$SENTINEL_GOVERNING_SERVICE -p 26379 ${sentinel_args[@]} SENTINEL SET $REDIS_CLUSTER_REGISTERED_NAME auth-pass "$REDISCLI_AUTH" &>/dev/null
    fi
    timeout 3 redis-cli -h "$1".$SENTINEL_GOVERNING_SERVICE -p 26379 ${sentinel_args[@]} sentinel set $REDIS_CLUSTER_REGISTERED_NAME failover-timeout $timeout &>/dev/null
    timeout 3 redis-cli -h "$1".$SENTINEL_GOVERNING_SERVICE -p 26379 ${sentinel_args[@]} sentinel set $REDIS_CLUSTER_REGISTERED_NAME down-after-milliseconds $down &>/dev/null
}

# Here we get the sentinels and tell each sentinel which master to monitor which is currently created redis
# We also set some configuration here like auth pass (if any) , failover timeout and down-after-milisecond
# This function is called only for master and only when the redis object is first initiating
function addConfigurationWithAllSentinel() {
    REDIS_MASTER_DNS=$1
    for ((i = 0; i < $sentinel_replica_count; i++)); do
        addConfigurationWithSpecificSentinel "$SENTINEL_NAME-$i" $REDIS_MASTER_DNS
    done
}

function getMasterHost() {
    log "INFO" "Trying to get master host"
    sentinel_info_command=$(timeout 3 redis-cli -h $SENTINEL_GOVERNING_SERVICE -p 26379 ${sentinel_args[@]} SENTINEL get-master-addr-by-name $REDIS_CLUSTER_REGISTERED_NAME 2>/dev/null)
    REDIS_SENTINEL_INFO=()
    for line in $sentinel_info_command; do
        REDIS_SENTINEL_INFO+=("$line")
    done

    if [[ "${#REDIS_SENTINEL_INFO[@]}" == "2" ]]; then
        REDIS_MASTER_DNS=${REDIS_SENTINEL_INFO[0]}
        REDIS_MASTER_PORT_NUMBER=${REDIS_SENTINEL_INFO[1]}
    fi
}

#Check if all sentinel is ready or not
#If not ready then make sure 0th redis instance as master & other redis instance as replica of 0th pod
function isReadyAllSentinel() {
    log "INFO" "Check if all sentinels are ready"
    #if the number of pong == replica of sentinel , that means all sentinel is ready.
    for ((i = 0; i < $sentinel_replica_count; i++)); do
        waitForSentinelToBeReady "$SENTINEL_NAME-$i" "$SENTINEL_GOVERNING_SERVICE"
    done
}

function getState() {
    local found=0
    for line in $INFO_FROM_SENTINEL; do
        if [[ "$line" == "flags" ]]; then
            found=1
            continue
        fi

        if [[ "$found" == "1" ]]; then
            state=$line
            if [[ "$state" =~ .*"s_down".* || "$state" =~ .*"o_down".* || "$state" =~ .*"disconnected".* ]]; then
                s_down="true"
            else
                s_down="false"
            fi
            break
        fi
    done
}

# this will find the master state from a specific sentinel
function findMasterState() {
    while true; do
        INFO_FROM_SENTINEL=$(redis-cli -h "$1".$SENTINEL_GOVERNING_SERVICE -p 26379 ${sentinel_args[@]} sentinel master $REDIS_CLUSTER_REGISTERED_NAME 2>/dev/null) && break
    done
    getState "$INFO_FROM_SENTINEL"
}

# masterDownInAnySentinel returns 0 when any sentinel flags the registered master as
# s_down, o_down or disconnected.
function masterDownInAnySentinel() {
    for ((i = 0; i < $sentinel_replica_count; i++)); do
        findMasterState "$SENTINEL_NAME-$i"
        if [[ "$s_down" == "true" ]]; then
            return 0
        fi
    done
    return 1
}

# healthyReplicaInSentinel returns 0 when a sentinel lists a replica of the registered
# master that it does not flag as s_down, o_down or disconnected: a replica it can promote.
function healthyReplicaInSentinel() {
    local replicas line found=0
    replicas=$(timeout 3 redis-cli -h "$SENTINEL_GOVERNING_SERVICE" -p 26379 ${sentinel_args[@]} sentinel replicas "$REDIS_CLUSTER_REGISTERED_NAME" 2>/dev/null)
    for line in $replicas; do
        if [[ "$line" == "flags" ]]; then
            found=1
            continue
        fi
        if [[ "$found" == "1" ]]; then
            found=0
            if [[ ! "$line" =~ s_down|o_down|disconnected ]]; then
                return 0
            fi
        fi
    done
    return 1
}

# waitForFailoverAwayFrom waits up to FAILOVER_WAIT_SECONDS (default 60) for the
# sentinels to name a master other than $1, re-reading the master address each time.
function waitForFailoverAwayFrom() {
    local waited=0 limit=${FAILOVER_WAIT_SECONDS:-60}
    while [ $waited -lt $limit ]; do
        getMasterHost
        if [ "${REDIS_MASTER_DNS:-0}" != "$1" ]; then
            log "INFO" "Sentinel failed over to ${REDIS_MASTER_DNS}, starting as its replica"
            return 0
        fi
        sleep 2
        waited=$((waited + 2))
    done
    log "WARNING" "Sentinel did not fail over within ${limit}s, starting as master"
    return 1
}

function CheckIfMasterIsNotInSDownState() {
    while true; do
        for ((i = 0; i < $sentinel_replica_count; i++)); do
            findMasterState "$SENTINEL_NAME-$i"
            if [[ "$s_down" == "true" ]]; then
                break
            fi
        done
        if [[ "$s_down" == "false" ]]; then
            break
        fi
    done

}

# getMyIP prints the address the governing Service $1 lists for this pod. A KubeSlice
# (*.slice.local) Service lists the slice IP, which KubeSlice sets in the
# kubeslice.io/nsmIP pod label once the pod joins the slice and the operator exposes
# as the file $SLICE_POD_IP_FILE. Any other Service lists the pod IP. Only a
# distributed Cluster mode Redis uses a slice governing Service; the pods of a
# distributed Sentinel mode Redis and its sentinels use the DC local one.
getMyIP() {
    if [[ "${1:-}" == *.slice.local ]]; then
        local ip=""
        while [[ -z "$ip" ]]; do
            ip=$(cat "${SLICE_POD_IP_FILE:-/etc/podip/podip}" 2>/dev/null || true)
            [[ -z "$ip" ]] && sleep 1
        done
        echo "$ip"
        return
    fi
    hostname -i
}

# A distributed Redis runs one Redis per data center (DC); only the active DC's
# sentinels elect a master. A pod of a standby DC replicates across data centers
# instead: the DC leader (ordinal 0) from the active master, every other pod from the
# leader. The sentinels of a standby DC are parked (they monitor nothing), so a pod of
# a standby DC never talks to them. The operator ships the DC state ConfigMap, mounted
# at $DC_STATE_DIR; a pod waits for it rather than guess (fail closed).
function dcStateValue() {
    cat "${DC_STATE_DIR:-/var/run/kubedb/dc-state}/$1" 2>/dev/null || true
}

function waitForDCState() {
    while [[ -z "$(dcStateValue activeDC)" ]]; do
        log "DC" "Waiting for the DC state in ${DC_STATE_DIR:-/var/run/kubedb/dc-state}"
        sleep 2
    done
}

function isStandbyDataCenter() {
    [[ -n "${DC_NAME:-}" ]] || return 1
    waitForDCState
    [[ "$(dcStateValue activeDC)" != "$DC_NAME" ]]
}

# configureStandbyDataCenterReplica appends the replication settings of a standby DC
# pod to /data/default.conf.
function configureStandbyDataCenterReplica() {
    local master_host master_port
    if [[ "$HOSTNAME" == "$DATABASE_NAME-0" ]]; then
        master_host=$(dcStateValue primaryHost)
        master_port=$(dcStateValue primaryPort)
        log "DC" "Standby data center $DC_NAME: replicating from the active data center at $master_host"
        # The active DC's sentinels see this pod in the master's replica list; they must
        # never promote a pod of another data center.
        echo "replica-priority 0" >>/data/default.conf
    else
        master_host="$DATABASE_NAME-0.$DATABASE_GOVERNING_SERVICE"
        master_port=6379
        log "DC" "Standby data center $DC_NAME: replicating from the data center leader $master_host"
    fi
    echo "replicaof $master_host ${master_port:-6379}" >>/data/default.conf
}

flag=1
# Gets all the IP address behind Redis Governing Service and check if my ip is there
# So basically we are waiting until current node is discovered by governing service
not_exists_dns_entry() {
    # Gets IP of host pod
    myip=$(getMyIP "$DATABASE_GOVERNING_SERVICE")

    log "INFO" "Check if $DATABASE_GOVERNING_SERVICE contains the IP of this pod: ${myip}"
    if [[ -z "$(getent ahosts "$DATABASE_GOVERNING_SERVICE" | grep "^${myip}")" ]]; then
        flag=1
    else
        log "INFO" "$DATABASE_GOVERNING_SERVICE has my IP: ${myip}"
        flag=0
    fi
}

loadInitData() {
    if [ -d "/init" ]; then
        if [[ "${#REDIS_SENTINEL_INFO[@]}" = "0" ]]; then
            log "INIT" "Init Directory Exists"
            cd /init || true
            for file in /init/*
            do
                case "$file" in
                        *.sh)
                            log "INIT" "Running user provided initialization shell script $file"
                            sh "$file"
                            ;;
                        *.lua)
                            log "INIT" "Running user provided initialization lua script $file"
                            redis-cli ${redis_args[@]} --eval "$file"
                            ;;
                    esac
            done
        fi

    fi
}

setUpInitialThings

while [[ flag -ne 0 ]]; do
    not_exists_dns_entry
    sleep 1
done

if isStandbyDataCenter; then
    configureStandbyDataCenterReplica
    args=$@
    if printf '%s' "$REDISCLI_AUTH" | grep -q '^vs://'; then
      args=("${args[@]:2}")
    fi
    exec redis-server /data/default.conf $args
fi

## as default down after ms is 5s, so we need give a sleep at new node, at-least 5s or greater time
sleep 5
isReadyAllSentinel
getMasterHost
# The sentinels still name this pod as master, but it was down long enough for them to
# flag it, and a healthy replica exists: they are failing over (or will) to that replica.
# Starting as master now and re-registering it (see below) would abort that failover and
# leave the promoted replica as a second master. Wait for the failover instead.
self_dns="$HOSTNAME.$DATABASE_GOVERNING_SERVICE"
if [[ "${#REDIS_SENTINEL_INFO[@]}" == "2" && "${REDIS_MASTER_DNS:-0}" == "$self_dns" ]] && masterDownInAnySentinel && healthyReplicaInSentinel; then
    log "INFO" "Sentinel marks this master down and has a healthy replica: waiting for its failover"
    waitForFailoverAwayFrom "$self_dns"
fi
args=$@
if printf '%s' "$REDISCLI_AUTH" | grep -q '^vs://'; then
  args=("${args[@]:2}")
fi
if [[ "${#REDIS_SENTINEL_INFO[@]}" == "0" ]]; then
    log "INFO" "Initializing Redis server for the first time..."
    self="$HOSTNAME.$DATABASE_GOVERNING_SERVICE"
    if [[ $HOSTNAME == "$DATABASE_NAME-0" ]]; then
        exec redis-server /data/default.conf $args &
        pid=$!
        waitForRedisToBeReady $self
        addConfigurationWithAllSentinel "$DATABASE_NAME-0.$DATABASE_GOVERNING_SERVICE"
    else
        while true; do
            # This is a replica node so we master should be configured by now
            # So, the sentinels should knows about master or we wait until sentinel knows about master node
            getMasterHost
            if [ "${REDIS_MASTER_PORT_NUMBER:-0}" == "6379" ]; then
                break
            fi
            sleep 2
        done
        # Wait for master node to be ready
        waitForRedisToBeReady $REDIS_MASTER_DNS
        echo "replicaof $REDIS_MASTER_DNS $REDIS_MASTER_PORT_NUMBER" >>/data/default.conf
        exec redis-server /data/default.conf $args &
        pid=$!
    fi
else
    log "INFO" "Got master info from sentinel"
    self="$HOSTNAME.$DATABASE_GOVERNING_SERVICE"
    if [ "$self" != "${REDIS_MASTER_DNS:-0}" ]; then
        log "INFO" "Checking if $REDIS_MASTER_DNS ready as primary!"
        waitForRedisToBeReady $REDIS_MASTER_DNS
        echo "replicaof $REDIS_MASTER_DNS $REDIS_MASTER_PORT_NUMBER" >>/data/default.conf
    fi
    exec redis-server /data/default.conf $args &
    pid=$!
    waitForRedisToBeReady $self
    if [ "${REDIS_MASTER_DNS:-0}" == "$self" ]; then
        for ((i = 0; i < $sentinel_replica_count; i++)); do
            findMasterState "$SENTINEL_NAME-$i"
            if [ "$s_down" == "true" ]; then
                log "WARNING" "Need to remove the cluster and add again as master is in s_down state"
                removeClusterFromSpecificSentinel "$SENTINEL_NAME-$i"
                addConfigurationWithSpecificSentinel "$SENTINEL_NAME-$i" "$REDIS_MASTER_DNS"
            fi
        done
    fi
fi
CheckIfMasterIsNotInSDownState
waitToSyncSentinelConfig

self="$HOSTNAME.$DATABASE_GOVERNING_SERVICE"
waitForRedisToBeReady $self

loadInitData
wait $pid
