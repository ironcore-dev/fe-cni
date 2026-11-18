# SPDX-FileCopyrightText: SAP SE or an SAP affiliate company and IronCore contributors
#
# SPDX-License-Identifier: Apache-2.0

# NAME_PREFIX is the prefix of Kind cluster names created
# by the create_cluster function
NAME_PREFIX="fecni-test-"

# ROUTER_IMAGE is the image used for the router containers.
ROUTER_IMAGE="busybox:1.36"

# ROUTER_SUFFIX is appended to the name of a Kind cluster to form the
# name of its router container.
ROUTER_SUFFIX="-router"

# generate_cluster_name TEST_ID
#
# Prints (reasonably) unique name for the cluster in a
# '$NAME_PREFIX-$TEST_ID-<hash>' format.
generate_cluster_name() {
  local test_id=$1; shift

  if [ -z "$test_id" ]; then
     log err "generate_cluster_name: argument TEST_ID is required"
    return 1
  fi

  local hash
  hash=$(openssl rand -hex 4)
  echo "$NAME_PREFIX$test_id-$hash"
}

# cluster_exists NAME
#
# This function returns false if the Kind cluster with the
# given NAME does not exist.
cluster_exists() {
  local name=$1; shift
  if [ -z "$name" ]; then
    log err "cluster_exists: argument NAME is required"
    return 1
  fi

  kind get clusters | grep -qx "$name"
}

# create_cluster TEST_ID CONFIG
#
# This function creates a new Kind cluster using a specific CONFIG manifest. The
# manifests live under the 'manifests/' in the tests root directory. The files are
# in the format "kind_${CONFIG}.yaml". Along with the cluster, the function sets up
# a router container holding IPv6 routes to the podCIDR of each individual node in
# the cluster.
# The TEST_ID parameter is an arbitrary string that can be used as a hint to identify
# which test the cluster belongs to. However, multiple calls to create_cluster with the
# same TEST_ID can be made and will result in independent clusters.
#
# The function returns the full name of the cluster it created.
create_cluster() {
  local test_id=$1; shift
  local config=$1; shift

  local name
  name=$(generate_cluster_name "$test_id")

  log info "Creating kind cluster '$name'"
  if cluster_exists "$name"; then
    log err "Cluster '$name' already exists. Perhaps a leftover from a previous test run?"
    return 1
  fi

  kind create cluster --config "${BATS_TEST_DIRNAME}/manifests/kind_${config}.yaml" --name "$name"

  log info "Waiting for podCIDRs to be assigned in the cluster '$name'"
  kind_kubectl "$name" wait --for=jsonpath='{.spec.podCIDR}' node --all --timeout=30s > /dev/null

  # shellcheck disable=SC2034 # pod_cidr_map is used via nameref in create_router
  declare -A pod_cidr_map
  if ! node_pod_cidrs "$name" pod_cidr_map; then
    log err "Failed to collect podCIDRs of the cluster '$name'"
    return 1
  fi

  create_router "$name" pod_cidr_map || return 1

  echo "$name"
}

# cleanup_clusters [CLUSTERS]
#
# Removes every Kind cluster in the CLUSTERS argument along with
# its router container. If the CLUSTERS argument
# is not supplied, the function removes ALL Kind clusters that match
# the $NAME_PREFIX.
# The function tolerates if:
#   * The cluster is already gone
#   * The router container is already gone
#
# Other failures cause the function to propagate the failure
cleanup_clusters() {
  local clusters=${1:-}

  if [ -z "$clusters" ]; then
    if ! clusters=$(list_test_clusters); then
      return 1
    fi
  fi

  for cluster in $clusters; do
    if ! delete_router "$cluster"; then
      log err "Failed to remove the router container of the cluster '$cluster'"
      return 1
    fi

    if ! cluster_exists "$cluster"; then
      log warn "Kind cluster '$cluster' is already gone"
      continue
    fi

    log info "Removing Kind cluster '$cluster'"
    kind delete cluster --name "$cluster"
  done
}

# list_test_cluster
#
# Returns space separated list of Kind clusters that match
# the name prefix used by the FeCNI test suite.
list_test_clusters() {
  local all_clusters
  if ! all_clusters=$(kind get clusters); then
    log err "Failed to list Kind clusters"
    return 1
  fi

  local cluster_list=""
  local cluster
  for cluster in $all_clusters; do
    if [[ $cluster =~ ^$NAME_PREFIX ]]; then
      cluster_list+=" $cluster"
    fi
  done

  echo "$cluster_list"
}

# router_name CLUSTER
#
# Prints the name of the router container associated with the given CLUSTER.
router_name() {
  local cluster=$1; shift
  if [ -z "$cluster" ]; then
    log err "router_name: argument CLUSTER is required"
    return 1
  fi

  echo "$cluster$ROUTER_SUFFIX"
}

# router_exists ROUTER
#
# This function returns false if the router container with the
# given name does not exist.
router_exists() {
  local router=$1; shift
  if [ -z "$router" ]; then
    log err "router_exists: argument ROUTER is required"
    return 1
  fi

  docker ps -a --format '{{.Names}}' | grep -qx "$router"
}

