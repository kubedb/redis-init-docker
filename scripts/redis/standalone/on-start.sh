#!/bin/sh

script_name=${0##*/}
timestamp() {
    date +"%Y/%m/%d %T"
}
log() (
    type="$1"
    msg="$2"
    echo "$(timestamp) [$script_name] [$type] $msg" | tee -a /tmp/log.txt
)
#Checks if auth password and tls certificate files exist on the node
#if yes, add them on the argument string
setUpRedisArgs() {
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
            auth_args="-a ${secret_value} --no-auth-warning"
            log "ARGS" "Loaded auth from '$secret_path'"
        else
            auth_args="-a ${REDISCLI_AUTH} --no-auth-warning"
            log "ARGS" "Using inline auth"
        fi
    fi

    if [ "${TLS:-0}" = "ON" ]; then
        log "ARGS" "Setting up TLS arguments"
        ca_crt=/certs/ca.crt
        client_cert=/certs/client.crt
        client_key=/certs/client.key

        if [ ! -f "$ca_crt" ] || [ ! -f "$client_cert" ] || [ ! -f "$client_key" ]; then
            log "TLS is on , but $ca_crt or $client_cert or $client_key file does not exist"
            exit 1
        fi

        tls_args="--tls --cert $client_cert --key $client_key --cacert $ca_crt"
        # redis-cli 8.12+ checks that the server certificate matches the host it
        # connects to, and other pods are reached by IP, which the certificates don't
        # carry. Skip only that host check when this redis-cli supports it; the CA is
        # still verified. Older redis-cli versions don't check the host at all.
        if redis-cli --help 2>&1 | grep -q -- --no-verify-hostname; then
            tls_args="$tls_args --no-verify-hostname"
        fi
    fi
    redis_args="$auth_args $tls_args"
}

checkIfRedisServerIsReady() {
    host="$1"
    is_current_redis_server_running=false

    RESP=$(redis-cli -h "$host" -p 6379 $redis_args ping 2>/dev/null)
    if [ "$RESP" = "PONG" ]; then
        is_current_redis_server_running=true
    fi
}

waitForAllRedisServersToBeReady() (
    log "INFO" "Wait for $1s for redis server to be ready"
    maxTimeout=$1
    # shellcheck disable=SC2039
    self_dns_name="$HOSTNAME.$DATABASE_GOVERNING_SERVICE"

    endTime=$(($(date +%s) + maxTimeout))
    while [ "$(date +%s)" -lt $endTime ]; do
        checkIfRedisServerIsReady "$self_dns_name"
        if [ "$is_current_redis_server_running" = true ]; then
            #log "INFO" "$domain_name is up"
            break
        fi
        sleep 1
    done

)

loadInitData() {
    init_script_ran=$(cat "/data/ran-init.txt")
    if [ -d "/init" ] && [ -z "$init_script_ran" ]; then
        log "INIT" "Init Directory Exists"
        echo "true" >"/data/ran-init.txt"
        waitForAllRedisServersToBeReady 120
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
                       redis-cli $redis_args --eval "$file"
                       ;;
               esac
        done
    fi
}

runRedisServerInBackground() {

    log "REDIS" "Started Redis Server In Background"
    cp /usr/local/etc/redis/default.conf /data/default.conf
    if [ "$standby_dc" = "true" ]; then
        configureStandbyDataCenterReplica
    fi
    exec redis-server /data/default.conf $args &
    redis_server_pid=$!
}

runRedis(){

    setUpRedisArgs
    runRedisServerInBackground
    # A standby data center gets its data from the active one; it is read only.
    if [ "$standby_dc" != "true" ]; then
        loadInitData
    fi

    log "REDIS" "Bringing back redis server in foreground. Adios"
    wait $redis_server_pid
}

# A distributed Redis runs one Redis per data center (DC). The pod of a standby DC
# replicates from the active master instead of serving writes. The operator ships the
# DC state ConfigMap, mounted at $DC_STATE_DIR; a pod waits for it rather than guess
# (fail closed). This script runs under /bin/sh, so it sticks to POSIX shell.
dcStateValue() {
    cat "${DC_STATE_DIR:-/var/run/kubedb/dc-state}/$1" 2>/dev/null || true
}

waitForDCState() {
    while [ -z "$(dcStateValue activeDC)" ]; do
        log "DC" "Waiting for the DC state in ${DC_STATE_DIR:-/var/run/kubedb/dc-state}"
        sleep 2
    done
}

isStandbyDataCenter() {
    [ -n "${DC_NAME:-}" ] || return 1
    waitForDCState
    [ "$(dcStateValue activeDC)" != "$DC_NAME" ]
}

# configureStandbyDataCenterReplica appends the replication settings of the standby
# DC pod to /data/default.conf.
configureStandbyDataCenterReplica() {
    dc_master_host=$(dcStateValue primaryHost)
    dc_master_port=$(dcStateValue primaryPort)
    log "DC" "Standby data center $DC_NAME: replicating from the active data center at $dc_master_host"
    echo "replica-priority 0" >>/data/default.conf
    echo "replicaof $dc_master_host ${dc_master_port:-6379}" >>/data/default.conf
}

# A distributed standalone Redis runs one pod per data center; the pod of a standby
# data center replicates from the active one.
standby_dc=false
if isStandbyDataCenter; then
    standby_dc=true
fi

args=$*
if printf '%s' "$REDISCLI_AUTH" | grep -q '^vs://'; then
  args="${args#* }"
  args="${args#* }"
fi
runRedis
