#!/bin/bash

sentinel_sanitize_config="user default on sanitize-payload"

function timestamp() {
    date +"%Y/%m/%d %T"
}
function log() {
    local type="$1"
    local msg="$2"
    echo "$(timestamp) [$type] $msg"
}

function setUpArgs() {

    if [[ "${TLS:-0}" == "ON" ]]; then
        ca_crt=/certs/ca.crt
        client_cert=/certs/client.crt
        client_key=/certs/client.key
        if [[ ! -f "$ca_crt" ]] || [[ ! -f "$client_cert" ]] || [[ ! -f "$client_key" ]]; then
            log "TLs is enabled, but $ca_crt, $client_cert or $client_key file does not exists "
            exit 1
        fi
        tls_args=("--tls --cert ${client_cert} --key ${client_key} --cacert ${ca_crt}")
        # redis-cli 8.12+ checks that the server certificate matches the host it
        # connects to, and other pods are reached by IP, which the certificates don't
        # carry. Skip only that host check when this redis-cli supports it; the CA is
        # still verified. Older redis-cli versions don't check the host at all.
        if redis-cli --help 2>&1 | grep -q -- --no-verify-hostname; then
            tls_args=("${tls_args[0]} --no-verify-hostname")
        fi
    fi
    log "TLS" "${tls_args[@]}"
}

function waitForPong() {
    log "INFO" "Trying to PING $HOSTNAME.$GOVERNING_SERVICE"
    while true; do

        out=$(timeout 3 redis-cli -h "$HOSTNAME.$GOVERNING_SERVICE" -p 26379 ${tls_args[@]} ping)
        if [[ "$out" == "PONG" ]]; then
            break
        fi
        echo -n .
        sleep 1
    done
    log "INFO" "Succefully Get PONG from $HOSTNAME.$GOVERNING_SERVICE"
}

function resetSentinel() {
    log "INFO" "resetting Sentinel $HOSTNAME..."
    waitForPong
    timeout 3 redis-cli -h "$HOSTNAME.$GOVERNING_SERVICE" -p 26379 ${tls_args[@]} SENTINEL RESET "*"
}

function updatePassword() {
    sed -i 's/^requirepass .*/requirepass "'"$REDISCLI_AUTH"'"/' /data/sentinel.conf
    sed -i 's/^masterauth .*/masterauth "'"$REDISCLI_AUTH"'"/' /data/sentinel.conf
}
function deleteExistingHashPass(){
    sed -i "/^$sentinel_sanitize_config #.*$/d" /data/sentinel.conf
}

function setSentinelConf() {
    echo "sentinel announce-ip $HOSTNAME.$GOVERNING_SERVICE" >>/data/sentinel.conf
    if [[ "${REDISCLI_AUTH:-0}" != 0 ]]; then
        echo "requirepass $REDISCLI_AUTH" >>/data/sentinel.conf
        echo "masterauth $REDISCLI_AUTH" >>/data/sentinel.conf
    fi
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

flag=1
not_exists_dns_entry() {
    myip=$(getMyIP "$GOVERNING_SERVICE")
    if [[ -z "$(getent ahosts "$GOVERNING_SERVICE" | grep "^${myip}")" ]]; then
        log "WARNING" "$GOVERNING_SERVICE does not contain the IP of this pod: ${myip}"
        flag=1
    else
        echo "$GOVERNING_SERVICE has my IP: ${myip}"
        flag=0
    fi
}
setUpArgs
while [[ flag -ne 0 ]]; do
    not_exists_dns_entry
    sleep 1
done
args=$@
# if /data/sentinel.conf file not available
if [[ ! -f /data/sentinel.conf ]]; then
    log "DATA" "loading from /data/sentinel.conf"
    cp /scripts/sentinel.conf /data/sentinel.conf
    setSentinelConf
    exec redis-sentinel /data/sentinel.conf $args
else
    log "DATA" "Restarting with new sentinel.conf"
    deleteExistingHashPass
    updatePassword

    exec redis-sentinel /data/sentinel.conf $args &
    pid=$!
    resetSentinel
    wait $pid
fi