# create_router CLUSTER POD_CIDR_MAP
#
# Runs a router container for the given CLUSTER and uses it as the network
# fabric of the cluster:
#   1. A route to each podCIDR in POD_CIDR_MAP via the corresponding node IP
#      is added to the router container.
#   2. The default route of each node of the cluster is pointed at the router
#      container so that the traffic between pods on different nodes flows
#      through it.
# POD_CIDR_MAP is the name of an associative array keyed by node IP, as filled
# by the node_pod_cidrs function (see k8s.bash). The routes live in the network
# namespaces of the containers involved, so no elevated privileges are needed
# on the host - the router container only needs the CAP_NET_ADMIN capability.
create_router() {
  local cluster=$1; shift
  local map_name=$1; shift

  if [ -z "$cluster" ]; then
    log err "create_router: argument CLUSTER is required"
    return 1
  fi

  if [ -z "$map_name" ]; then
    log err "create_router: argument POD_CIDR_MAP is required"
    return 1
  fi

  if ! declare -p "$map_name" 2>/dev/null | grep -q '^declare -[^ ]*A'; then
    log err "create_router: POD_CIDR_MAP must be a declared associative array (declare -A $map_name)"
    return 1
  fi

  local -n _create_router_map="$map_name"
  local router
  router=$(router_name "$cluster")
  if router_exists "$router"; then
    log err "Router container '$router' already exists. Perhaps a leftover from a previous test run?"
    return 1
  fi

  # Discover docker network name used by the Kind cluster
  local network
  if ! network=$(docker container inspect "${cluster}-control-plane" \
      --format '{{range $name, $_ := .NetworkSettings.Networks}}{{$name}}{{"\n"}}{{end}}' | head -n 1); then
    log err "Failed to discover the docker network of the cluster '$cluster'"
    return 1
  fi
  if [ -z "$network" ]; then
    log err "Cluster '$cluster' appears to have no docker network, is the cluster fully registered?"
    return 1
  fi

  log info "Creating router container '$router' on the '$network' network"
  if ! docker run --detach --name "$router" --network "$network" \
      --cap-add NET_ADMIN --sysctl net.ipv6.conf.all.forwarding=1 \
      "$ROUTER_IMAGE" sleep infinity > /dev/null; then
    log err "Failed to create router container '$router'"
    return 1
  fi

  # Add routes to podCIDRs on the router container
  local node_ip pod_cidr
  for node_ip in "${!_create_router_map[@]}"; do
    pod_cidr="${_create_router_map[$node_ip]}"
    log info "Routing podCIDR '$pod_cidr' via '$node_ip'"
    if ! docker exec "$router" ip -6 route add "$pod_cidr" via "$node_ip"; then
      log err "Failed to add route to '$pod_cidr' in the router container '$router'"
      return 1
    fi
  done

  local router_ip
  if ! router_ip=$(docker container inspect "$router" \
      --format '{{range $_, $net := .NetworkSettings.Networks}}{{$net.GlobalIPv6Address}}{{end}}'); then
    log err "Failed to get the IP of the router container '$router'"
    return 1
  fi

  # Point the default route of every node at the router container. Kind
  # names the node containers after the nodes of the cluster.
  local nodes node_name
  if ! nodes=$(kind_kubectl "$cluster" get nodes -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}'); then
    log err "create_router: failed to get nodes of the cluster '$cluster'"
    return 1
  fi

  for node_name in $nodes; do
    log info "Setting default route via '$router_ip' on node '$node_name'"
    if ! docker exec "$node_name" ip -6 route replace default via "$router_ip"; then
      log err "Failed to set default route on node '$node_name'"
      return 1
    fi
  done
}

# delete_router CLUSTER
#
# Removes the router container of the given CLUSTER along with all the routes
# in its network namespace. The function tolerates the router being already
# gone. Other failures cause the function to propagate the failure.
delete_router() {
  local cluster=$1; shift
  local router
  router=$(router_name "$cluster")

  if ! router_exists "$router"; then
    return 0
  fi

  log info "Removing router container '$router'"
  docker rm -f "$router" > /dev/null
}

# list_test_routers
#
# Returns space separated list of router containers that match the name
# pattern used by the FeCNI test suite. Unlike listing Kind clusters, this
# also finds orphaned routers whose Kind cluster has been removed already.
list_test_routers() {
  local all_containers
  if ! all_containers=$(docker ps -a --format '{{.Names}}'); then
    log err "Failed to list docker containers"
    return 1
  fi

  local router_list=""
  local container
  for container in $all_containers; do
    if [[ $container =~ ^$NAME_PREFIX.*$ROUTER_SUFFIX$ ]]; then
      router_list+=" $container"
    fi
  done

  echo "$router_list"
}

# cleanup_routers [ROUTERS]
#
# Removes every router container in the ROUTERS argument. If the ROUTERS
# argument is not supplied, the function removes ALL containers that match
# the FeCNI router naming convention. The function tolerates the routers
# being already gone.
cleanup_routers() {
  local routers=${1:-}

  if [ -z "$routers" ]; then
    if ! routers=$(list_test_routers); then
      return 1
    fi
  fi

  local router
  for router in $routers; do
    log info "Removing router container '$router'"
    if ! router_exists "$router"; then
      log warn "Router container '$router' is already gone"
      continue
    fi
    if ! docker rm -f "$router" > /dev/null; then
      log err "Failed to remove router container '$router'"
      return 1
    fi
  done
}

# router_ping CLUSTER TARGET
#
# Pings the given TARGET IPv6 address from the router container of the
# given CLUSTER. The function returns non-zero if the ping fails.
router_ping() {
  local cluster=$1; shift
  local target=$1; shift

  docker exec "$(router_name "$cluster")" ping -6 -c 1 -W 2 "$target" > /dev/null
}

