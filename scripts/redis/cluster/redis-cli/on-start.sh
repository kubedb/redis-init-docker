#!/bin/sh

timestamp() {
    date +"%Y/%m/%d %T"
}
log() (
    type="$1"
    msg="$2"
    echo "$(timestamp) [$script_name] [$type] $msg" | tee -a /tmp/log.txt
)
. /scripts/branch-prep.sh

# A distributed Redis in Cluster mode is ONE Redis Cluster across the data centers (DCs):
# the active DC holds the master of every shard (and its local replicas), and every
# standby DC holds replicas of every shard. The active DC's pods create the cluster as a
# single cluster Redis does. A standby DC's pod starts empty, with
# cluster-replica-no-failover so it never takes a shard over on its own, and waits: the
# operator joins it to its shard's master (CLUSTER MEET, then CLUSTER REPLICATE). The
# operator ships the DC state ConfigMap, mounted at $DC_STATE_DIR; a pod waits for it
# rather than guess (fail closed). This script runs under /bin/sh: POSIX shell only.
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

splitRedisAddress() {
    node_identity=$1
    IFS=' '
    cur_address=$POD_IP
    cur_port="6379"
    cur_busport="16379"

    set -- $node_identity
    cur_podname=$1
    cur_address=$2
    cur_port=$3
    cur_busport=$4
    if [ "$endpoint_type" = "$default_endpoint_type" ]
    then
        cur_ip="$2"
    else
        cur_ip="$5"
    fi
}

setLineSeparator() {
    sh_target=$(ls -la /bin/sh 2>/dev/null)
    if contains "$sh_target" "bash"; then
        IFS=$'\n'
    elif contains "$sh_target" "dash"; then
        IFS=$(echo "\n\b")
    fi
}

getRedisAddress() {
    pod_name="$1"
    setLineSeparator
    for rd_node in $redis_nodes; do
        splitRedisAddress "$rd_node"
        if [ "$cur_podname" = "$pod_name" ]; then
            break
        fi
    done
    if [ "$cur_podname" != "$pod_name" ]; then
        unset cur_podname
        unset cur_address
        unset cur_port
        unset cur_busport
        unset cur_ip
    fi
}

