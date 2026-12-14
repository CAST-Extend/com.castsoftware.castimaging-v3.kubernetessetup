# shellcheck shell=bash
# =========================================================================
# Functions shared by InClusterBackup.sh and InClusterRestore.sh
# (sourced, not executed). Only kubectl is required on the client machine:
# every data transfer is done inside the cluster by Jobs, between the volumes
# of the instance and dedicated backup volumes.
# =========================================================================

# kubectl and helm are always called through the functions kc / helm_rc ($KC, $HELM),
# which wait for the connection to the cluster to come back (see cluster_call)
KC_BIN=${KC:-kubectl}
KC=kc
HELM=helm_rc
# Cluster of the run: the kubectl context given with --context, otherwise the current context
# when the script starts (see pin_context). It is given explicitly to every kubectl / helm
# call: changing the current context during the run (kubectl config use-context, gcloud
# container clusters get-credentials...) has no effect on it.
KUBE_CONTEXT=""
PART_OF=imaging-cluster-backup
INFO_CM=imaging-backup-info          # description of the last backup
STATE_CM=imaging-backup-state        # replicas recorded before scaling the instance down
SCRIPTS_CM=imaging-backup-scripts    # scripts run by the Jobs (lib/jobs)
HELM_SECRET=imaging-backup-helm      # helm values of the release at backup time
RUN_CM=imaging-backup-run            # run in progress (operation, id, step), used by --resume
PENDING_TIMEOUT=${PENDING_TIMEOUT:-900}
JOB_DEADLINE=${JOB_DEADLINE:-172800}  # maximum duration of a Job, in seconds (--job-timeout)
# Timeout of each kubectl request of the polling loops: a request hung by a network glitch
# is abandoned and retried at the next iteration, instead of blocking the script
REQUEST_TIMEOUT=${REQUEST_TIMEOUT:-60s}
POSTGRES_STS=console-postgres
NEO4J_STS=viewer-neo4j-core
ANALYSIS_STS=console-analysis-node-core
AUTOSCALER_DEPLOY=console-analysis-node-autoscaler
SHARED_PVC=pvc-shared-datadir
# Paths of the Neo4j volume not copied by a physical backup: logs and ETL CSV archive (as in
# the logical mode, which only dumps the databases)
NEO4J_EXCLUDES=$'logs\ncsvarchive\n'
# Default parent folder of the Job logs: the temporary folder of the user (TMPDIR on Linux
# and macOS, the Windows %TEMP% under Git Bash), never the folder of the scripts
LOG_BASE=${TMPDIR:-/tmp}; LOG_BASE=${LOG_BASE%/}

log()  { echo "[$(date +%H:%M:%S)] $*"; }
warn() { echo "[$(date +%H:%M:%S)] WARNING: $*" >&2; }
die()  {
    echo "[$(date +%H:%M:%S)] ERROR: $*" >&2
    # A recorded run (RUN_CM) can be finished once the cause is fixed
    [ -n "${RUN_OP:-}" ] && echo "The $RUN_OP is recorded: once the cause is fixed, finish it with: $(run_script "$RUN_OP") $NAMESPACE$(ctx_opt) --resume" >&2
    exit 1
}
# ---------------------------------------------------------------- reconnection
# Once the script has reached the cluster (RECONNECT=1, set after the namespace check),
# a request that fails because the cluster cannot be reached (network cut, VPN down,
# API server restarting...) or because the credentials are rejected (expired session)
# is retried every RECONNECT_DELAY seconds, without limit, until it succeeds: the
# script then goes on where it was. The Jobs keep running in the cluster meanwhile.
# Any other error (NotFound, Forbidden, invalid object...) is returned at once.
RECONNECT=0
RECONNECT_DELAY=${RECONNECT_DELAY:-10}
CONNECTION_ERROR='Unable to connect to the server|dial tcp|connection refused|connection reset|i/o timeout|TLS handshake timeout|no such host|network is unreachable|no route to host|context deadline exceeded|Client\.Timeout exceeded|request canceled|http2: client connection lost|unexpected EOF|: EOF|server is currently unable to handle the request|Service Unavailable|Bad Gateway|Gateway Timeout|etcdserver: request timed out|unable to return a response in the time allotted|Timeout: request did not complete|forcibly closed|connectex|wsarecv|wsasend|broken pipe|Kubernetes cluster unreachable'
AUTH_ERROR='Unauthorized|You must be logged in to the server|token has expired|asked for the client to provide credentials'
# Messages of cluster_call go to the original stderr (fd 3): the calls are often
# made in $(...) with 2>/dev/null, which must not hide them
exec 3>&2

# duration_since <epoch>: "45s" or "12 min"
duration_since() { local d=$(( $(date +%s) - $1 )); if [ "$d" -lt 120 ]; then echo "${d}s"; else echo "$(( d / 60 )) min"; fi; }

kc()      { cluster_call "$KC_BIN" "$@"; }
helm_rc() { cluster_call helm "$@"; }

