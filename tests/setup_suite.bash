# SPDX-FileCopyrightText: SAP SE or an SAP affiliate company and IronCore contributors
#
# SPDX-License-Identifier: Apache-2.0

setup_suite() {
  # Test helpers
  load "${BATS_TEST_DIRNAME}"/lib/common.bash
  load "${BATS_TEST_DIRNAME}"/lib/kind.bash

  preflight_check
  local leftover_clusters
  leftover_clusters="$(list_test_clusters)"
  if [ -n "$leftover_clusters" ]; then
    log warn "There are Kind clusters matching FeCNI test naming convention. Cleaning up!"
    cleanup_clusters
  fi

  # Router containers can leak even when their Kind cluster is already
  # gone (e.g. when the cluster was removed manually).
  local leftover_routers
  leftover_routers="$(list_test_routers)"
  if [ -n "$leftover_routers" ]; then
    log warn "There are router containers matching FeCNI test naming convention. Cleaning up!"
    cleanup_routers
  fi
}

teardown_suite() {
  # Test helpers
  load "${BATS_TEST_DIRNAME}"/lib/common.bash
  load "${BATS_TEST_DIRNAME}"/lib/kind.bash

  # Remove all remaining Kind clusters and router containers
  # that might've leaked from the tests.
  cleanup_clusters
  cleanup_routers
}