loadOldNodesConfIfExist() {
    unset old_nodes_conf
    if [ -e /data/nodes.conf ]; then
        log "CLUSTER" "Old nodes.conf found. loading"
        old_nodes_conf=$(cat /data/nodes.conf)
        log "Old nodes .conf" "$old_nodes_conf"
        old_master_cnt=$(echo "$old_nodes_conf" | tr " " "\n" | grep -c "master")
        log "Old nodes.conf" "Master Count : $old_master_cnt"
        if [ "$old_master_cnt" -lt 3 ]; then
            log "CLUSTER" "Discarding OLD Cluster Info. Not sufficient info to recover"
            unset old_nodes_conf
        fi
    else
        log "CLUSTER" "Old nodes.conf NOT found"
    fi
}
# Finds master count, replica count and dns of pods
# redis-node-finder binary gets updated master and replica count and write the data in /tmp directory
# We read those data from /tmp directory and use them
getDataFromRedisNodeFinder() {
    master_file_name="master-count.txt"
    slave_file_name="slave-count.txt"
    redis_endpoints="db-endpoints.txt"
    initial_master_nodes_file_name="initial-master-nodes.txt"
    endpoint_type_file_name="endpoint-type.txt"
    cd /scripts && ./redis-node-finder run --mode="cluster" --master-file="$master_file_name" --slave-file="$slave_file_name" --nodes-file="$redis_endpoints" --initial-master-file="$initial_master_nodes_file_name" --endpoint-type-file="$endpoint_type_file_name"
    MASTER=$(cat "/tmp/$master_file_name")
    REPLICAS=$(cat "/tmp/$slave_file_name")
    redis_nodes=$(cat "/tmp/$redis_endpoints")
    initial_master_nodes=$(cat "/tmp/$initial_master_nodes_file_name")
    endpoint_type=$(cat "/tmp/$endpoint_type_file_name")
    log "REDIS" "${redis_nodes}"
    log "REDIS" "Master : $MASTER , Slave : $REPLICAS"
}
setupInitialThings() {
    script_name=${0##*/}

    readonly node_flag_master="master"
    readonly node_flag_slave="slave"
    readonly node_flag_myself="myself"
    readonly default_endpoint_type="ip"

    loadOldNodesConfIfExist
    getDataFromRedisNodeFinder

    getRedisAddress $HOSTNAME
    readonly redis_node_info=$rd_node
    readonly redis_address=$cur_address
    readonly redis_database_port=$cur_port
    readonly redis_busport=$cur_busport

    setUpRedisArgs
}

checkIfRedisServerIsReady() {
    node_info="$1"
    splitRedisAddress "$node_info"
    is_current_redis_server_running=false

    RESP=$(redis-cli -h "$cur_address" -p "$cur_port" $redis_args ping 2>/dev/null)
    if [ "$RESP" = "PONG" ]; then
        is_current_redis_server_running=true
        return
    fi
    RESP=$(redis-cli -h "$cur_address" -p "$cur_port" $auth_args ping 2>/dev/null)
    if [ "$RESP" = "PONG" ]; then
        is_current_redis_server_running=true
        return
    fi

}
# Updating nodes_conf var which contains cluster nodes. the argument is exec node, executing which we get cluster nodes
update_nodes_conf() {
    redis_info="$1"
    checkIfRedisServerIsReady "$redis_info"
    unset nodes_conf
    if [ "$is_current_redis_server_running" = true ]; then
        splitRedisAddress "$redis_info"
        nodes_conf=$(redis-cli -h "$cur_address" -p "$cur_port" $redis_args cluster nodes)
    fi
}
# Wait for current redis servers discovered by node-finder to be up and ready to accept connections and form cluster
# We will try to ping each node for maxTimeout time and then try next one
areAllRedisServersReady() {
    log "INFO" "Check $1s for each redis server to be ready"
    getDataFromRedisNodeFinder
    maxTimeout=$1
    setLineSeparator
    is_all_redis_server_running=true
    for rd_node in $redis_nodes; do
        endTime=$(($(date +%s) + maxTimeout))
        while [ "$(date +%s)" -lt $endTime ]; do
            checkIfRedisServerIsReady "$rd_node"
            if [ "$is_current_redis_server_running" = true ]; then
                break
            fi
            sleep 1
        done
        if [ "$is_all_redis_server_running" = true ] && [ "$is_current_redis_server_running" = false ]; then
            is_all_redis_server_running=false
            return
        fi
    done
}
# contains(string, substring)
#
# Returns 0 if the specified string contains the specified substring,
# otherwise returns 1.
contains() {
    string="$1"
    substring="$2"
    if test "${string#*$substring}" != "$string"; then
        return 0 # $substring is in $string
    else
        return 1 # $substring is not in $string
    fi
}
# checkCurrentNodesStatus() function takes a domain name and node_flag as parameter
# and checks if that flag exist on the node
checkCurrentNodesStatus() {
    current_host="$1"
    node_flag="$2"
    update_nodes_conf "$current_host"
    unset current_nodes_checked_status
    temp_file=$(mktemp)
    printf '%s\n' "$nodes_conf" >"$temp_file"
    if [ -e "$temp_file" ]; then
        current_nodes_checked_status=false
        while IFS= read -r line; do
            if contains "$line" "$node_flag" && contains "$line" "$node_flag_myself"; then
                current_nodes_checked_status=true
            fi
        done <"$temp_file"
    fi
    rm "$temp_file"
}

countFlagInNodesConf() {
    host="$1"
    flag="$2"
    update_nodes_conf "$host"
    unset given_flag_count
    if [ -n "$nodes_conf" ]; then
        given_flag_count=$(echo "$nodes_conf" | tr " " "\n" | grep -c "$flag")
    fi
}
countMasterInNodeConf() {
    countFlagInNodesConf "$1" "$node_flag_master"
    unset cluster_master_cnt
    if [ -n "$given_flag_count" ]; then
        cluster_master_cnt=$given_flag_count
    fi
}
# isNodeInTheCluster function takes a dns name as argument and check it's nodes conf
# If more than master exist in cluster nodes commands that means the node is in the cluster
isNodeInTheCluster() {
    host="$1"
    unset is_current_node_in_cluster
    checkIfRedisServerIsReady "$host"

    if [ "$is_current_redis_server_running" = true ]; then
        countMasterInNodeConf "$host"
        if [ -n "$cluster_master_cnt" ]; then
            if [ "$cluster_master_cnt" -gt 1 ]; then
                is_current_node_in_cluster=true
            else
                is_current_node_in_cluster=false
            fi
        fi
    fi
}

# checkIfRedisClusterExist function loops through the dns names and checks if any node knows
# anything about cluster. If no node knows then cluster does not exist
checkIfRedisClusterExist() {
    unset does_redis_cluster_exist
    setLineSeparator
    for rd_info in $redis_nodes; do
        isNodeInTheCluster "$rd_info"

        if [ -n "$is_current_node_in_cluster" ]; then
            if [ "$is_current_node_in_cluster" = true ]; then
                log "CLUSTER" "Redis Cluster Exist"
                does_redis_cluster_exist=true
                break
            else
                self_address="$redis_address:$redis_database_port@$redis_busport"
                if [ "$self_address" != "$rd_info" ]; then
                    does_redis_cluster_exist=false
                fi
            fi
        fi
    done
}

#----------------------------------------------------------------"Common functions" end --------------------------------------------------------------#

#----------------------------------------------- "Initial create cluster from master node codes" -- start -----------------------------------------------------#

# A pod from each shard will be master.
# So We take ONE pod which is not slave from each shard and store it's IP:PORT in the master_nodes_ip_port array
# Initially all the 0th pod will be master, so we can iterate over them in redis_nodes array by (REPLICA+1)*i indexes where i = 0,1,2,..
findIpPortOfInitialMasterPods() {
    master_nodes_ip_port=""
    master_nodes_count=0

    setLineSeparator
    for rd_master_info in $initial_master_nodes; do
        checkIfRedisServerIsReady "$rd_master_info"
        if [ $is_current_redis_server_running = false ]; then
            continue
        fi

        splitRedisAddress "$rd_master_info"
        # If cur_node_ip_port is set. We retried IP:Port of the pod successfully.
        if [ -n "$cur_address" ]; then
            cur_node_ip_port="$cur_address:$cur_port"
            master_nodes_ip_port="$master_nodes_ip_port $cur_node_ip_port"
            master_nodes_count=$((master_nodes_count + 1))
        fi
    done
}
#
# This function  is called initially for 0th nodes
# The pod will wait until it creates cluster or cluster is created by other node
# To create cluster it will wait upto other 0th pod from other shards is up
# then it will create cluster using all the master nodes
createClusterOrWait() {
    log "CLUSTER" "Master Node. Create Cluster or Wait"
    while true; do
        findIpPortOfInitialMasterPods
        if [ "$master_nodes_count" -eq "$MASTER" ]; then

            checkIfRedisClusterExist
            if [ -n "$does_redis_cluster_exist" ]; then
                if [ $does_redis_cluster_exist = false ]; then
                    for itr in $master_nodes_ip_port; do
                        set -- "$@" "$itr"
                    done

                    RESP=$(echo "yes" | redis-cli $redis_args --cluster create "$@" --cluster-replicas 0)
                    sleep 5
                    log "CREATE CLUSTER" "$RESP"
                    log "CLUSTER" "Successfully created cluster. Returning "
                else
                    log "CLUSTER" "Cluster exists . Do Nothing. Returning"
                fi
                break
            fi
        fi
        sleep 2
    done
}
#------------------------------------------- "Initial create cluster from master nodes codes" -- end --------------------------------------------------------#

#---------------------------------------------- "Initially Join cluster as slave codes" -- start -----------------------------------------------------#

# findMasterNodeIds() finds redis node IDs of using IP
getNodeIDUsingIP() {
    rd_info=$shard_master_rd_address

    unset current_node_id
    update_nodes_conf "$rd_info"

    temp_file=$(mktemp)
    printf '%s\n' "$nodes_conf" >"$temp_file"
    if [ -e "$temp_file" ]; then
        while IFS= read -r line; do
            splitRedisAddress "$rd_info"
            if contains "$line" "$cur_address" && contains "$line" "$cur_port"; then
                current_node_id="${line%% *}"
            fi
        done <"$temp_file"
    fi
    rm "$temp_file"
}

# For slaves nodes only, get master id of the shard.
getSelfShardMasterIpPort() {
    cur_shard_name=$(echo "$HOSTNAME" | rev | cut -c 3- | rev)
    log "SHARD" "Current Shard Name $cur_shard_name"
    unset shard_master_rd_address
    setLineSeparator
    for rd_info in $redis_nodes; do
        if contains "$rd_info" "$cur_shard_name"; then
            isNodeInTheCluster "$rd_info"
            checkCurrentNodesStatus "$rd_info" "$node_flag_master"
            # To be shard master, current node should be in the cluster and it should be in master node
            if [ -n "$is_current_node_in_cluster" ] && [ $is_current_node_in_cluster = true ] && [ -n "$current_nodes_checked_status" ] && [ $current_nodes_checked_status = true ]; then
                splitRedisAddress "$rd_info"
                # If cur_node_ip_port is set. We retried IP:Port of the pod successfully.
                if [ -n "$cur_address" ]; then
                    shard_master_rd_address=$rd_info
                    break
                fi
            fi
        fi
    done
}

# Called for slave nodes only
joinCurrentNodeAsSlave() {
    getSelfShardMasterIpPort
    if [ -n "$shard_master_rd_address" ]; then
        log "SHARD" "Current shard master ip:port@busport -> $shard_master_rd_address"
        getNodeIDUsingIP "$shard_master_rd_address"
        if [ -n "$current_node_id" ]; then
            replica_ip_port="$redis_address:$redis_database_port"
            splitRedisAddress "$shard_master_rd_address"
            shard_master_ip_port="$cur_address:$cur_port"
            RESP=$(redis-cli $redis_args --cluster add-node "$replica_ip_port" "$shard_master_ip_port" --cluster-slave --cluster-master-id "$current_node_id")
            sleep 5
            log "ADD NODE" "$RESP"
        fi
    fi
}

# Called for slave nodes. Wait until it joins cluster.
joinClusterOrWait() {
    while true; do
        # Check if myself is in the cluster
        isNodeInTheCluster "$redis_node_info"

        if [ -n "$is_current_node_in_cluster" ] && [ $is_current_node_in_cluster = true ]; then
            echo "Current node is inside the cluster. Returning"
            break
        fi
        checkIfRedisClusterExist
        if [ -n "$does_redis_cluster_exist" ] && [ $does_redis_cluster_exist = true ]; then
            log "CLUSTER" "Joining myself as slave"
            joinCurrentNodeAsSlave
        fi
        sleep 2
    done
}
#---------------------------------------------- "Initially Join cluster as slave codes" -- end -----------------------------------------------------#

#----------------------------------------- "Cluster Recovery When Pod Restart Codes" start -------------------------------------------------------#

# When pod restarts we need to meet the new nodes as IP of pod is changed
# We check if new redis node's ip is in old nodes.conf, if not
# we meet this node with new node.

meetWithNode() {
    rd_node="$1"
    checkIfRedisServerIsReady "$rd_node"
    if [ $is_current_redis_server_running = false ]; then
        log "MEET" "Server $cur_address is not running"
        return
    fi

    # If Current node ip does not exist in old nodes.conf , need to introduce them
    update_nodes_conf "$redis_node_info"
    splitRedisAddress "$rd_node"

    if ! contains "$old_nodes_conf" "$cur_ip" || ! contains "$old_nodes_conf" "$cur_port" || ! contains "$nodes_conf" "$cur_ip" || ! contains "$nodes_conf" "$cur_port"; then
        RESP=$(redis-cli -c -h "$redis_address" -p "$redis_database_port" $redis_args cluster meet "$cur_ip" "6379" "16379")
        log "MEET" "Meet between $HOSTNAME and $cur_podname is $RESP"
    fi
}
# First try to meet with nodes within same shard . Then try to meet with all the nodes
meetWithNewNodes() {
    node_count=$(( $(printf '%s' "$redis_nodes" | grep -c '' || true) * 60 ))
    i=0
    while [ "$i" -lt "$node_count" ]; do
        areAllRedisServersReady 10
        i=$((i + 1))
        if [ "$is_all_redis_server_running" = true ]; then
            break
        fi
    done
    if [ "$is_all_redis_server_running" = false ]; then
        return
    fi

    cur_shard_name=$(echo "$HOSTNAME" | rev | cut -c 3- | rev)
    log "SHARD" "Current Shard Name $cur_shard_name"
    getDataFromRedisNodeFinder
    setLineSeparator
    for rd_node in $redis_nodes; do
        if [ "${rd_node#"$cur_shard_name"}" != "$rd_node" ]; then
            meetWithNode "$rd_node"
        fi
    done

    setLineSeparator
    for rd_node in $redis_nodes; do
        meetWithNode "$rd_node"
    done
}

# Check if current node is master or slave
checkNodeRole() {
    unset node_role

    node_info=$(redis-cli -h "$redis_address" -p "$redis_database_port" $redis_args info | grep role)
    if [ -n "$node_info" ]; then
        node_role=$(echo "${node_info#"role:"}" | tr -d '\r')
    fi

    unset node_info
    node_info=$(redis-cli -h "$redis_address" -p "$redis_database_port" $redis_args info | grep master_host)

    unset node_port_info
    node_port_info=$(redis-cli -h "$redis_address" -p "$redis_database_port" $redis_args info | grep master_port)

    if [ -n "$node_info" ] && [ -n "$node_port_info" ] && ! contains "$node_port_info" "master_port:0"; then
        self_master_ip=$(echo "${node_info#"master_host:"}" | tr -d '\r')
        self_master_port=$(echo "${node_port_info#"master_port:"}" | tr -d '\r')
        self_master_address="$self_master_ip:$self_master_port"
    fi
}

update_is_master_from_different_shard() {
    master_address="$1"
    getDataFromRedisNodeFinder
    is_master_from_different_shard=true
    shard_master_hostname="${master_address%:*}"
    shard_master_port=$(echo "$master_address" | rev | cut -d: -f1 | rev)

    my_shard=$(echo "$HOSTNAME" | rev | cut -c 3- | rev)

    setLineSeparator
    for rd_node in $redis_nodes; do
        splitRedisAddress "$rd_node"
        if { [ "$cur_address" = "$shard_master_hostname" ] && [ "$cur_port" = "$shard_master_port" ]; } || \
            { [ "$cur_ip" = "$shard_master_hostname" ] && [ "6379" = "$shard_master_port" ]; }; then
            this_shard=$(echo "$cur_podname" | rev | cut -c 3- | rev)
            if [ "$this_shard" = "$my_shard" ]; then
                log "SHARD" "My master is from same shard. No need to recover cluster state by replicating with master again"
                is_master_from_different_shard=false
            fi
        fi
    done
}

# Only for slave nodes, this function retrieves master node id ( which is 40 chars long ) , from slave's nodes.conf (redis-cli cluster nodes)
getMasterNodeIDForCurrentSlave() {
    unset current_slaves_master_id
    my_shard=$(echo "$HOSTNAME" | rev | cut -c 3- | rev)

    setLineSeparator
    for rd_node in $redis_nodes; do
        splitRedisAddress "$rd_node"
        this_shard=$(echo "$cur_podname" | rev | cut -c 3- | rev)

        if [ "$this_shard" = "$my_shard" ]; then
            update_nodes_conf "$redis_node_info"
            splitRedisAddress "$rd_node"
            temp_file=$(mktemp)
            printf '%s\n' "$nodes_conf" >"$temp_file"
            if [ -e "$temp_file" ]; then
                while IFS= read -r line; do
                    # Check if current node is slave and get it's master ID
                    if contains "$line" "$node_flag_master" && \
                       ( contains "$line" "$cur_address:$cur_port" || \
                         ( contains "$line" "$cur_address" && contains "$line" "tls-port=$cur_port" ) || \
                         contains "$line" "$cur_ip:6379" || \
                         ( contains "$line" "$cur_ip" && contains "$line" "tls-port=6379" ) ); then

                        current_slaves_master_id="${line%% *}"
                        if [ "$(echo -n "$current_slaves_master_id" | wc -m)" -eq 40 ]; then
                            log "RECOVER" "My Master ID is : $current_slaves_master_id"
                        else
                            log "PANIC" "MASTER ID : $current_slaves_master_id. Wrong Info"
                        fi
                    fi
                done <"$temp_file"
            fi
            rm "$temp_file"
        fi
    done
    if [ -z "$current_slaves_master_id" ]; then
        log "PANIC" "COULD NOT GET MY MASTER ID "
    fi
}

# Fix tls-port=0 issue immediately on restart using old nodes.conf.
# When restarting with TLS enabled, Redis reads tls-port=0 from old nodes.conf
# and tries to connect to master on port 0. Fix it right away by replicating
# using the master ID from old nodes.conf — no cluster connectivity needed.
fixPortZeroFromOldNodesConf() {
    my_master_id=$(echo "$old_nodes_conf" | grep "myself,slave" | awk '{print $4}')
    if [ -z "$my_master_id" ] || [ "$(echo -n "$my_master_id" | wc -m)" -ne 40 ]; then
        log "RECOVER" "Not a slave or could not get master ID from old nodes.conf. Skipping early replicate."
        return
    fi

    # The master of our shard is always the *-0 pod.
    # Meet it first so the cluster node table learns the master's TLS port
    # before we run cluster replicate (otherwise Redis resolves tls-port=0 and
    # connects to port 0 even after a successful CLUSTER REPLICATE).
    my_shard=$(echo "$HOSTNAME" | rev | cut -c 3- | rev)
    master_pod="${my_shard}-0"
    getRedisAddress "$master_pod"
    if [ -n "$cur_address" ]; then
        log "RECOVER" "Meeting master $master_pod ($cur_address:$cur_port) to update cluster node table"
        redis-cli -c -h "$redis_address" -p "$redis_database_port" $redis_args \
            cluster meet "$cur_address" "$cur_port" "$cur_busport" 2>/dev/null
        sleep 2
    fi

    log "RECOVER" "Fixing port-0: running cluster replicate with master ID $my_master_id"
    RESP=$(redis-cli -c -h "$redis_address" -p "$redis_database_port" $redis_args cluster replicate "$my_master_id")
    log "RECOVER" "Early cluster replicate status: $RESP"
}

# For slave nodes, sometimes after running cluster meet, redis node's nodes.conf is updated but
# it continuously tries to ping old master. we check if the nodes has wrong info ( redis-cli info )
# about it's master. If master_host does not match with nodes.conf, we cluster replicate
# this node with master node's id .
recoverClusterDuringPodRestart() {
    fixPortZeroFromOldNodesConf
    meetWithNewNodes
    while true; do
        checkNodeRole
        if [ -n "$node_role" ]; then
            break
        fi
    done

    if [ "$node_role" = "${node_flag_slave}" ]; then
        log "RECOVER" "Master Address is : $self_master_address"
        update_nodes_conf "$redis_node_info"
        update_is_master_from_different_shard "$self_master_address"
        if ! contains "$nodes_conf" "$self_master_address" || [ "$is_master_from_different_shard" = true ]; then
            log "RECOVER" "Master IP or Port does not match with nodes.conf. Replicating myself again with master"
            while true; do
                getMasterNodeIDForCurrentSlave
                if [ -n "$current_slaves_master_id" ] && [ "$(echo -n "$current_slaves_master_id" | wc -m)" -eq 40 ]; then
                    RESP=$(redis-cli -c -h "$redis_address" -p "$redis_database_port" $redis_args cluster replicate "$current_slaves_master_id")
                    log "RECOVER" "Cluster Replicated with master . Status : $RESP"
                    break
                fi
                log "RECOVER" "Master ID not ready yet, retrying in 2s..."
                sleep 2
            done
        fi
    else
        log "MASTER" "role is $node_role. Do Nothing. Exit "
    fi
}
#-------------------------------------- "Cluster Recovery When Pod Restart Codes" end ---------------------------------------------------------#

#If master count is less or equal to one , no cluster exist . Other wise cluster exist.
#If cluster exist we want to join ourself in the cluster otherwise we create cluster
#If the node has previous nodes.conf, we cluster meet with the new IPs and recover cluster state
processRedisNode() {
    if [ -n "$old_nodes_conf" ]; then
        log "REDIS" "Pod restarting. Need to do CLUSTER MEET"
        recoverClusterDuringPodRestart
    else
        lastChar=$(echo -n "$HOSTNAME" | tail -c 1)
        if [ "$lastChar" = 0 ]; then
            echo "Master Node. "
            createClusterOrWait
        else
            joinClusterOrWait
        fi
    fi
}

loadInitData() {
    if [ -d "/init" ]; then
        pod_restarted=false
        if [ -n "$old_nodes_conf" ]; then
            pod_restarted=true
        fi

        is_master=false

        last_char=$(echo -n "$HOSTNAME" | tail -c 1)
        checkNodeRole
        if [ -n "$old_nodes_conf" ] && [ "$node_role" = "${node_flag_master}" ]; then
            is_master=true
        elif [ -z "$old_nodes_conf" ] && [ "$last_char" = 0 ]; then
            is_master=true
        fi

        if [ "$is_master" = true ] && [ "$pod_restarted" = false ]; then
            log "INIT" "Init Directory Exists"

            node_count=$(( $(printf '%s' "$redis_nodes" | grep -c '' || true) * 100 ))
            i=0
            while [ "$i" -lt "$node_count" ]; do
                areAllRedisServersReady 20
                i=$((i + 1))
                if [ "$is_all_redis_server_running" = true ]; then
                    break
                fi
            done
            if [ "$is_all_redis_server_running" = false ]; then
                return
            fi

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
                            redis-cli -c $redis_args --eval "$file"
                            ;;
                    esac
            done
        fi
    fi
}

# --cluster-announce-ip command announces nodes ip to redis cluster and update nodes.conf file with updated ip
# for replica failover
# Solution Taken from : https://github.com/kubernetes/kubernetes/issues/57726#issuecomment-412467053
# Redis server is started in the background. After doing cluster works it is taken back in in the foreground again
startRedisServerInBackground() {
    log "REDIS" "Started Redis Server In Background"
    cp /usr/local/etc/redis/default.conf /data/default.conf
    if [ "$standby_dc" = true ]; then
        # A replica of a standby data center never fails its master over: the
        # masters stay in the active data center.
        echo "cluster-replica-no-failover yes" >>/data/default.conf
    fi

    # if preferred endpoint type is ip
    if [ "$endpoint_type" = "$default_endpoint_type" ]
    then
        if [ "${TLS:-0}" = "ON" ]; then
            # numeric comparison; default to 0 when MAJOR_REDIS_VERSION is unset
            if [ "${MAJOR_REDIS_VERSION:-0}" -lt 7 ]; then
                exec redis-server /data/default.conf --cluster-announce-ip "${redis_address}" --cluster-announce-tls-port "${redis_database_port}" --cluster-announce-bus-port "${redis_busport}" $args &
                redis_server_pid=$!
            else
                # behavior for Redis >= 7
                exec redis-server /data/default.conf --cluster-preferred-endpoint-type "${endpoint_type}" --cluster-announce-ip "${redis_address}" --cluster-announce-tls-port "${redis_database_port}" --cluster-announce-bus-port "${redis_busport}" $args &
                redis_server_pid=$!
            fi
        else
             if [ "${MAJOR_REDIS_VERSION:-0}" -lt 7 ]; then
                exec redis-server /data/default.conf --cluster-announce-ip "${redis_address}" --cluster-announce-port "${redis_database_port}" --cluster-announce-bus-port "${redis_busport}" $args &
                redis_server_pid=$!
             else
                # behavior for Redis >= 7
                exec redis-server /data/default.conf --cluster-preferred-endpoint-type "${endpoint_type}" --cluster-announce-ip "${redis_address}" --cluster-announce-port "${redis_database_port}" --cluster-announce-bus-port "${redis_busport}" $args &
                redis_server_pid=$!
              fi
        fi
    else
        cur_node_ip=$(getent hosts "$redis_address" | awk '{ print $1 }')
        if [ "${TLS:-0}" = "ON" ]; then
            exec redis-server /data/default.conf --cluster-preferred-endpoint-type "${endpoint_type}" --cluster-announce-hostname "${redis_address}" --cluster-announce-tls-port "${redis_database_port}" --cluster-announce-bus-port "${redis_busport}" --cluster-announce-ip "$cur_node_ip" $args &
            redis_server_pid=$!
        else
            exec redis-server /data/default.conf --cluster-preferred-endpoint-type "${endpoint_type}" --cluster-announce-hostname "${redis_address}" --cluster-announce-port "${redis_database_port}" --cluster-announce-bus-port "${redis_busport}" --cluster-announce-ip "$cur_node_ip" $args &
            redis_server_pid=$!
        fi
    fi

    # On restart (old_nodes_conf exists), only wait for self to be ready.
    # recoverClusterDuringPodRestart has its own areAllRedisServersReady.
    # Waiting for ALL nodes here causes 120s-per-node timeouts during rolling TLS
    # migration (peers still non-TLS can't be TLS-pinged), delaying recovery by minutes.
    if [ -n "$old_nodes_conf" ]; then
        log "REDIS" "Restart detected: waiting for self only before recovery"
        endTime=$(($(date +%s) + 30))
        while [ "$(date +%s)" -lt "$endTime" ]; do
            RESP=$(redis-cli -h "$redis_address" -p "$redis_database_port" $redis_args ping 2>/dev/null)
            if [ "$RESP" = "PONG" ]; then
                log "REDIS" "Self is ready"
                break
            fi
            sleep 1
        done
    else
        areAllRedisServersReady 600
    fi
}
# entry Point of script
runRedis() {
    log "REDIS" "Hello. Start of Posix Shell Script. Redis Version is 5+. Using redis-cli commands"
    detachBranchedNodesConf /data || {
        log "BRANCH" "failed to detach nodes.conf"
        exit 1
    }
    standby_dc=false
    if isStandbyDataCenter; then
        standby_dc=true
        log "DC" "Standby data center $DC_NAME: this node joins the cluster of the active data center $(dcStateValue activeDC) as a replica"
    fi
    setupInitialThings
    startRedisServerInBackground
    if [ "$standby_dc" = true ]; then
        # The operator joins this node to its shard's master. A standby data center
        # gets its data from the active one, so init scripts never run here.
        log "DC" "Waiting for the operator to join this node to its shard master"
    else
        processRedisNode
        loadInitData
    fi

    log "REDIS" "Bringing back redis server in foreground. Adios"
    wait $redis_server_pid
}
args=$*
if printf '%s' "$REDISCLI_AUTH" | grep -q '^vs://'; then
  args="${args#* }"
  args="${args#* }"
fi
runRedis
