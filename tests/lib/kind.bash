# SPDX-FileCopyrightText: SAP SE or an SAP affiliate company and IronCore contributors
#
# SPDX-License-Identifier: Apache-2.0

# NAME_PREFIX is the prefix of Kind cluster names created
# by the create_cluster function
NAME_PREFIX="fecni-test-"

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
# also IPv6 routes for the podCIDR of each individual node in the cluster. The route
# management requires sudo privileges.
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

  declare -A pod_cidr_map
  if ! node_pod_cidrs "$name" pod_cidr_map; then
    log err "Failed to collect podCIDRs of the cluster '$name'"
    return 1
  fi

  local node_ip pod_cidr
  for node_ip in "${!pod_cidr_map[@]}"; do
    pod_cidr="${pod_cidr_map[$node_ip]}"
    log info "Routing podCIDR '$pod_cidr' via '$node_ip'"
    sudo ip -6 route add "$pod_cidr" via "$node_ip"
  done

  echo "$name"
}

# cleanup_clusters [CLUSTERS]
#
# Removes every Kind cluster in the CLUSTERS argument along with
# any existing routes to its podCIDRs. If the CLUSTERS argument
# is not supplied, the function removes ALL Kind clusters that match
# the $NAME_PREFIX.
# The function tolerates if:
#   * The cluster is already gone
#   * podCIDR route is already gone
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
    if ! cluster_exists "$cluster"; then
      log warn "Kind cluster '$cluster' is already gone"
      continue
    fi

    log info "Removing routes to podCIDRs of the cluster '$cluster'"
    local pod_cidr pod_cidrs
    if ! pod_cidrs=$(kind_kubectl "$cluster" get no -o jsonpath='{.items[*].spec.podCIDR}'); then
      log err "Failed to get podCIDRs of the cluster '$cluster'"
      return 1
    fi
    for pod_cidr in $pod_cidrs; do
      log on_fail "Removing route to '$pod_cidr'"
      run sudo ip -6 route del "$pod_cidr"
      # shellcheck disable=SC2154 # status and output are set by bats' run
      if [ "$status" -ne 0 ]; then
        if [ "$status" -eq 2 ] && [[ "$output" == *"No such process"* ]]; then
          log on_fail "Route is already gone"
        else
          log err "Failed to remove route to '$pod_cidr' (exit status $status): $output"
          return 1
        fi
      fi
    done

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

