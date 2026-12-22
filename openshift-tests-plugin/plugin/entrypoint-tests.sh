#!/usr/bin/env bash

#
# openshift-tests-plugin / tests
#
# Entrypoint to execute openshift-tests inside it's official container.
# This script is used as entrypoint for plugins and waits for start command.
#

set -o pipefail
set -o nounset
set -o errexit

# shellcheck disable=SC2034
declare -gr KUBECONFIG=/tmp/shared/kubeconfig;
declare -gr KUBE_API_URL="https://kubernetes.default.svc:443"
declare -gr SA_TOKEN_PATH="/var/run/secrets/kubernetes.io/serviceaccount/token"
declare -gr SA_CA_PATH="/var/run/secrets/kubernetes.io/serviceaccount/ca.crt"
declare -gr CTRL_DONE_PLUGIN="/tmp/sonobuoy/results/done"
declare -gr CTRL_DONE_TESTS="/tmp/shared/done"
declare -gr CTRL_START_SCRIPT="/tmp/shared/start"
declare -gr CTRL_SUITE_LIST="/tmp/shared/suite.list"
declare -gr CMD_OTESTS="/usr/bin/openshift-tests"

echo "Starting entrypoint tests..."

sig_handler_exit() {
    echo "Done! Exiting..."
}
trap sig_handler_exit EXIT

function handle_error() {
  local error_code=$?
  local error_line=${BASH_LINENO[0]}
  local error_command=$BASH_COMMAND

  echo "Error occurred on line $error_line: $error_command (exit code: $error_code)"

  touch ${CTRL_DONE_TESTS}
}
trap handle_error ERR

/usr/bin/oc login "${KUBE_API_URL}" \
    --token="$(cat "${SA_TOKEN_PATH}")" \
    --certificate-authority="${SA_CA_PATH}";

# OPCT-432: Workflow entrypoint guard (defense-in-depth).
# Detect whether this plugin is inactive for the current workflow and skip
# cleanly before test execution. This guards against inactive manifests
# being loaded despite CLI-level filtering.
#
# RUN_MODE is only set in the plugin container env; the tests container
# reads it from the plugins-config configmap after oc login.
#
# Matrix:
#   Plugin 05 (upgrade):              run in upgrade, skip in default/disconnected
#   Plugin 10 (kube-conformance):     run in default/disconnected, skip in upgrade
#   Plugin 20 (conformance-validated): run in default/disconnected, skip in upgrade
#   Replay (80), Collector (99):      always active (no guard)
if [[ -z "${RUN_MODE:-}" ]]; then
    RUN_MODE=$(oc get configmap plugins-config -n opct -o jsonpath='{.data.run-mode}' 2>/dev/null) || RUN_MODE=""
    export RUN_MODE
    echo "OPCT-432: RUN_MODE resolved from configmap: '${RUN_MODE:-unset}'"
fi

# UPGRADE_RELEASES is likewise absent from the tests container env. Resolving
# RUN_MODE above activates the upgrade suite-list branch below, which passes
# --to-image "${UPGRADE_RELEASES}"; resolve it from the same configmap so that
# branch receives the target release instead of an empty string.
if [[ -z "${UPGRADE_RELEASES:-}" ]]; then
    UPGRADE_RELEASES=$(oc get configmap plugins-config -n opct -o jsonpath='{.data.upgrade-target-images}' 2>/dev/null) || UPGRADE_RELEASES=""
    export UPGRADE_RELEASES
    echo "OPCT-432: UPGRADE_RELEASES resolved from configmap: '${UPGRADE_RELEASES:-unset}'"
fi