# cluster_call <bin> <args>: runs the command like itself (stdout, stderr, exit code),
# retrying while the cluster cannot be reached. Standard input (apply -f -) is read
# once and given again to every attempt.
cluster_call() {
    local bin=$1; shift
    local args=("$@") a verb='' skip=0 has_stdin=0 stdin_data='' out code errf kind first
    local lost=0 next_msg=0 now
    for a in "${args[@]}"; do [ "$a" = "-" ] && has_stdin=1; done
    if [ "$has_stdin" = 1 ]; then stdin_data=$(cat; printf x); stdin_data=${stdin_data%x}; fi
    # A request without timeout could hang on a half-open connection: short kubectl
    # requests get REQUEST_TIMEOUT, so that a cut is detected and retried
    if [ "$bin" = "$KC_BIN" ] && [[ " ${args[*]} " != *" --request-timeout"* ]]; then
        for a in "${args[@]}"; do
            if [ "$skip" = 1 ]; then skip=0; continue; fi
            case $a in
            -n|--namespace|--context|--kubeconfig) skip=1 ;;
            -*) ;;
            *) verb=$a; break ;;
            esac
        done
        case $verb in
        ''|rollout|wait|logs|delete|exec|attach|port-forward) ;;
        *) args=(--request-timeout="$REQUEST_TIMEOUT" "${args[@]}") ;;
        esac
    fi
    # The cluster of the run, whatever the current context of the kubeconfig has become
    if [ -n "$KUBE_CONTEXT" ]; then
        if [ "$bin" = "$KC_BIN" ]; then
            [[ " ${args[*]} " == *" --context"* ]] || args=(--context="$KUBE_CONTEXT" "${args[@]}")
        elif [ "$bin" = helm ]; then
            args=(--kube-context="$KUBE_CONTEXT" "${args[@]}")
        fi
    fi
    errf=$(mktemp)
    while :; do
        if [ "$has_stdin" = 1 ]; then
            out=$(printf '%s' "$stdin_data" | "$bin" "${args[@]}" 2>"$errf"; c=$?; printf x; exit $c); code=$?
        else
            out=$("$bin" "${args[@]}" 2>"$errf"; c=$?; printf x; exit $c); code=$?
        fi
        out=${out%x}
        kind=''
        if [ "$code" -ne 0 ] && [ "${RECONNECT:-0}" = 1 ]; then
            if grep -Eiq "$CONNECTION_ERROR" "$errf"; then kind=network
            elif grep -Eiq "$AUTH_ERROR" "$errf"; then kind=auth
            fi
        fi
        if [ -z "$kind" ]; then
            [ "$lost" -gt 0 ] && echo "[$(date +%H:%M:%S)] Connection to the cluster restored (lost for $(duration_since "$lost")): going on" >&3
            cat "$errf" >&2; rm -f "$errf"
            printf '%s' "$out"
            return "$code"
        fi
        now=$(date +%s)
        first=$(grep -v '^[[:space:]]*$' "$errf" | tail -1)
        if [ "$lost" = 0 ]; then
            lost=$now; next_msg=$(( now + 300 ))
            local resume=''
            [ -n "${RUN_OP:-}" ] && resume="; finish later with: $(run_script "$RUN_OP") $NAMESPACE$(ctx_opt) --resume"
            if [ "$kind" = network ]; then
                echo "[$(date +%H:%M:%S)] WARNING: connection to the cluster lost ($first): retrying every ${RECONNECT_DELAY}s until it is restored. The Jobs keep running in the cluster. Ctrl+C to stop$resume" >&3
            else
                echo "[$(date +%H:%M:%S)] WARNING: the cluster rejects the credentials ($first): log in again (kubectl / oc login) in another terminal, the script goes on by itself. Ctrl+C to stop$resume" >&3
            fi
        elif [ "$now" -ge "$next_msg" ]; then
            next_msg=$(( now + 300 ))
            echo "[$(date +%H:%M:%S)] WARNING: still no access to the cluster for $(duration_since "$lost") ($first): retrying..." >&3
        fi
        sleep "$RECONNECT_DELAY"
    done
}

# pin_context [quiet]: fixes the cluster of the run (KUBE_CONTEXT): the context given with
# --context, otherwise the current context of the kubeconfig at launch
pin_context() {
    if [ -z "$KUBE_CONTEXT" ]; then
        KUBE_CONTEXT=$("$KC_BIN" config current-context 2>/dev/null | tr -d '\r')
        [ -n "$KUBE_CONTEXT" ] || die "no current context in the kubeconfig: give the cluster with --context NAME"
    fi
    "$KC_BIN" config get-contexts -o name 2>/dev/null | tr -d '\r' | grep -qxF -- "$KUBE_CONTEXT" ||
        die "kubectl context '$KUBE_CONTEXT' not found in the kubeconfig (kubectl config get-contexts)"
    [ "${1:-}" = quiet ] || log "Cluster: kubectl context '$KUBE_CONTEXT', kept for the whole run (even if the current context changes)"
}
# ctx_opt: " --context <name>", to repeat in the commands suggested to the user
ctx_opt() { [ -n "$KUBE_CONTEXT" ] && printf ' --context %s' "$KUBE_CONTEXT"; }

k()    { $KC -n "$NAMESPACE" "$@"; }
kp()   { $KC -n "$NAMESPACE" --request-timeout="$REQUEST_TIMEOUT" "$@"; }   # requests of the polling loops
# Pods that may still use a volume: terminated pods (Succeeded/Failed, e.g. a pod
# killed by a node restart) are never deleted by a scale-down and hold no volume
ACTIVE_PODS='status.phase!=Succeeded,status.phase!=Failed'

# to_seconds <duration>: 90m, 48h, 3d, 3600s, or a number of hours; empty if invalid
to_seconds() {
    [[ "$1" =~ ^([0-9]+)([smhd]?)$ ]] || return 0
    local n=${BASH_REMATCH[1]}
    case ${BASH_REMATCH[2]} in
    s) echo "$n" ;;
    m) echo $(( n * 60 )) ;;
    d) echo $(( n * 86400 )) ;;
    *) echo $(( n * 3600 )) ;;
    esac
}
# set_job_timeout <duration>: JOB_DEADLINE from the --job-timeout option
set_job_timeout() {
    local s
    s=$(to_seconds "$1")
    [ -n "$s" ] && [ "$s" -ge 600 ] || die "invalid --job-timeout '$1' (examples: 72h, 3d, 90m; minimum 10m)"
    JOB_DEADLINE=$s
}
banner() { echo; echo "========================================================================="; echo "$*"; echo "========================================================================="; }

exists() { k get "$1" "$2" >/dev/null 2>&1; }

# ---------------------------------------------------------------- workloads

KRUISE=""; OPENSHIFT=false
# Also detects OpenShift (security context constraints), see set_job_ids
detect_kruise() {
    if $KC api-resources --api-group=apps.kruise.io -o name 2>/dev/null | grep -q '^statefulsets.apps.kruise.io$'; then
        KRUISE=statefulsets.apps.kruise.io
    fi
    if $KC api-resources --api-group=security.openshift.io -o name 2>/dev/null | grep -q '^securitycontextconstraints'; then
        OPENSHIFT=true
    fi
}

# Every Imaging Deployment / StatefulSet of the namespace, as <resource>/<name>
list_workloads() {
    k get deployments.apps,statefulsets.apps -l app=castimaging -o name
    [ -n "$KRUISE" ] && k get "$KRUISE" -l app=castimaging -o name 2>/dev/null
    return 0
}

# Resource of a StatefulSet by name (standard or OpenKruise), empty if absent
sts_resource() {
    if exists statefulsets.apps "$1"; then echo "statefulset.apps/$1"
    elif [ -n "$KRUISE" ] && exists "$KRUISE" "$1"; then echo "statefulset.apps.kruise.io/$1"
    fi
}