# On a disconnected upgrade the ext-binary provider extracts component
# images from the release payload referenced by ClusterVersion, which
# points at the original (unreachable) registry. The upgrade target is
# already mirrored by the workflow (cucushift-upgrade-mirror-images-by-oc-adm),
# and UPGRADE_RELEASES holds that mirrored pullspec: derive the extensions
# payload override from it so the component-override collection below and
# the env wrappers around openshift-tests apply to the upgrade plugin the
# same way they already do for the conformance plugins.
if [[ -z "${EXTENSIONS_PAYLOAD_OVERRIDE:-}" ]] && [[ "${RUN_MODE:-}" == "upgrade" ]] && [[ -n "${UPGRADE_RELEASES:-}" ]]; then
    export EXTENSIONS_PAYLOAD_OVERRIDE="${UPGRADE_RELEASES}"
    echo "OPCT-519: upgrade mode: deriving EXTENSIONS_PAYLOAD_OVERRIDE from UPGRADE_RELEASES ('${UPGRADE_RELEASES}')"
fi

opct_workflow_skip_plugin() {
    local reason="$1"
    echo "OPCT-432: Skipping plugin ${PLUGIN_NAME:-unknown} - ${reason}"

    local junit_dir="/tmp/shared/junit"
    mkdir -p "${junit_dir}"
    cat > "${junit_dir}/junit_e2e_workflow_skip.xml" <<SKIPEOF
<?xml version="1.0" encoding="UTF-8"?>
<testsuite name="opct" tests="1" failures="0" time="0.0">
  <testcase name="[opct] workflow guard: ${PLUGIN_NAME:-unknown}" time="0.0">
    <skipped message="${reason}"/>
  </testcase>
</testsuite>
SKIPEOF

    touch "${CTRL_SUITE_LIST}"
    touch "${CTRL_SUITE_LIST}.done"
    touch "${CTRL_DONE_TESTS}"

    # Block until the plugin container signals done, with no timeout.
    #
    # This container must stay alive for as long as the plugin container does.
    # Exiting here - with any status - drops the pod's Ready condition to
    # ContainersNotReady, which GetPodStatusString reports as "NotReady". The
    # dependency waiter of the next plugin in the blocker chain treats that as
    # an unblock condition after ~50s and proceeds, which cascades down the
    # chain and starts the artifacts collector while the upgrade is still
    # running.
    #
    # The plugin container reaches its own skip only after its dependency
    # waiter returns, so in upgrade workflows this wait lasts for the duration
    # of plugin 05. That is intentional: it preserves plugin ordering. The
    # plugin container owns the timeout (6h in the dependency waiter).
    msg="OPCT-432: skipped, waiting for plugin done [${CTRL_DONE_PLUGIN}]. Read the container 'plugin' logs for more information."
    while true; do
        if [[ -f ${CTRL_DONE_PLUGIN} ]]; then
            echo "OPCT-432: Plugin done detected after skip, exiting."
            exit 0
        fi
        echo "$(date) ${msg}"
        sleep 10
    done
}

# Guard: plugin 05 (upgrade) is inactive in non-upgrade workflows.
if [[ "${PLUGIN_NAME:-}" == "openshift-cluster-upgrade" ]] && [[ "${RUN_MODE:-}" != "upgrade" ]]; then
    opct_workflow_skip_plugin "upgrade plugin inactive in non-upgrade workflow (RUN_MODE=${RUN_MODE:-unset})"
fi

# Guard: plugins 10/20 (conformance) are inactive in upgrade workflows.
if [[ "${RUN_MODE:-}" == "upgrade" ]]; then
    if [[ "${PLUGIN_NAME:-}" == "openshift-kube-conformance" ]] || \
       [[ "${PLUGIN_NAME:-}" == "openshift-conformance-validated" ]]; then
        opct_workflow_skip_plugin "conformance plugin inactive in upgrade workflow (RUN_MODE=upgrade)"
    fi
fi

# OPCT-512: trust the mirror registry CA for release payload extraction.
#
# WHY THIS EXISTS: openshift-tests (backed by OTE) runs INSIDE the target
# cluster — in the disconnected environment — while CI step pods run in
# the connected build farm. This split is an OPCT design choice: we pay
# this cost to bring the automation to the partner cluster. The CA trust
# and payload override below bridge that gap.
#
# On disconnected clusters the CLI redirects the openshift-tests external
# binary extraction to a mirrored payload (EXTENSIONS_PAYLOAD_OVERRIDE).
# Mirror registries commonly use a self-signed CA, published in the
# cluster's image.config additionalTrustedCA ConfigMap (the documented
# procedure for disconnected mirrors). The extraction runs as
# `oc image extract` subprocesses spawned by openshift-tests, which verify
# TLS against the system pool; Go tools honor SSL_CERT_FILE, so point it at
# the system bundle plus the mirror CA.
# OPCT_COMPONENT_OVERRIDES holds per-component EXTENSIONS_PAYLOAD_OVERRIDE
# entries (tag names contain hyphens, invalid in shell identifiers, so
# they are passed to openshift-tests with `env` instead of `export`).
OPCT_COMPONENT_OVERRIDES=()
if [[ -n "${EXTENSIONS_PAYLOAD_OVERRIDE:-}" ]]; then
    MIRROR_CA_DIR=/tmp/mirror-ca
    CA_CM_NAME=$(/usr/bin/oc get image.config cluster -o jsonpath='{.spec.additionalTrustedCA.name}' 2>/dev/null) || CA_CM_NAME=""
    if [[ -n "${CA_CM_NAME}" ]]; then
        echo "OPCT-512: fetching mirror registry CA from configmap ${CA_CM_NAME}"
        if /usr/bin/oc extract "configmap/${CA_CM_NAME}" -n openshift-config --to="${MIRROR_CA_DIR}" --confirm >/dev/null 2>&1 \
            && compgen -G "${MIRROR_CA_DIR}/*" > /dev/null; then
            if [[ -f /etc/pki/tls/certs/ca-bundle.crt ]]; then
                cat /etc/pki/tls/certs/ca-bundle.crt "${MIRROR_CA_DIR}"/* > /tmp/mirror-ca-bundle.crt
            else
                cat "${MIRROR_CA_DIR}"/* > /tmp/mirror-ca-bundle.crt
            fi
            export SSL_CERT_FILE=/tmp/mirror-ca-bundle.crt
            echo "OPCT-512: SSL_CERT_FILE set to ${SSL_CERT_FILE}"
        else
            echo "OPCT-512: WARNING: failed to extract mirror registry CA; payload extraction may fail on TLS verification"
        fi
    else
        echo "OPCT-512: WARNING: no additionalTrustedCA configured; assuming the mirror registry CA is already trusted"
    fi

    # OPCT-512: rewrite the payload's component pullspecs to the mirror.
    #
    # `oc adm release mirror` does not rewrite image-references inside the
    # mirrored release image - it relies on ICSP, which only the container
    # runtime on the nodes honors. openshift-tests extracts external test
    # binaries from the component images with `oc image extract`, a plain
    # registry client that ignores ICSP, so every component pullspec would
    # still point at the original (unreachable) registry.
    #
    # The ext framework supports per-component overrides through
    # EXTENSIONS_PAYLOAD_OVERRIDE_<tag> environment variables (applied to
    # the image-references it reads). The mirror created by
    # `oc adm release mirror` preserves digests, so each component can be
    # redirected to the same repository as the override release image by
    # digest. Read the image-references from the mirrored release and
    # collect one override per tag.
    #
    # Tag names contain hyphens, which are not valid in shell variable
    # identifiers: `export` rejects them. Go's os.Getenv has no such
    # restriction, so the overrides are stored as NAME=value strings and
    # injected into the openshift-tests processes with `env`.
    OVERRIDE_REPO="${EXTENSIONS_PAYLOAD_OVERRIDE%:*}"
    OVERRIDE_REPO="${OVERRIDE_REPO%@sha256*}"
    REGISTRY_AUTH_FILE=""
    if /usr/bin/oc extract secret/pull-secret -n openshift-config --to=/tmp --confirm >/dev/null 2>&1; then
        REGISTRY_AUTH_FILE="/tmp/.dockerconfigjson"
    fi
    RELEASE_INFO_JSON=$(timeout 300 /usr/bin/oc adm release info "${EXTENSIONS_PAYLOAD_OVERRIDE}" \
        ${REGISTRY_AUTH_FILE:+-a "${REGISTRY_AUTH_FILE}"} -o json 2>/dev/null) || RELEASE_INFO_JSON=""
    if [[ -n "${RELEASE_INFO_JSON}" ]] && command -v jq > /dev/null 2>&1; then
        OPCT_COMPONENT_OVERRIDES=()
        while IFS=$'\t' read -r tag_name component_digest; do
            [[ -n "${tag_name}" && -n "${component_digest}" ]] || continue
            OPCT_COMPONENT_OVERRIDES+=("EXTENSIONS_PAYLOAD_OVERRIDE_${tag_name}=${OVERRIDE_REPO}@${component_digest}")
        done < <(echo "${RELEASE_INFO_JSON}" | jq -r \
            '.references.spec.tags[]? | select(.from != null and .from.name != null) | "\(.name)\t\(.from.name | sub("^.*@"; ""))"')
        echo "OPCT-512: collected ${#OPCT_COMPONENT_OVERRIDES[@]} component overrides to ${OVERRIDE_REPO}"
        if [[ ${#OPCT_COMPONENT_OVERRIDES[@]} -eq 0 ]]; then
            echo "OPCT-512: WARNING: no component tags found in ${EXTENSIONS_PAYLOAD_OVERRIDE}; component extraction may target the original registry"
        fi
    else
        if [[ "${RUN_MODE:-}" == "upgrade" ]]; then
            # On upgrade the override comes from UPGRADE_RELEASES: if the
            # payload cannot be read the external binary extraction would
            # hang against the unreachable original registry and surface
            # as an opaque timeout much later. Partners following the
            # disconnected installation guide must point the upgrade at a
            # mirror reachable from the cluster, so fail fast with the
            # actionable message instead.
            echo "ERROR: unable to read the upgrade target payload ${UPGRADE_RELEASES:-}."
            echo "On disconnected environments the upgrade target must be mirrored to a registry"
            echo "reachable from the cluster - see the upgrade section of the disconnected"
            echo "installation guide:"
            echo "https://redhat-openshift-ecosystem.github.io/opct/guides/cluster-validation/installation-disconnected/"
            exit 1
        fi
        echo "OPCT-512: WARNING: unable to read image-references from ${EXTENSIONS_PAYLOAD_OVERRIDE}; component extraction may target the original registry"
    fi
fi

# OPCT-457: Embed CA data inline in kubeconfig to match
# CI/ci-operator behavior. oc login stores the CA as a file
# reference, but CI produces kubeconfigs with inline
# certificate-authority-data. Embedding ensures consistent
# test environments regardless of runner.
CLUSTER_NAME=$(/usr/bin/oc config view --minify -o jsonpath='{.clusters[0].name}')
if [[ -z "${CLUSTER_NAME}" ]]; then
  echo "ERROR: Failed to retrieve cluster name from kubeconfig" >&2
  exit 1
fi
/usr/bin/oc config set-cluster "${CLUSTER_NAME}" \
    --certificate-authority="${SA_CA_PATH}" \
    --embed-certs=true

# Extracting the suite list for each plugin (--dry-run).
# - openshift-tests-replay: skip
# - openshift-cluster-upgrade: gather suite list for upgrade plugin
# - openshift-kube-conformance: check if we have extracted k8s conformance tests from OTE (later 4.20 releases).
#   If yes, use the extracted tests, otherwise use the default suite.
# - other plugins: gather suite list for plugin
if [[ "${PLUGIN_NAME:-}" == "openshift-tests-replay" ]];
then
    echo "Skipping suite list for plugin ${PLUGIN_NAME:-}"
    touch ${CTRL_SUITE_LIST}

elif [[ "${PLUGIN_NAME:-}" == "openshift-cluster-upgrade" ]] && [[ "${RUN_MODE:-}" == "upgrade" ]]; then
    echo "Gathering suite list for upgrade plugin ${PLUGIN_NAME:-}"
    # shellcheck disable=SC2086
    env "${OPCT_COMPONENT_OVERRIDES[@]}" ${CMD_OTESTS} ${OT_RUN_COMMAND:-run} ${SUITE_NAME:-${DEFAULT_SUITE_NAME-}} \
        --to-image "${UPGRADE_RELEASES-}" \
        --dry-run -o ${CTRL_SUITE_LIST}

elif [[ "${PLUGIN_NAME:-}" != "openshift-cluster-upgrade" ]]; then
    # Check if the init container reported an error
    INIT_ERROR_FILE="/tmp/shared/init-error.log"
    if [[ "${PLUGIN_NAME:-}" == "openshift-kube-conformance" ]] && [[ -f "${INIT_ERROR_FILE}" ]]; then
        INIT_ERR=$(<"${INIT_ERROR_FILE}")
        # Normalize to single line for suite list and FIFO consumers
        INIT_ERR_LINE=${INIT_ERR//$'\n'/ }
        echo "ERROR: Init container failed to extract conformance tests:"
        echo "${INIT_ERR}"
        # Escape XML special characters in error message
        INIT_ERR_XML=$(echo "${INIT_ERR}" | sed 's/&/\&amp;/g; s/</\&lt;/g; s/>/\&gt;/g; s/"/\&quot;/g')
        # Write error as suite list entry so plugin reports it
        printf '"[opct] init-error: %s"\n' "${INIT_ERR_LINE}" > "${CTRL_SUITE_LIST}"
        touch ${CTRL_SUITE_LIST}.done
        # Create a JUnit XML so the plugin can process results without crashing
        mkdir -p /tmp/shared/junit
        cat > /tmp/shared/junit/junit_e2e_init-error.xml <<JUNITEOF
<?xml version="1.0" encoding="UTF-8"?>
<testsuite name="openshift-kube-conformance" tests="1" failures="1" errors="0" time="0">
  <testcase name="[opct] kube-conformance init container" time="0">
    <failure message="Init container failed to extract conformance tests">${INIT_ERR_XML}</failure>
  </testcase>
</testsuite>
JUNITEOF
        # Wait for FIFO to be created by plugin, then write failed result
        for attempt in $(seq 1 30); do
            if [[ -p /tmp/shared/fifo ]]; then
                echo "FIFO ready (attempt ${attempt}), writing error result..."
                fifo_msg="failed: (0s) $(date -u +%Y-%m-%dT%H:%M:%S) \"[opct] kube-conformance init container error: ${INIT_ERR_LINE}\""
                echo "${fifo_msg}" > /tmp/shared/fifo-msg.txt
                if timeout 5s sh -c "cat /tmp/shared/fifo-msg.txt > /tmp/shared/fifo"; then
                    echo "FIFO write completed."
                else
                    echo "Warning: timed out writing init error to FIFO; continuing with JUnit-only failure reporting."
                fi
                break
            fi
            sleep 1
        done
        touch ${CTRL_DONE_TESTS}
        # Wait for plugin done with timeout (max 30 minutes)
        max_wait=180
        wait_count=0
        while [[ ${wait_count} -lt ${max_wait} ]]; do
            if [[ -f ${CTRL_DONE_PLUGIN} ]]; then
                echo "Plugin done detected, exiting."
                exit 0
            fi
            wait_count=$((wait_count + 1))
            if (( wait_count % 6 == 0 )); then
                echo "Waiting for plugin done [${CTRL_DONE_PLUGIN}] (${wait_count}/${max_wait})..."
            fi
            sleep 10
        done
        echo "Timeout waiting for plugin done after $((max_wait * 10))s, exiting."
        exit 1
    fi

    # For 10-openshift-kube-conformance plugin, check if the init container extracted
    # the conformance test list. If so, use it as the suite list for both progress
    # tracking and test execution (via -f flag).
    K8S_CONFORMANCE_LIST="/tmp/shared/k8s-conformance-tests.list"
    if [[ "${PLUGIN_NAME:-}" == "openshift-kube-conformance" ]] && [[ -f "${K8S_CONFORMANCE_LIST}" ]]; then
        TEST_COUNT=$(wc -l < "${K8S_CONFORMANCE_LIST}")
        if [[ $TEST_COUNT -gt 0 ]]; then
            echo "Using extracted Kubernetes conformance tests (${TEST_COUNT} tests)"
            cp "${K8S_CONFORMANCE_LIST}" "${CTRL_SUITE_LIST}"
            echo "Tests extracted from openshift-tests binary" > ${CTRL_SUITE_LIST}.log
        else
            echo "Warning: Extracted test list is empty, falling back to default suite"
            # shellcheck disable=SC2086
            env "${OPCT_COMPONENT_OVERRIDES[@]}" ${CMD_OTESTS} ${OT_RUN_COMMAND:-run} ${SUITE_NAME:-${DEFAULT_SUITE_NAME-}} --dry-run -o ${CTRL_SUITE_LIST} >${CTRL_SUITE_LIST}.log
        fi
    else
        echo "Gathering suite list for plugin ${PLUGIN_NAME:-} (stdin is redirected to ${CTRL_SUITE_LIST}.log)"
        # shellcheck disable=SC2086
        env "${OPCT_COMPONENT_OVERRIDES[@]}" ${CMD_OTESTS} ${OT_RUN_COMMAND:-run} ${SUITE_NAME:-${DEFAULT_SUITE_NAME-}} --dry-run -o ${CTRL_SUITE_LIST} >${CTRL_SUITE_LIST}.log
    fi
else
    echo "Skipping suite list for plugin ${PLUGIN_NAME:-}"
    touch ${CTRL_SUITE_LIST}
fi
echo "${SUITE_NAME:-${DEFAULT_SUITE_NAME-}}" > /tmp/shared/suite.name
touch ${CTRL_SUITE_LIST}.done

echo "#> setting up cloud provider..."
chmod u+x /tmp/shared/platform.sh
/tmp/shared/platform.sh

echo "#> waiting for start command"
# TODO implement a timeout
msg="waiting for start command [${CTRL_START_SCRIPT}]. Read the container 'plugin' logs for more information."
while true;
do
    if [[ -f ${CTRL_START_SCRIPT} ]];
    then
        chmod u+x $CTRL_START_SCRIPT && cat $CTRL_START_SCRIPT && env "${OPCT_COMPONENT_OVERRIDES[@]}" $CTRL_START_SCRIPT;
        break;
    fi
    echo "$(date) ${msg}";
    sleep 10;
done
echo -e "\n\n\t>> Copying e2e artifacts to collector plugin..."
{
    echo -e ">> Discoverying artifacts pod..."
    COLLECTOR_POD=$(oc get pods -n opct -l sonobuoy-plugin=99-openshift-artifacts-collector -o jsonpath='{.items[*].metadata.name}')

    suite_file="artifacts_e2e-tests_${PLUGIN_NAME-}.txt"
    echo -e ">> Copying e2e suite list metadata..."
    oc cp -c plugin "${CTRL_SUITE_LIST}" opct/"${COLLECTOR_POD}":/tmp/sonobuoy/results/"${suite_file}" || true

    echo -e ">> Preparing e2e metatada..."
    # must set the filename prefix artifacts_
    e2e_artifact_name="artifacts_e2e-metadata-${PLUGIN_NAME:-}.tar.gz"
    e2e_artifact="/tmp/${e2e_artifact_name}"
    tar cfzv "${e2e_artifact}"  /tmp/shared/junit/* || true

    echo -e ">> Copying e2e metadata ${e2e_artifact_name}..."
    oc cp -c plugin "${e2e_artifact}" opct/"${COLLECTOR_POD}":/tmp/sonobuoy/results/"${e2e_artifact_name}" || true

} || true
touch ${CTRL_DONE_TESTS}

# wait for plugin done
# TODO implement a timeout
msg="waiting for plugin done [${CTRL_DONE_PLUGIN}]. For more information, read the container 'plugin' logs."
while true;
do
    if [[ -f ${CTRL_DONE_PLUGIN} ]];
    then
        echo "Plugin done detected, exiting.";
        exit 0;
    fi
    echo "$(date) ${msg}";
    sleep 10;
done