selector_of() {
    k get "$1" -o go-template='{{range $k, $v := .spec.selector.matchLabels}}{{$k}}={{$v}},{{end}}' | sed 's/,$//'
}

# Records the replicas of every workload in STATE_CM, unless a previous run
# already did it (the instance is then still scaled down and the recorded
# values are the right ones)
record_replicas() {
    if exists configmap "$STATE_CM"; then
        log "Replicas already recorded in configmap $STATE_CM (instance stopped by an earlier run): kept"
        return
    fi
    local tmp res n
    tmp=$(mktemp)
    for res in $(list_workloads); do
        n=$(k get "$res" -o jsonpath='{.spec.replicas}')
        echo "$res ${n:-1}" >> "$tmp"
    done
    k create configmap "$STATE_CM" --from-file=replicas="$tmp" >/dev/null
    k label configmap "$STATE_CM" app.kubernetes.io/part-of=$PART_OF >/dev/null
    rm -f "$tmp"
    log "Replicas recorded in configmap $STATE_CM"
}

# scale_down <name to keep running>...: scales every workload to 0 except the ones given,
# then waits until their pods are gone (the volumes must be released for the Jobs)
scale_down() {
    local keep=" $* " res name sel
    if exists deployment "$AUTOSCALER_DEPLOY"; then
        k scale deployment "$AUTOSCALER_DEPLOY" --replicas=0 >/dev/null
    fi
    local stopped=()
    for res in $(list_workloads); do
        name=${res#*/}
        [[ "$keep" == *" $name "* ]] && continue
        k scale "$res" --replicas=0 >/dev/null || die "cannot scale $res down"
        stopped+=("$res")
    done
    log "Waiting for the pods to stop..."
    local deadline=$(( $(date +%s) + 900 ))
    for res in "${stopped[@]}"; do
        sel=$(selector_of "$res")
        [ -n "$sel" ] || continue
        while :; do
            # A failed request (timeout) is retried: it must not be taken for "no pod left"
            out=$(kp get pods -l "$sel" --field-selector "$ACTIVE_PODS" -o name 2>/dev/null) && [ -z "$out" ] && break
            [ "$(date +%s)" -lt "$deadline" ] || die "pods of $res still running after 15 min"
            sleep 5
        done
    done
    # Safety net: no pod of the instance may run besides the kept one, whatever started it
    # (analysis pods of the autoscaler, ArgoCD self-heal...), or the backup would be taken hot
    local left out keep_re='^$'
    [ -n "$*" ] && keep_re="^pod/$1-[0-9]+\$"
    while :; do
        left="(request failed) "
        if out=$(kp get pods -l app=castimaging --field-selector "$ACTIVE_PODS" -o name 2>/dev/null); then
            left=$(echo "$out" | grep -Ev "$keep_re" | tr '\n' ' ')
            [ -z "${left// /}" ] && break
        fi
        [ "$(date +%s)" -lt "$deadline" ] || die "pods of the instance still running after 15 min: $left(ArgoCD automated sync still enabled?)"
        sleep 5
    done
    [ ${#stopped[@]} -gt 0 ] || die "no workload of the instance found (label app=castimaging)"
    log "Stopped: ${#stopped[@]} workload(s)$( [ -n "$*" ] && echo ", still running: $*")"
}

# The postgres Jobs connect to console-postgres: if it is stopped (0 replicas), it is
# started for the duration of the run; scale_up_recorded puts its recorded replicas back
ensure_postgres_running() {
    local n
    n=$(k get statefulsets.apps $POSTGRES_STS -o jsonpath='{.spec.replicas}')
    if [ "$n" = "0" ]; then
        log "$POSTGRES_STS is stopped: starting it for the duration of the run"
        k scale statefulsets.apps $POSTGRES_STS --replicas=1 >/dev/null || die "cannot start $POSTGRES_STS"
    fi
    k rollout status statefulsets.apps/$POSTGRES_STS --timeout=600s >/dev/null || die "$POSTGRES_STS is not ready"
}

# Scales every workload back to the replicas recorded in STATE_CM, then removes it
scale_up_recorded() {
    exists configmap "$STATE_CM" || { warn "no replicas recorded (configmap $STATE_CM): nothing to scale up"; return 0; }
    local data res n
    data=$(k get configmap "$STATE_CM" -o jsonpath='{.data.replicas}')
    # Databases first, the analysis node autoscaler last
    for res in $(echo "$data" | awk '{print $1}' | grep 'statefulset' ; echo "$data" | awk '{print $1}' | grep -v 'statefulset' | grep -v "/$AUTOSCALER_DEPLOY\$"; echo "$data" | awk '{print $1}' | grep "/$AUTOSCALER_DEPLOY\$"); do
        n=$(echo "$data" | awk -v r="$res" '$1 == r {print $2}')
        k scale "$res" --replicas="$n" >/dev/null 2>&1 || warn "cannot scale $res to $n"
    done
    k delete configmap "$STATE_CM" >/dev/null
    log "Workloads scaled back to their recorded replicas: the instance is starting, it takes a few minutes before it is available"
}

# ---------------------------------------------------------------- ArgoCD
# With ArgoCD automated sync (selfHeal), the workloads scaled down by the scripts
# would be scaled back up within seconds, while the Jobs use their volumes. The
# scripts do not access ArgoCD: they only detect that the instance is managed by
# an ArgoCD Application (tracking annotation or label of its workloads) and ask
# the user to disable its automated sync before going on.

ARGOCD_APP=""
detect_argocd() {
    local res v
    ARGOCD_APP=""
    res=$(sts_resource $POSTGRES_STS); [ -n "$res" ] || res=$(sts_resource $NEO4J_STS)
    [ -n "$res" ] || res=$(sts_resource $ANALYSIS_STS)
    [ -n "$res" ] || return 0
    # annotation tracking (default since Argo CD 3): <app>:<group>/<kind>:<namespace>/<name>
    # label tracking: app.kubernetes.io/instance=<app> (not set by the Imaging chart itself)
    v=$(k get "$res" -o jsonpath='{.metadata.annotations.argocd\.argoproj\.io/tracking-id}' 2>/dev/null)
    v=${v%%:*}
    [ -n "$v" ] || v=$(k get "$res" -o jsonpath='{.metadata.labels.app\.kubernetes\.io/instance}' 2>/dev/null)
    ARGOCD_APP=${v#*_}
    return 0
}

# argocd_check <operation>: pauses until the user confirms that the automated sync of
# the Application is disabled. Without a terminal (or with --yes), the confirmation is
# given beforehand with --argocd-sync-disabled.
argocd_check() {
    detect_argocd
    [ -n "$ARGOCD_APP" ] || return 0
    banner "ArgoCD"
    echo "This instance is managed by the ArgoCD application '$ARGOCD_APP'."
    echo "Its workloads are stopped during the $1: with automated sync (selfHeal), ArgoCD would"
    echo "restart them while the Jobs use their volumes."
    echo "DISABLE THE AUTOMATED SYNC OF '$ARGOCD_APP' before going on (and of its parent"
    echo "application with an app of apps). Enable it again once the instance is restarted."
    if [ "${ARGOCD_SYNC_DISABLED:-false}" = "true" ]; then
        log "Automated sync disabled (--argocd-sync-disabled)"
        return 0
    fi
    if [ "${ASSUME_YES:-false}" = "true" ] || [ ! -t 0 ]; then
        die "ArgoCD application '$ARGOCD_APP': disable its automated sync, then run again with --argocd-sync-disabled"
    fi
    local answer
    read -r -p "Type DISABLED once the automated sync is disabled (anything else cancels): " answer
    [ "$answer" = "DISABLED" ] || { echo "Cancelled."; exit 0; }
}

argocd_reminder() {
    [ -n "$ARGOCD_APP" ] || return 0
    echo "ArgoCD: enable the automated sync of application '$ARGOCD_APP' again once the instance has been restarted (no need to wait for its pods to be ready)."
}

# ---------------------------------------------------------------- run state (--resume)
# A run records its progress in RUN_CM from the moment it modifies the instance, so
# that a run interrupted on the client side (lost connection, closed terminal) can be
# finished with --resume. The Jobs keep running in the cluster meanwhile.
#   operation  backup | restore
#   run_id     id of the run (the backup id for a backup); the Jobs carry it as a label
#   step       stopping -> jobs -> finishing (RUN_CM is deleted at the end of the run)
#   + the settings of the run needed to finish it

run_get() { k get configmap "$RUN_CM" -o jsonpath="{.data.$1}" 2>/dev/null; }

# run_start <operation> <key=value>...
run_start() {
    local op=$1 kv; shift
    local args=(--from-literal=operation="$op" --from-literal=run_id="$RUN_ID" --from-literal=step=stopping
                --from-literal=started="$(date -u +%Y-%m-%dT%H:%M:%SZ)" --from-literal=kube_context="$KUBE_CONTEXT")
    for kv in "$@"; do args+=(--from-literal="$kv"); done
    k create configmap "$RUN_CM" "${args[@]}" >/dev/null || die "cannot create configmap $RUN_CM"
    k label configmap "$RUN_CM" app.kubernetes.io/part-of=$PART_OF >/dev/null
    RUN_OP=$op
}

run_step() {
    k patch configmap "$RUN_CM" --type merge -p "{\"data\":{\"step\":\"$1\"}}" >/dev/null \
        || warn "cannot record step $1 in configmap $RUN_CM"
}

run_end() { k delete configmap "$RUN_CM" --ignore-not-found >/dev/null; RUN_OP=""; }

run_script() { [ "$1" = backup ] && echo InClusterBackup.sh || echo InClusterRestore.sh; }

# A new run is refused while an interrupted one is recorded
check_no_interrupted_run() {
    exists configmap "$RUN_CM" || return 0
    local op
    op=$(run_get operation)
    die "an interrupted $op was found ($(run_get run_id), step $(run_get step), started $(run_get started)). Finish it with: $(run_script "$op") $NAMESPACE$(ctx_opt) --resume (or abandon it, restarting the instance as is, with --scale-up)"
}

# --scale-up: abandons an interrupted run and restarts the instance, once no Job runs
scale_up_only() {
    local active
    active=$(k get jobs -l app.kubernetes.io/part-of=$PART_OF -o jsonpath='{range .items[?(@.status.active)]}{.metadata.name} {end}')
    [ -z "$active" ] || die "Jobs still running: $active. Wait for them (or finish the run with --resume), or delete them first"
    exists configmap "$RUN_CM" && warn "interrupted $(run_get operation) $(run_get run_id) abandoned"
    run_end
    scale_up_recorded
    detect_argocd
    argocd_reminder
}

# ---------------------------------------------------------------- Job rendering

# Scheduling of a Job pod copied from a workload of the instance (taints and
# node pools), so that it runs on the same nodes and can attach its volumes
sched_yaml() {
    local res=$1 v
    v=$(k get "$res" -o jsonpath='{.spec.template.spec.tolerations}');       [ -n "$v" ] && echo "      tolerations: $v"
    v=$(k get "$res" -o jsonpath='{.spec.template.spec.nodeSelector}');      [ -n "$v" ] && echo "      nodeSelector: $v"
    v=$(k get "$res" -o jsonpath='{.spec.template.spec.affinity.nodeAffinity}'); [ -n "$v" ] && echo "      affinity: {\"nodeAffinity\": $v}"
    v=$(k get "$res" -o jsonpath='{.spec.template.spec.imagePullSecrets}'); [ -n "$v" ] && echo "      imagePullSecrets: $v"
    v=$(k get "$res" -o jsonpath='{.spec.template.spec.serviceAccountName}'); [ -n "$v" ] && echo "      serviceAccountName: $v"
    return 0
}

# Sets J_UID / J_GID / J_FSGROUP from the workload whose data the Job reads, so that
# the Job runs with the same ids as the workload: same file ownership (the files it
# restores get the owner the workload expects), and accepted by the same policies. The
# container securityContext overrides the pod one.
# - Plain Kubernetes: ids not set by the workload default to the ids of its image.
# - OpenShift: the chart sets no ids by default; the SCC (restricted-v2) assigns them to
#   every pod from the range of the namespace, and refuses a pod asking for ids outside it.
#   Ids not set by the workload are then left unset (empty) for the Job too: it runs with
#   the service account of the workload, so the SCC assigns it the same ids. No runAsGroup
#   either: the primary group stays the root group, which some images need.
# Usage: set_job_ids <workload> <default uid> <default fsGroup>
set_job_ids() {
    local res=$1 uid='' gid='' fsg=''
    if [ -n "$res" ]; then
        uid=$(k get "$res" -o jsonpath='{.spec.template.spec.containers[0].securityContext.runAsUser}')
        [ -n "$uid" ] || uid=$(k get "$res" -o jsonpath='{.spec.template.spec.securityContext.runAsUser}')
        gid=$(k get "$res" -o jsonpath='{.spec.template.spec.containers[0].securityContext.runAsGroup}')
        [ -n "$gid" ] || gid=$(k get "$res" -o jsonpath='{.spec.template.spec.securityContext.runAsGroup}')
        fsg=$(k get "$res" -o jsonpath='{.spec.template.spec.securityContext.fsGroup}')
    fi
    if [ "$OPENSHIFT" = "true" ]; then
        J_UID=$uid; J_FSGROUP=$fsg; J_GID=$gid
    else
        J_UID=${uid:-$2}; J_FSGROUP=${fsg:-$3}; J_GID=${gid:-$J_FSGROUP}
    fi
}

# Renders and creates a Job from the J_* variables
create_job() {
    local sched selinux
    sched=$(sched_yaml "$J_SCHED_FROM")
    # SELinux level shared by the pods of the shared volume (SharedVolumeSELinuxLevel)
    selinux=$(k get "$J_SCHED_FROM" -o jsonpath='{.spec.template.spec.securityContext.seLinuxOptions}')
    k delete job "$J_NAME" --ignore-not-found --wait=true >/dev/null
    cat <<EOF | k apply -f - >/dev/null || die "cannot create Job $J_NAME"
apiVersion: batch/v1
kind: Job
metadata:
  name: $J_NAME
  labels:
    app.kubernetes.io/part-of: $PART_OF
    imaging-backup/component: $J_COMPONENT
    imaging-backup/run-id: "${RUN_ID:-none}"
spec:
  backoffLimit: 0
  activeDeadlineSeconds: $JOB_DEADLINE
  template:
    metadata:
      labels:
        app.kubernetes.io/part-of: $PART_OF
        imaging-backup/component: $J_COMPONENT
        console.network/aip-network: "true"
      annotations:
        sidecar.istio.io/inject: "false"
        cluster-autoscaler.kubernetes.io/safe-to-evict: "false"
        karpenter.sh/do-not-disrupt: "true"
    spec:
      restartPolicy: Never
$sched
      securityContext:
        runAsNonRoot: true
$( [ -n "$J_UID" ] && echo "        runAsUser: $J_UID")
$( [ -n "$J_GID" ] && echo "        runAsGroup: $J_GID")
$( [ -n "$J_FSGROUP" ] && echo "        fsGroup: $J_FSGROUP")
        fsGroupChangePolicy: OnRootMismatch
        seccompProfile: {type: RuntimeDefault}
$( [ -n "$selinux" ] && echo "        seLinuxOptions: $selinux")
      containers:
        - name: $J_COMPONENT
          image: $J_IMAGE
          imagePullPolicy: IfNotPresent
          command: ["/bin/bash", "/scripts/$J_SCRIPT"]
          env:
            - {name: COMPONENT, value: "$J_COMPONENT"}
            - {name: IMAGE, value: "$J_IMAGE"}
            - {name: BACKUP_ID, value: "${BACKUP_ID:-}"}
            - {name: EXPECTED_BACKUP_ID, value: "${BACKUP_ID:-}"}
            - {name: MODE, value: "${J_MODE:-}"}
            - {name: FORCE, value: "${FORCE:-false}"}
            - {name: SKIP_SPACE_CHECK, value: "${SKIP_SPACE_CHECK:-false}"}
            - {name: VERIFY_LEVEL, value: "${J_VERIFY_LEVEL:-light}"}
$J_ENV
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: [ALL]}
          resources:
            requests: {cpu: "$J_CPU_REQ", memory: "$J_MEM_REQ"}
            limits: {cpu: "$J_CPU_LIM", memory: "$J_MEM_LIM"}
          volumeMounts:
            - {name: scripts, mountPath: /scripts, readOnly: true}
            - {name: tmp, mountPath: /tmp}
            - {name: backup, mountPath: /backup, readOnly: ${J_BACKUP_RO:-false}}
$J_MOUNTS
      volumes:
        - name: scripts
          configMap: {name: $SCRIPTS_CM}
        - name: tmp
          emptyDir: {}
        - name: backup
          persistentVolumeClaim: {claimName: imaging-backup-$J_COMPONENT, readOnly: ${J_BACKUP_RO:-false}}
$J_VOLUMES
EOF
}

# Creates the Job defined by define_job, unless this run already created it
# (--resume): it is then attached to, whatever its state; except a Job that never
# created a pod (e.g. refused by an admission policy), which has done nothing and
# is created again from the current definition
start_job() {
    if [ "$(k get job "$J_NAME" -o jsonpath='{.metadata.labels.imaging-backup/run-id}' 2>/dev/null)" = "$RUN_ID" ]; then
        local pods st
        pods=$(k get pods -l job-name="$J_NAME" -o name 2>/dev/null)
        st=$(k get job "$J_NAME" -o jsonpath='{range .status.conditions[?(@.status=="True")]}{.type} {end}' 2>/dev/null)
        if [ -n "$pods" ] || [ -n "${st// /}" ]; then
            log "Job $J_NAME already started by this run: attached"
            return 0
        fi
        log "Job $J_NAME of this run never started a pod: created again"
    fi
    create_job
    log "Job $J_NAME started ($J_IMAGE)"
}

# Uploads lib/jobs as configmap SCRIPTS_CM (CRLF removed for Windows checkouts)
create_scripts_cm() {
    local src=$1 tmp f
    tmp=$(mktemp -d)
    for f in "$src"/*.sh; do sed 's/\r$//' "$f" > "$tmp/$(basename "$f")"; done
    k create configmap "$SCRIPTS_CM" --from-file="$tmp" --dry-run=client -o yaml | k apply -f - >/dev/null \
        || die "cannot create configmap $SCRIPTS_CM"
    k label configmap "$SCRIPTS_CM" app.kubernetes.io/part-of=$PART_OF --overwrite >/dev/null
    rm -rf "$tmp"
}

# ---------------------------------------------------------------- components
# A component is one data volume of the instance with its own backup volume
# imaging-backup-<component>: postgres, neo4j, shared, castdir-<ordinal>.
# The databases are backed up in one of two modes (DB_MODE, recorded in INFO_CM as db_mode):
#   logical (default): pg_dump / neo4j-admin database dump, restored with pg_restore /
#             neo4j-admin database load. Smaller backup, the postgres server keeps running
#             during the backup, but the restore rebuilds every index (long on large databases).
#             Backups made before db_mode existed are logical.
#   physical (--physical): cold copy of their data volume, the databases being stopped, by the
#             same Jobs as the file volumes. The restore puts the data files back as they
#             were: no index to rebuild, it runs at the speed of the disks. Readable only by
#             the same major version of postgres / Neo4j, which the restore checks (images).

# Images used by the Jobs, taken from the running instance
detect_images() {
    local an
    an=$(sts_resource $ANALYSIS_STS)
    if [ -z "${INIT_UTIL_IMAGE:-}" ] && [ -n "$an" ]; then
        INIT_UTIL_IMAGE=$(k get "$an" -o jsonpath='{.spec.template.spec.initContainers[*].image}' | tr ' ' '\n' | grep -m1 'init-util' || true)
    fi
    if [ -z "${INIT_UTIL_IMAGE:-}" ]; then
        INIT_UTIL_IMAGE=$(k get deployments.apps -l app=castimaging -o jsonpath='{.items[*].spec.template.spec.initContainers[*].image}' | tr ' ' '\n' | grep -m1 'init-util' || true)
    fi
    NEO4J_IMAGE=""
    exists statefulsets.apps $NEO4J_STS && NEO4J_IMAGE=$(k get statefulsets.apps $NEO4J_STS -o jsonpath='{.spec.template.spec.containers[0].image}')
    POSTGRES_IMAGE=""
    exists statefulsets.apps $POSTGRES_STS && POSTGRES_IMAGE=$(k get statefulsets.apps $POSTGRES_STS -o jsonpath='{.spec.template.spec.containers[0].image}')
    ANALYSIS_IMAGE=""
    [ -n "$an" ] && ANALYSIS_IMAGE=$(k get "$an" -o jsonpath='{.spec.template.spec.containers[0].image}')
    return 0
}

# Ordinals of the analysis node CAST directory volumes (castdir-console-analysis-node-core-<n>)
castdir_ordinals() {
    k get pvc -o name | sed -n "s#^persistentvolumeclaim/castdir-$ANALYSIS_STS-\([0-9][0-9]*\)\$#\1#p" | sort -n
}

# Sets the J_* variables of the Job <phase> (backup | check | verify | restore | report) of <component>
define_job() {
    local phase=$1 comp=$2
    J_COMPONENT=$comp
    J_NAME="imaging-$phase-$comp"
    J_MODE=$phase
    J_ENV=""; J_MOUNTS=""; J_VOLUMES=""; J_VERIFY_LEVEL=light
    local ro="true"; [ "$phase" = "restore" ] && ro="false"
    # In physical mode the databases are copied like the file volumes
    local kind=$comp
    case $comp in postgres|neo4j) [ "${DB_MODE:-logical}" = "physical" ] && kind=files ;; esac
    case $kind in
    postgres)
        local secret key port
        secret=$(k get statefulsets.apps $POSTGRES_STS -o jsonpath='{.spec.template.spec.containers[0].env[?(@.name=="POSTGRES_PASSWORD")].valueFrom.secretKeyRef.name}')
        key=$(k get statefulsets.apps $POSTGRES_STS -o jsonpath='{.spec.template.spec.containers[0].env[?(@.name=="POSTGRES_PASSWORD")].valueFrom.secretKeyRef.key}')
        port=$(k get service $POSTGRES_STS -o jsonpath='{.spec.ports[0].port}')
        # The postgres image itself: pg_dump / pg_restore always match the server major version
        # (a pg_dump older than the server refuses to run).
        J_IMAGE=${PG_IMAGE:-$POSTGRES_IMAGE}
        J_SCRIPT=pg-$( [ "$phase" = "backup" ] && echo backup || echo restore ).sh
        J_SCHED_FROM=statefulset.apps/$POSTGRES_STS
        set_job_ids "$J_SCHED_FROM" 10001 10001
        J_CPU_REQ=500m; J_CPU_LIM=$PG_JOBS; J_MEM_REQ=512Mi; J_MEM_LIM=4Gi   # pg_dump/pg_restore keep every object of the catalog in memory
        J_ENV="            - {name: PGHOST, value: \"$POSTGRES_STS\"}
            - {name: PGPORT, value: \"${port:-2285}\"}
            - {name: PGUSER, value: \"postgres\"}
            - {name: PGPASSWORD, valueFrom: {secretKeyRef: {name: \"${secret:-imaging-pwd-sec}\", key: \"${key:-postgres-db-password}\"}}}
            - {name: PG_JOBS, value: \"$PG_JOBS\"}
            - {name: PG_COMPRESS, value: \"$PG_COMPRESS\"}"
        ;;
    neo4j)
        J_IMAGE=$NEO4J_IMAGE
        J_SCRIPT=neo4j-$( [ "$phase" = "backup" ] && echo backup || echo restore ).sh
        J_SCHED_FROM=statefulset.apps/$NEO4J_STS
        set_job_ids "$J_SCHED_FROM" 7474 7474
        J_CPU_REQ=1; J_CPU_LIM=2; J_MEM_REQ=2Gi; J_MEM_LIM=4Gi
        J_ENV="            - {name: HEAP_SIZE, value: \"2g\"}"
        # The store is mounted read-write even for the backup: neo4j-admin locks it.
        # verify only needs the image (Neo4j version check), not the store.
        if [ "$phase" != "verify" ]; then
            # The store is always seen at /var/lib/neo4j/config/neo4j5_data. The Kubernetes
            # chart mounts the subPath neo4jdata there; the OpenShift chart mounts it on
            # /var/lib/neo4j, the store being then in neo4jdata/config/neo4j5_data
            local store=/var/lib/neo4j/config/neo4j5_data sub=neo4jdata m
            m=$(k get "$J_SCHED_FROM" -o jsonpath='{.spec.template.spec.containers[0].volumeMounts[?(@.subPath=="neo4jdata")].mountPath}' 2>/dev/null)
            m=${m%/}
            if [ -n "$m" ] && [ "$m" != "$store" ] && [[ "$store" == "$m/"* ]]; then sub="$sub${store#"$m"}"; fi
            J_MOUNTS="            - {name: neo4jdata, mountPath: $store, subPath: $sub}"
            J_VOLUMES="        - name: neo4jdata
          persistentVolumeClaim: {claimName: neo4jdata-$NEO4J_STS-0}"
        fi
        ;;
    files|shared|castdir-*)
        local pvc excl
        pvc=$(source_pvc "$comp")
        J_IMAGE=$INIT_UTIL_IMAGE
        J_SCRIPT=files-$( [ "$phase" = "backup" ] && echo backup || echo restore ).sh
        # The Job runs with the ids of the workload owning the volume: the files it restores
        # get the owner the workload expects (postgres refuses a data directory it does not own)
        case $comp in
        postgres) J_SCHED_FROM=statefulset.apps/$POSTGRES_STS; set_job_ids "$J_SCHED_FROM" 999 999; excl="" ;;
        neo4j)    J_SCHED_FROM=statefulset.apps/$NEO4J_STS;    set_job_ids "$J_SCHED_FROM" 7474 7474; excl=$NEO4J_EXCLUDES ;;
        shared)   J_SCHED_FROM=$(sts_resource $ANALYSIS_STS); set_job_ids "$J_SCHED_FROM" 10001 10001; excl=$SHARED_EXCLUDES ;;
        *)        J_SCHED_FROM=$(sts_resource $ANALYSIS_STS); set_job_ids "$J_SCHED_FROM" 10001 10001; excl=$CASTDIR_EXCLUDES ;;
        esac
        J_CPU_REQ=250m; J_CPU_LIM=2; J_MEM_REQ=256Mi; J_MEM_LIM=1Gi
        J_ENV="            - {name: EXCLUDES, value: \"$(printf '%s' "$excl" | sed 's/"/\\"/g' | awk 'BEGIN{ORS="\\n"} {print}')\"}"
        if [ "$phase" = "backup" ]; then
            J_MOUNTS="            - {name: data, mountPath: /source, readOnly: true}"
        elif [ "$phase" = "restore" ]; then
            J_MOUNTS="            - {name: data, mountPath: /target}"
        fi
        if [ "$phase" != "verify" ]; then
            J_VOLUMES="        - name: data
          persistentVolumeClaim: {claimName: $pvc, readOnly: $ro}"
        fi
        ;;
    *) die "unknown component $comp" ;;
    esac
    # verify runs while the instance is up: small requests so that it fits on a busy cluster
    if [ "$phase" = "verify" ]; then
        J_CPU_REQ=100m; J_MEM_REQ=256Mi
        [ "$kind" = "neo4j" ] && J_ENV="            - {name: HEAP_SIZE, value: \"256m\"}" && J_MEM_LIM=1Gi
    fi
    # report (InClusterBackupReport) and the post-backup check only use the backup
    # volume: init-util, small requests (the checksums use up to 2 CPUs)
    if [ "$phase" = "report" ] || [ "$phase" = "check" ]; then
        J_IMAGE=$INIT_UTIL_IMAGE; J_SCRIPT=$phase.sh; J_MOUNTS=""; J_VOLUMES=""
        J_ENV="            - {name: VERIFY, value: \"${VERIFY:-false}\"}"
        J_CPU_REQ=100m; J_CPU_LIM=2; J_MEM_REQ=128Mi; J_MEM_LIM=512Mi
    fi
    # The backup volume is only written by the backup
    J_BACKUP_RO=false; case $phase in verify|report) J_BACKUP_RO=true ;; esac
    [ -n "$J_IMAGE" ] || die "no image found for the $comp Job"
}

# Source volume of a component
source_pvc() {
    case $1 in
    postgres) echo db-data ;;
    neo4j) echo "neo4jdata-$NEO4J_STS-0" ;;
    shared) echo $SHARED_PVC ;;
    castdir-*) echo "castdir-$ANALYSIS_STS-${1#castdir-}" ;;
    esac
}

# ---------------------------------------------------------------- Job monitoring

# wait_jobs <job>...: waits for all the Jobs, saves their logs in LOG_DIR,
# returns 1 if any of them failed
wait_jobs() {
    local pending=("$@") failed=0 j st pod next_report=$(( $(date +%s) + 60 ))
    declare -A pending_since=()
    while [ ${#pending[@]} -gt 0 ]; do
        local still=()
        for j in "${pending[@]}"; do
            st=$(kp get job "$j" -o jsonpath='{range .status.conditions[?(@.status=="True")]}{.type} {end}' 2>/dev/null)
            if [[ " $st " == *" Complete "* ]]; then
                kp logs "job/$j" > "$LOG_DIR/$j.log" 2>&1 || true
                log "  $j: completed ($(grep -E 'Backup size|present with their size|Checksums OK|RESTORE COMPLETED|Report:' "$LOG_DIR/$j.log" | tail -1 | sed 's/^\[[^]]*\] \[[^]]*\] //'))"
                continue
            fi
            if [[ " $st " == *" Failed "* ]]; then
                kp logs "job/$j" > "$LOG_DIR/$j.log" 2>&1 || true
                log "  $j: FAILED, last lines of its log ($LOG_DIR/$j.log):"
                tail -15 "$LOG_DIR/$j.log" | sed 's/^/      /'
                failed=1
                continue
            fi
            # A pod that cannot be scheduled (volume zone, taints, resources) is reported instead of waiting forever
            pod=$(kp get pods -l job-name="$j" -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)
            if [ -n "$pod" ] && [ "$(kp get pod "$pod" -o jsonpath='{.status.conditions[?(@.type=="PodScheduled")].reason}')" = "Unschedulable" ]; then
                [ -n "${pending_since[$j]:-}" ] || pending_since[$j]=$(date +%s)
                if [ $(( $(date +%s) - pending_since[$j] )) -gt "$PENDING_TIMEOUT" ]; then
                    log "  $j: FAILED, its pod cannot be scheduled:"
                    k get pod "$pod" -o jsonpath='{.status.conditions[?(@.type=="PodScheduled")].message}' | sed 's/^/      /'; echo
                    k delete job "$j" --wait=false >/dev/null
                    failed=1
                    continue
                fi
            elif [ -z "$pod" ]; then
                # No pod: the Job controller may fail to create it (FailedCreate: SCC,
                # Pod Security admission, quota...). Reported instead of waiting forever
                local uid msg='' limit=$(( PENDING_TIMEOUT < 120 ? PENDING_TIMEOUT : 120 ))
                uid=$(kp get job "$j" -o jsonpath='{.metadata.uid}' 2>/dev/null)
                [ -n "$uid" ] && msg=$(kp get events --field-selector "involvedObject.uid=$uid,reason=FailedCreate" -o jsonpath='{.items[-1:].message}' 2>/dev/null)
                if [ -n "$msg" ]; then
                    [ -n "${pending_since[$j]:-}" ] || pending_since[$j]=$(date +%s)
                    if [ $(( $(date +%s) - pending_since[$j] )) -gt "$limit" ]; then
                        log "  $j: FAILED, its pod cannot be created:"
                        echo "      $msg"
                        k delete job "$j" --wait=false >/dev/null
                        failed=1
                        continue
                    fi
                fi
            else
                unset "pending_since[$j]"
            fi
            still+=("$j")
        done
        pending=("${still[@]}")
        if [ ${#pending[@]} -gt 0 ] && [ "$(date +%s)" -ge "$next_report" ]; then
            for j in "${pending[@]}"; do
                local last
                last=$(kp logs "job/$j" --tail=20 2>/dev/null | grep -v '^[[:space:]]*$' | tail -1 | sed 's/^\[[^]]*\] \[[^]]*\] //' | cut -c1-150)
                log "  $j: ${last:-starting...}"
            done
            next_report=$(( $(date +%s) + 60 ))
        fi
        [ ${#pending[@]} -gt 0 ] && sleep 10
    done
    return $failed
}

# Keeps the disk of a backup volume when its claim is deleted
# (PersistentVolumes are cluster-wide: with the rights of the namespace only, this is not
# possible; the volumes not kept are listed in NOT_RETAINED, for retain_reminder)
NOT_RETAINED=()
retain_pv() {
    local pv
    pv=$(k get pvc "$1" -o jsonpath='{.spec.volumeName}' 2>/dev/null)
    [ -n "$pv" ] || return 0
    [ "$($KC get pv "$pv" -o jsonpath='{.spec.persistentVolumeReclaimPolicy}' 2>/dev/null)" = "Retain" ] && return 0
    if ! $KC patch pv "$pv" -p '{"spec":{"persistentVolumeReclaimPolicy":"Retain"}}' >/dev/null 2>&1; then
        warn "cannot set reclaimPolicy=Retain on $pv (backup volume $1): the disk will be deleted with the claim"
        NOT_RETAINED+=("$pv")
    fi
}

# Kubernetes permission check: can_i <verb> <resource> (cluster-wide resources are
# checked as such; namespaced ones in the namespace)
can_i() {
    [ "$($KC -n "$NAMESPACE" auth can-i "$1" "$2" 2>/dev/null)" = "yes" ]
}

# Before the backup: warns when the backup volumes cannot be kept (reclaimPolicy=Retain)
retain_check() {
    can_i patch persistentvolumes && return 0
    echo
    warn "no permission on PersistentVolumes (cluster-wide): the backup volumes cannot be set to reclaimPolicy=Retain. They keep the reclaim policy of their storage class: if it is Delete, deleting a backup volume claim (or the namespace) also destroys the backup. A cluster administrator can keep them after the backup (the command is printed at the end), or provide a storage class with reclaimPolicy Retain (--storage-class)."
}

# After the backup: the command a cluster administrator runs to keep the backup volumes
retain_reminder() {
    [ ${#NOT_RETAINED[@]} -gt 0 ] || return 0
    echo
    echo "The backup volumes are NOT protected against the deletion of their claim (reclaimPolicy=Retain needs cluster-wide rights). To keep them, a cluster administrator runs:"
    local pv
    for pv in "${NOT_RETAINED[@]}"; do
        echo "  kubectl patch pv $pv -p '{\"spec\":{\"persistentVolumeReclaimPolicy\":\"Retain\"}}'"
    done
}

info_value() {
    k get configmap "$INFO_CM" -o jsonpath="{.data.$1}" 2>/dev/null
}

# ---------------------------------------------------------------- volume sizes

# to_bytes <quantity>: Kubernetes quantity (300Gi, 1.5Ti, 500G...) in bytes, -1 if invalid
to_bytes() {
    echo "$1" | awk '{
        if (!match($0, /^[0-9]+(\.[0-9]+)?/)) { print -1; exit }
        n = substr($0, 1, RLENGTH); u = substr($0, RLENGTH + 1)
        m["Ki"]=2^10; m["Mi"]=2^20; m["Gi"]=2^30; m["Ti"]=2^40; m["Pi"]=2^50
        m["k"]=1e3; m["M"]=1e6; m["G"]=1e9; m["T"]=1e12; m["P"]=1e15; m[""]=1
        if (!(u in m)) { print -1; exit }
        printf "%.0f\n", n * m[u] }'
}

# expand_pvc <pvc> <size>: grows a backup volume and waits until the storage has been
# expanded (the file system itself is grown when the Job mounts the volume, if needed)
expand_pvc() {
    local pvc=$1 size=$2 target cap cond deadline=$(( $(date +%s) + 600 ))
    target=$(to_bytes "$size")
    k patch pvc "$pvc" --type merge -p "{\"spec\":{\"resources\":{\"requests\":{\"storage\":\"$size\"}}}}" >/dev/null \
        || die "cannot expand $pvc to $size (does its storage class allow volume expansion?). The instance has not been stopped. Delete the backup volumes with InClusterBackupCleanup, then run the backup again: they are created with the requested size."
    log "$pvc: expansion to $size requested..."
    while :; do
        cap=$(kp get pvc "$pvc" -o jsonpath='{.status.capacity.storage}')
        cond=$(kp get pvc "$pvc" -o jsonpath='{.status.conditions[*].type}')
        if [ "$(to_bytes "$cap")" -ge "$target" ] || [[ " $cond " == *" FileSystemResizePending "* ]]; then
            log "$pvc expanded to $size"
            return 0
        fi
        [ "$(date +%s)" -lt "$deadline" ] || die "expansion of $pvc to $size not completed after 10 min (kubectl describe pvc $pvc -n $NAMESPACE)"
        sleep 5
    done
}
