# =========================================================================
# Functions shared by InClusterBackup.ps1 and InClusterRestore.ps1
# (dot-sourced), the Windows versions of InClusterBackup.sh and
# InClusterRestore.sh, started by the .bat files. Windows PowerShell 5.1
# or later. Only kubectl is required: every data transfer is done inside the
# cluster by Jobs, between the volumes of the instance and dedicated backup
# volumes. The Jobs run the same scripts (lib/jobs) as the bash
# version.
# Note: Windows PowerShell 5.1 strips double quotes from the arguments of
# native commands, so no argument given to kubectl contains any (jsonpath
# filters use single quotes, patches are passed in files).
# =========================================================================

$ErrorActionPreference = 'Continue'
# kubectl and helm are always called through Invoke-Kubectl / Invoke-Helm (& $KC, & $HELM),
# which wait for the connection to the cluster to come back (see Invoke-Cluster)
$KC_BIN = if ($env:KC) { $env:KC } else { 'kubectl' }
$KC = 'Invoke-Kubectl'
$HELM = 'Invoke-Helm'
# Cluster of the run: the kubectl context given with --context, otherwise the current context
# when the script starts (see Pin-Context). It is given explicitly to every kubectl / helm
# call: changing the current context during the run (kubectl config use-context, gcloud
# container clusters get-credentials...) has no effect on it.
$script:KUBE_CONTEXT = ''
$PART_OF = 'imaging-cluster-backup'
$INFO_CM = 'imaging-backup-info'          # description of the last backup
$STATE_CM = 'imaging-backup-state'        # replicas recorded before scaling the instance down
$SCRIPTS_CM = 'imaging-backup-scripts'    # scripts run by the Jobs (lib/jobs)
$HELM_SECRET = 'imaging-backup-helm'      # helm values of the release at backup time
$RUN_CM = 'imaging-backup-run'            # run in progress (operation, id, step), used by -Resume
$PENDING_TIMEOUT = if ($env:PENDING_TIMEOUT) { [int]$env:PENDING_TIMEOUT } else { 900 }
$JOB_DEADLINE = if ($env:JOB_DEADLINE) { [int]$env:JOB_DEADLINE } else { 172800 }   # maximum duration of a Job, in seconds (--job-timeout)
# Timeout of each kubectl request of the polling loops: a request hung by a network glitch
# is abandoned and retried at the next iteration, instead of blocking the script
$REQUEST_TIMEOUT = if ($env:REQUEST_TIMEOUT) { $env:REQUEST_TIMEOUT } else { '60s' }
$POSTGRES_STS = 'console-postgres'
$NEO4J_STS = 'viewer-neo4j-core'
$ANALYSIS_STS = 'console-analysis-node-core'
$AUTOSCALER_DEPLOY = 'console-analysis-node-autoscaler'
$SHARED_PVC = 'pvc-shared-datadir'
# Paths of the Neo4j volume not copied by a physical backup: logs and ETL CSV archive (as in
# the logical mode, which only dumps the databases)
$NEO4J_EXCLUDES = "logs`ncsvarchive`n"
# Default parent folder of the Job logs: the temporary folder of the user (%TEMP%), never the folder of the scripts
$LOG_BASE = [IO.Path]::GetTempPath().TrimEnd('\', '/')
$script:RUN_OP = ''
$script:RUN_ID = ''
$script:KRUISE = ''
$script:OPENSHIFT = $false
$script:ARGOCD_APP = ''
$UTF8 = New-Object System.Text.UTF8Encoding $false

function Log([string]$m)  { Write-Host "[$(Get-Date -Format HH:mm:ss)] $m" }
function Warn([string]$m) { Write-Host "[$(Get-Date -Format HH:mm:ss)] WARNING: $m" -ForegroundColor Yellow }
function Die([string]$m) {
    Write-Host "[$(Get-Date -Format HH:mm:ss)] ERROR: $m" -ForegroundColor Red
    # A recorded run (RUN_CM) can be finished once the cause is fixed
    if ($script:RUN_OP) { Write-Host "The $($script:RUN_OP) is recorded: once the cause is fixed, finish it with: $(Run-Script $script:RUN_OP) $NAMESPACE$(Ctx-Opt) --resume" -ForegroundColor Red }
    $script:EXITING = $true
    exit 1
}
function Banner([string]$m) {
    Write-Host ''
    Write-Host '========================================================================='
    Write-Host $m
    Write-Host '========================================================================='
}

# ---------------------------------------------------------------- reconnection
# Once the script has reached the cluster (RECONNECT, set after the namespace check),
# a request that fails because the cluster cannot be reached (network cut, VPN down,
# API server restarting...) or because the credentials are rejected (expired session)
# is retried every RECONNECT_DELAY seconds, without limit, until it succeeds: the
# script then goes on where it was. The Jobs keep running in the cluster meanwhile.
# Any other error (NotFound, Forbidden, invalid object...) is returned at once.
$script:RECONNECT = $false
$RECONNECT_DELAY = if ($env:RECONNECT_DELAY) { [int]$env:RECONNECT_DELAY } else { 10 }
$CONNECTION_ERROR = 'Unable to connect to the server|dial tcp|connection refused|connection reset|i/o timeout|TLS handshake timeout|no such host|network is unreachable|no route to host|context deadline exceeded|Client\.Timeout exceeded|request canceled|http2: client connection lost|unexpected EOF|: EOF|server is currently unable to handle the request|Service Unavailable|Bad Gateway|Gateway Timeout|etcdserver: request timed out|unable to return a response in the time allotted|Timeout: request did not complete|forcibly closed|connectex|wsarecv|wsasend|broken pipe|Kubernetes cluster unreachable'
$AUTH_ERROR = 'Unauthorized|You must be logged in to the server|token has expired|asked for the client to provide credentials'
# kubectl verbs that may legitimately last longer than REQUEST_TIMEOUT
$LONG_VERBS = @('rollout', 'wait', 'logs', 'delete', 'exec', 'attach', 'port-forward')

# Duration-Since <date>: "45s" or "12 min"
function Duration-Since([datetime]$t) {
    $d = [int]((Get-Date) - $t).TotalSeconds
    if ($d -lt 120) { return "${d}s" } else { return "$([int]($d / 60)) min" }
}

function Invoke-Kubectl { Invoke-Cluster $KC_BIN $args }
function Invoke-Helm { Invoke-Cluster 'helm' $args }

# Runs <bin> <args> like a native command (stdout to the pipeline, stderr to the error
# stream, $LASTEXITCODE), retrying while the cluster cannot be reached
function Invoke-Cluster([string]$bin, [object[]]$cliArgs) {
    $a = @($cliArgs)
    # A request without timeout could hang on a half-open connection: short kubectl
    # requests get REQUEST_TIMEOUT, so that a cut is detected and retried
    if ($bin -eq $KC_BIN -and -not ($a | Where-Object { "$_" -like '--request-timeout*' })) {
        $verb = ''; $skip = $false
        foreach ($x in $a) {
            if ($skip) { $skip = $false; continue }
            if ("$x" -in @('-n', '--namespace', '--context', '--kubeconfig')) { $skip = $true; continue }
            if ("$x".StartsWith('-')) { continue }
            $verb = "$x"; break
        }
        if ($verb -and $LONG_VERBS -notcontains $verb) { $a = @("--request-timeout=$REQUEST_TIMEOUT") + $a }
    }
    # The cluster of the run, whatever the current context of the kubeconfig has become
    if ($script:KUBE_CONTEXT) {
        if ($bin -eq $KC_BIN) {
            if (-not ($a | Where-Object { "$_" -like '--context*' })) { $a = @("--context=$($script:KUBE_CONTEXT)") + $a }
        } elseif ($bin -eq 'helm') {
            $a = @("--kube-context=$($script:KUBE_CONTEXT)") + $a
        }
    }
    $lostAt = $null; $nextMsg = $null
    while ($true) {
        $all = @(& $bin @a 2>&1)
        $code = $LASTEXITCODE
        $out = @(); $err = @()
        foreach ($l in $all) { if ($l -is [System.Management.Automation.ErrorRecord]) { $err += $l } else { $out += $l } }
        $errText = ($err | ForEach-Object { "$_" }) -join "`n"
        $kind = ''
        if ($code -ne 0 -and $script:RECONNECT) {
            if ($errText -match $CONNECTION_ERROR) { $kind = 'network' } elseif ($errText -match $AUTH_ERROR) { $kind = 'auth' }
        }
        if (-not $kind) {
            if ($lostAt) { Log "Connection to the cluster restored (lost for $(Duration-Since $lostAt)): going on" }
            foreach ($e in $err) { Write-Error -ErrorRecord $e }
            $out
            $global:LASTEXITCODE = $code
            return
        }
        $now = Get-Date
        $first = (@($errText -split "`n" | Where-Object { $_.Trim() }) | Select-Object -Last 1)
        if (-not $lostAt) {
            $lostAt = $now; $nextMsg = $now.AddMinutes(5)
            if ($kind -eq 'network') {
                Warn "connection to the cluster lost ($first): retrying every $RECONNECT_DELAY s until it is restored. The Jobs keep running in the cluster. Ctrl+C to stop$(if ($script:RUN_OP) { "; finish later with: $(Run-Script $script:RUN_OP) $NAMESPACE$(Ctx-Opt) --resume" })"
            } else {
                Warn "the cluster rejects the credentials ($first): log in again (kubectl / oc login) in another window, the script goes on by itself. Ctrl+C to stop$(if ($script:RUN_OP) { "; finish later with: $(Run-Script $script:RUN_OP) $NAMESPACE$(Ctx-Opt) --resume" })"
            }
        } elseif ($now -ge $nextMsg) {
            $nextMsg = $now.AddMinutes(5)
            Warn "still no access to the cluster for $(Duration-Since $lostAt) ($first): retrying..."
        }
        Start-Sleep -Seconds $RECONNECT_DELAY
    }
}

# Pin-Context [-Quiet]: fixes the cluster of the run (KUBE_CONTEXT): the context given with
# --context, otherwise the current context of the kubeconfig at launch
function Pin-Context([switch]$Quiet) {
    if (-not $script:KUBE_CONTEXT) {
        $script:KUBE_CONTEXT = "$(& $KC_BIN config current-context 2>$null)".Trim()
        if (-not $script:KUBE_CONTEXT) { Die 'no current context in the kubeconfig: give the cluster with --context NAME' }
    }
    $names = @(& $KC_BIN config get-contexts -o name 2>$null | ForEach-Object { "$_".Trim() })
    if ($names -notcontains $script:KUBE_CONTEXT) { Die "kubectl context '$($script:KUBE_CONTEXT)' not found in the kubeconfig (kubectl config get-contexts)" }
    if (-not $Quiet) { Log "Cluster: kubectl context '$($script:KUBE_CONTEXT)', kept for the whole run (even if the current context changes)" }
}
# Ctx-Opt: " --context <name>", to repeat in the commands suggested to the user
function Ctx-Opt { if ($script:KUBE_CONTEXT) { return " --context $($script:KUBE_CONTEXT)" } else { return '' } }

# kubectl in the namespace; returns stdout as one string (trailing newline removed)
function K {
    $out = & $KC -n $NAMESPACE @args 2>$null
    if ($null -eq $out) { return '' }
    return (($out | ForEach-Object { "$_" }) -join "`n").TrimEnd()
}
# Pods that may still use a volume: terminated pods (Succeeded/Failed, e.g. a pod
# killed by a node restart) are never deleted by a scale-down and hold no volume
$ACTIVE_PODS = 'status.phase!=Succeeded,status.phase!=Failed'
# Request of a polling loop: kubectl in the namespace with a request timeout;
# returns stdout as one string, or $null if the request failed (to be retried)
function KP {
    $out = & $KC -n $NAMESPACE "--request-timeout=$REQUEST_TIMEOUT" @args 2>$null
    if ($LASTEXITCODE -ne 0) { return $null }
    if ($null -eq $out) { return '' }
    return (($out | ForEach-Object { "$_" }) -join "`n").TrimEnd()
}
# To-Seconds <duration>: 90m, 48h, 3d, 3600s, or a number of hours; -1 if invalid
function To-Seconds([string]$d) {
    if ($d -notmatch '^([0-9]+)([smhd]?)$') { return -1 }
    $n = [long]$Matches[1]
    switch ($Matches[2]) { 's' { return $n } 'm' { return $n * 60 } 'd' { return $n * 86400 } default { return $n * 3600 } }
}
# Set-JobTimeout <duration>: JOB_DEADLINE from the --job-timeout option
function Set-JobTimeout([string]$d) {
    $s = To-Seconds $d
    if ($s -lt 600) { Die "invalid --job-timeout '$d' (examples: 72h, 3d, 90m; minimum 10m)" }
    $script:JOB_DEADLINE = $s
}
# kubectl in the namespace, output shown only on error; returns $true on success
function K-Ok {
    $out = & $KC -n $NAMESPACE @args 2>&1 | ForEach-Object { "$_" }
    if ($LASTEXITCODE -ne 0) { $out | ForEach-Object { Write-Host "    $_" }; return $false }
    return $true
}
function Exists([string]$kind, [string]$name) {
    & $KC -n $NAMESPACE get $kind $name -o name 2>$null | Out-Null
    return ($LASTEXITCODE -eq 0)
}
function New-TempFile([string]$content) {
    $f = [IO.Path]::GetTempFileName()
    [IO.File]::WriteAllText($f, $content, $UTF8)
    return $f
}
# Applies a YAML document
function K-Apply([string]$yaml) {
    $f = New-TempFile $yaml
    $ok = K-Ok apply -f $f
    Remove-Item $f -Force
    return $ok
}
# Merge patch of a resource of the namespace (or of the cluster with -Cluster)
function K-Patch([string]$kind, [string]$name, [string]$json, [switch]$Cluster) {
    $f = New-TempFile $json
    if ($Cluster) { & $KC patch $kind $name --type merge --patch-file $f 2>$null | Out-Null }
    else { & $KC -n $NAMESPACE patch $kind $name --type merge --patch-file $f 2>$null | Out-Null }
    $ok = ($LASTEXITCODE -eq 0)
    Remove-Item $f -Force
    return $ok
}
function Now-Utc { return (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ') }
function Id-Utc { return (Get-Date).ToUniversalTime().ToString('yyyyMMdd-HHmmss') }

# ---------------------------------------------------------------- workloads

# Also detects OpenShift (security context constraints), see Set-JobIds
function Detect-Kruise {
    $r = & $KC api-resources --api-group=apps.kruise.io -o name 2>$null
    if ($r -contains 'statefulsets.apps.kruise.io') { $script:KRUISE = 'statefulsets.apps.kruise.io' }
    $o = & $KC api-resources --api-group=security.openshift.io -o name 2>$null
    if (@($o) -match '^securitycontextconstraints') { $script:OPENSHIFT = $true }
}

# Every Imaging Deployment / StatefulSet of the namespace, as <resource>/<name>
function List-Workloads {
    # (quoted: an unquoted a,b is an array in PowerShell, i.e. two arguments)
    $l = @((K get 'deployments.apps,statefulsets.apps' -l app=castimaging -o name) -split "`n" | Where-Object { $_ })
    if ($script:KRUISE) { $l += @((K get $script:KRUISE -l app=castimaging -o name) -split "`n" | Where-Object { $_ }) }
    return $l
}

# Resource of a StatefulSet by name (standard or OpenKruise), empty if absent
function Sts-Resource([string]$name) {
    if (Exists statefulsets.apps $name) { return "statefulset.apps/$name" }
    if ($script:KRUISE -and (Exists $script:KRUISE $name)) { return "statefulset.apps.kruise.io/$name" }
    return ''
}

function Selector-Of([string]$res) {
    return ((K get $res -o 'go-template={{range $k, $v := .spec.selector.matchLabels}}{{$k}}={{$v}},{{end}}') -replace ',$', '')
}

# Records the replicas of every workload in STATE_CM, unless an earlier run already
# did it (the instance is then still scaled down and the recorded values are the right ones)
function Record-Replicas {
    if (Exists configmap $STATE_CM) {
        Log "Replicas already recorded in configmap $STATE_CM (instance stopped by an earlier run): kept"
        return
    }
    $lines = foreach ($res in List-Workloads) {
        $n = K get $res -o 'jsonpath={.spec.replicas}'
        if (-not $n) { $n = '1' }
        "$res $n"
    }
    $f = New-TempFile ((($lines) -join "`n") + "`n")
    if (-not (K-Ok create configmap $STATE_CM "--from-file=replicas=$f")) { Remove-Item $f; Die "cannot create configmap $STATE_CM" }
    Remove-Item $f
    K label configmap $STATE_CM "app.kubernetes.io/part-of=$PART_OF" | Out-Null
    Log "Replicas recorded in configmap $STATE_CM"
}

# Scales every workload to 0 except the one given, then waits until their pods are
# gone (the volumes must be released for the Jobs)
function Scale-Down([string]$keep) {
    if (Exists deployment $AUTOSCALER_DEPLOY) { K scale deployment $AUTOSCALER_DEPLOY --replicas=0 | Out-Null }
    $stopped = @()
    foreach ($res in List-Workloads) {
        $name = $res.Substring($res.IndexOf('/') + 1)
        if ($keep -and $name -eq $keep) { continue }
        if (-not (K-Ok scale $res --replicas=0)) { Die "cannot scale $res down" }
        $stopped += $res
    }
    Log 'Waiting for the pods to stop...'
    $deadline = (Get-Date).AddMinutes(15)
    foreach ($res in $stopped) {
        $sel = Selector-Of $res
        if (-not $sel) { continue }
        # A failed request ($null) is retried: it must not be taken for "no pod left"
        while ($true) {
            $out = KP get pods -l $sel --field-selector $ACTIVE_PODS -o name
            if ($null -ne $out -and -not $out) { break }
            if ((Get-Date) -gt $deadline) { Die "pods of $res still running after 15 min" }
            Start-Sleep -Seconds 5
        }
    }
    # Safety net: no pod of the instance may run besides the kept one, whatever started it
    # (analysis pods of the autoscaler, ArgoCD self-heal...), or the backup would be taken hot
    $keepRe = if ($keep) { "^pod/$([regex]::Escape($keep))-[0-9]+$" } else { '^$' }
    while ($true) {
        $out = KP get pods -l app=castimaging --field-selector $ACTIVE_PODS -o name
        if ($null -eq $out) { $left = @('(request failed)') }
        else {
            $left = @($out -split "`n" | Where-Object { $_ -and $_ -notmatch $keepRe })
            if ($left.Count -eq 0) { break }
        }
        if ((Get-Date) -gt $deadline) { Die "pods of the instance still running after 15 min: $($left -join ' ') (ArgoCD automated sync still enabled?)" }
        Start-Sleep -Seconds 5
    }
    if ($stopped.Count -eq 0) { Die 'no workload of the instance found (label app=castimaging)' }
    $msg = "Stopped: $($stopped.Count) workload(s)"
    if ($keep) { $msg += ", still running: $keep" }
    Log $msg
}

# The postgres Jobs connect to console-postgres: if it is stopped (0 replicas), it is
# started for the duration of the run; Scale-UpRecorded puts its recorded replicas back
function Ensure-PostgresRunning {
    if ((K get statefulsets.apps $POSTGRES_STS -o 'jsonpath={.spec.replicas}') -eq '0') {
        Log "$POSTGRES_STS is stopped: starting it for the duration of the run"
        if (-not (K-Ok scale statefulsets.apps $POSTGRES_STS --replicas=1)) { Die "cannot start $POSTGRES_STS" }
    }
    if (-not (K-Ok rollout status "statefulsets.apps/$POSTGRES_STS" --timeout=600s)) { Die "$POSTGRES_STS is not ready" }
}

# Scales every workload back to the replicas recorded in STATE_CM, then removes it
function Scale-UpRecorded {
    if (-not (Exists configmap $STATE_CM)) { Warn "no replicas recorded (configmap $STATE_CM): nothing to scale up"; return }
    $entries = @((K get configmap $STATE_CM -o 'jsonpath={.data.replicas}') -split "`n" | Where-Object { $_.Trim() } | ForEach-Object {
        $p = $_.Trim() -split '\s+'; [pscustomobject]@{ Res = $p[0]; N = $p[1] } })
    # Databases first, the analysis node autoscaler last
    $ordered = @($entries | Where-Object { $_.Res -like '*statefulset*' }) +
               @($entries | Where-Object { $_.Res -notlike '*statefulset*' -and $_.Res -notlike "*/$AUTOSCALER_DEPLOY" }) +
               @($entries | Where-Object { $_.Res -like "*/$AUTOSCALER_DEPLOY" })
    foreach ($e in $ordered) {
        & $KC -n $NAMESPACE scale $e.Res "--replicas=$($e.N)" 2>$null | Out-Null
        if ($LASTEXITCODE -ne 0) { Warn "cannot scale $($e.Res) to $($e.N)" }
    }
    K delete configmap $STATE_CM | Out-Null
    Log 'Workloads scaled back to their recorded replicas: the instance is starting, it takes a few minutes before it is available'
}

# ---------------------------------------------------------------- ArgoCD
# With ArgoCD automated sync (selfHeal), the workloads scaled down by the scripts
# would be scaled back up within seconds, while the Jobs use their volumes. The
# scripts do not access ArgoCD: they only detect that the instance is managed by
# an ArgoCD Application (tracking annotation or label of its workloads) and ask
# the user to disable its automated sync first.

function Detect-ArgoCD {
    $script:ARGOCD_APP = ''
    $res = Sts-Resource $POSTGRES_STS
    if (-not $res) { $res = Sts-Resource $NEO4J_STS }
    if (-not $res) { $res = Sts-Resource $ANALYSIS_STS }
    if (-not $res) { return }
    # annotation tracking (default since Argo CD 3): <app>:<group>/<kind>:<namespace>/<name>
    # label tracking: app.kubernetes.io/instance=<app> (not set by the Imaging chart itself)
    $v = K get $res -o 'jsonpath={.metadata.annotations.argocd\.argoproj\.io/tracking-id}'
    if ($v) { $v = $v.Split(':')[0] }
    if (-not $v) { $v = K get $res -o 'jsonpath={.metadata.labels.app\.kubernetes\.io/instance}' }
    if ($v -and $v.Contains('_')) { $v = $v.Substring($v.IndexOf('_') + 1) }
    $script:ARGOCD_APP = $v
}

function Is-Interactive { return ([Environment]::UserInteractive -and -not [Console]::IsInputRedirected) }

# Pauses until the user confirms that he has disabled the automated sync of the
# Application himself. With --argocd-sync-disabled, the user confirms it beforehand
# (required with --yes or without a terminal).
function ArgoCD-Check([string]$operation) {
    Detect-ArgoCD
    if (-not $script:ARGOCD_APP) { return }
    Banner 'ArgoCD'
    Write-Host "This instance is managed by the ArgoCD application '$($script:ARGOCD_APP)'."
    Write-Host "Its workloads are stopped during the ${operation}: with automated sync (selfHeal), ArgoCD would"
    Write-Host 'restart them while the Jobs use their volumes. This script does not access ArgoCD:'
    Write-Host "DISABLE THE AUTOMATED SYNC OF '$($script:ARGOCD_APP)' YOURSELF before going on (and of its parent"
    Write-Host 'application with an app of apps). Enable it again once the instance is restarted.'
    if ($ARGOCD_SYNC_DISABLED) { Log 'Automated sync disabled by the user (--argocd-sync-disabled)'; return }
    if ($ASSUME_YES -or -not (Is-Interactive)) {
        Die "ArgoCD application '$($script:ARGOCD_APP)': disable its automated sync yourself, then run again with --argocd-sync-disabled"
    }
    $answer = Read-Host 'Type DISABLED once you have disabled the automated sync (anything else cancels)'
    if ($answer -cne 'DISABLED') { Write-Host 'Cancelled.'; exit 0 }
}

function ArgoCD-Reminder {
    if ($script:ARGOCD_APP) { Write-Host "ArgoCD: enable the automated sync of application '$($script:ARGOCD_APP)' again once the instance has been restarted (no need to wait for its pods to be ready)." }
}

# ---------------------------------------------------------------- run state (--resume)
# A run records its progress in RUN_CM from the moment it modifies the instance, so
# that a run interrupted on the client side (lost connection, closed window) can be
# finished with --resume. The Jobs keep running in the cluster meanwhile.
#   operation  backup | restore
#   run_id     id of the run (the backup id for a backup); the Jobs carry it as a label
#   step       stopping -> jobs -> finishing (RUN_CM is deleted at the end of the run)
#   + the settings of the run needed to finish it

function Run-Get([string]$key) { return (K get configmap $RUN_CM -o "jsonpath={.data.$key}") }
function Run-Script([string]$op) { if ($op -eq 'backup') { 'InClusterBackup.bat' } else { 'InClusterRestore.bat' } }

# Run-Start <operation> <hashtable of settings>; values are passed in files (they may
# contain new lines or characters that the command line would alter)
function Run-Start([string]$op, [hashtable]$settings) {
    $dir = Join-Path ([IO.Path]::GetTempPath()) ("imaging-run-" + [guid]::NewGuid())
    New-Item -ItemType Directory -Path $dir | Out-Null
    $all = @{ operation = $op; run_id = $script:RUN_ID; step = 'stopping'; started = (Now-Utc); kube_context = $script:KUBE_CONTEXT }
    foreach ($k in $settings.Keys) { $all[$k] = "$($settings[$k])" }
    foreach ($k in $all.Keys) { [IO.File]::WriteAllText((Join-Path $dir $k), $all[$k], $UTF8) }
    $ok = K-Ok create configmap $RUN_CM "--from-file=$dir"
    Remove-Item $dir -Recurse -Force
    if (-not $ok) { Die "cannot create configmap $RUN_CM" }
    K label configmap $RUN_CM "app.kubernetes.io/part-of=$PART_OF" | Out-Null
    $script:RUN_OP = $op
}

function Run-Set([string]$key, [string]$value) {
    if (-not (K-Patch configmap $RUN_CM "{`"data`":{`"$key`":`"$value`"}}")) { Warn "cannot record $key=$value in configmap $RUN_CM" }
}

function Run-End { K delete configmap $RUN_CM --ignore-not-found | Out-Null; $script:RUN_OP = '' }

# A new run is refused while an interrupted one is recorded
function Check-NoInterruptedRun {
    if (-not (Exists configmap $RUN_CM)) { return }
    $op = Run-Get operation
    Die "an interrupted $op was found ($(Run-Get run_id), step $(Run-Get step), started $(Run-Get started)). Finish it with: $(Run-Script $op) $NAMESPACE$(Ctx-Opt) --resume (or abandon it, restarting the instance as is, with --scale-up)"
}

function Active-Jobs {
    return (K get jobs -l "app.kubernetes.io/part-of=$PART_OF" -o 'jsonpath={range .items[?(@.status.active)]}{.metadata.name} {end}').Trim()
}

# --scale-up: abandons an interrupted run and restarts the instance, once no Job runs
function ScaleUp-Only {
    $active = Active-Jobs
    if ($active) { Die "Jobs still running: $active. Wait for them (or finish the run with --resume), or delete them first" }
    if (Exists configmap $RUN_CM) { Warn "interrupted $(Run-Get operation) $(Run-Get run_id) abandoned" }
    Run-End
    Scale-UpRecorded
    Detect-ArgoCD
    ArgoCD-Reminder
}

# ---------------------------------------------------------------- Job rendering

# Scheduling of a Job pod copied from a workload of the instance (taints and
# node pools), so that it runs on the same nodes and can attach its volumes
function Sched-Yaml([string]$res) {
    $y = @()
    $v = K get $res -o 'jsonpath={.spec.template.spec.tolerations}';            if ($v) { $y += "      tolerations: $v" }
    $v = K get $res -o 'jsonpath={.spec.template.spec.nodeSelector}';           if ($v) { $y += "      nodeSelector: $v" }
    $v = K get $res -o 'jsonpath={.spec.template.spec.affinity.nodeAffinity}';  if ($v) { $y += "      affinity: {`"nodeAffinity`": $v}" }
    $v = K get $res -o 'jsonpath={.spec.template.spec.imagePullSecrets}';       if ($v) { $y += "      imagePullSecrets: $v" }
    $v = K get $res -o 'jsonpath={.spec.template.spec.serviceAccountName}';     if ($v) { $y += "      serviceAccountName: $v" }
    return ($y -join "`n")
}

# Sets $J.Uid / $J.Gid / $J.FsGroup from the workload whose data the Job reads, so that
# the Job runs with the same ids as the workload: same file ownership (the files it
# restores get the owner the workload expects), and accepted by the same policies. The
# container securityContext overrides the pod one.
# - Plain Kubernetes: ids not set by the workload default to the ids of its image.
# - OpenShift: the chart sets no ids by default; the SCC (restricted-v2) assigns them to
#   every pod from the range of the namespace, and refuses a pod asking for ids outside it.
#   Ids not set by the workload are then left unset (empty) for the Job too: it runs with
#   the service account of the workload, so the SCC assigns it the same ids. No runAsGroup
#   either: the primary group stays the root group, which some images need.
function Set-JobIds([string]$res, $defUid, $defFsg) {
    $uid = ''; $gid = ''; $fsg = ''
    if ($res) {
        $uid = K get $res -o 'jsonpath={.spec.template.spec.containers[0].securityContext.runAsUser}'
        if (-not $uid) { $uid = K get $res -o 'jsonpath={.spec.template.spec.securityContext.runAsUser}' }
        $gid = K get $res -o 'jsonpath={.spec.template.spec.containers[0].securityContext.runAsGroup}'
        if (-not $gid) { $gid = K get $res -o 'jsonpath={.spec.template.spec.securityContext.runAsGroup}' }
        $fsg = K get $res -o 'jsonpath={.spec.template.spec.securityContext.fsGroup}'
    }
    if (-not $script:OPENSHIFT) {
        if (-not $uid) { $uid = $defUid }; if (-not $fsg) { $fsg = $defFsg }; if (-not $gid) { $gid = $fsg }
    }
    $J.Uid = $uid; $J.Gid = $gid; $J.FsGroup = $fsg
}

# Renders and creates a Job from $J
function Create-Job {
    $sched = Sched-Yaml $J.SchedFrom
    # SELinux level shared by the pods of the shared volume (SharedVolumeSELinuxLevel)
    $selinux = K get $J.SchedFrom -o 'jsonpath={.spec.template.spec.securityContext.seLinuxOptions}'
    $selinuxLine = if ($selinux) { "        seLinuxOptions: $selinux" } else { '' }
    $runId = if ($script:RUN_ID) { $script:RUN_ID } else { 'none' }
    K delete job $J.Name --ignore-not-found --wait=true | Out-Null
    $yaml = @"
apiVersion: batch/v1
kind: Job
metadata:
  name: $($J.Name)
  labels:
    app.kubernetes.io/part-of: $PART_OF
    imaging-backup/component: $($J.Component)
    imaging-backup/run-id: "$runId"
spec:
  backoffLimit: 0
  activeDeadlineSeconds: $JOB_DEADLINE
  template:
    metadata:
      labels:
        app.kubernetes.io/part-of: $PART_OF
        imaging-backup/component: $($J.Component)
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
$(if ($J.Uid) { "        runAsUser: $($J.Uid)" })
$(if ($J.Gid) { "        runAsGroup: $($J.Gid)" })
$(if ($J.FsGroup) { "        fsGroup: $($J.FsGroup)" })
        fsGroupChangePolicy: OnRootMismatch
        seccompProfile: {type: RuntimeDefault}
$selinuxLine
      containers:
        - name: $($J.Component)
          image: $($J.Image)
          imagePullPolicy: IfNotPresent
          command: ["/bin/bash", "/scripts/$($J.Script)"]
          env:
            - {name: COMPONENT, value: "$($J.Component)"}
            - {name: IMAGE, value: "$($J.Image)"}
            - {name: BACKUP_ID, value: "$BACKUP_ID"}
            - {name: EXPECTED_BACKUP_ID, value: "$BACKUP_ID"}
            - {name: MODE, value: "$($J.Mode)"}
            - {name: FORCE, value: "$(if ($FORCE) {'true'} else {'false'})"}
            - {name: SKIP_SPACE_CHECK, value: "$(if ($SKIP_SPACE_CHECK) {'true'} else {'false'})"}
            - {name: VERIFY_LEVEL, value: "$($J.VerifyLevel)"}
$($J.Env)
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: [ALL]}
          resources:
            requests: {cpu: "$($J.CpuReq)", memory: "$($J.MemReq)"}
            limits: {cpu: "$($J.CpuLim)", memory: "$($J.MemLim)"}
          volumeMounts:
            - {name: scripts, mountPath: /scripts, readOnly: true}
            - {name: tmp, mountPath: /tmp}
            - {name: backup, mountPath: /backup, readOnly: $($J.BackupRo)}
$($J.Mounts)
      volumes:
        - name: scripts
          configMap: {name: $SCRIPTS_CM}
        - name: tmp
          emptyDir: {}
        - name: backup
          persistentVolumeClaim: {claimName: imaging-backup-$($J.Component), readOnly: $($J.BackupRo)}
$($J.Volumes)
"@
    if (-not (K-Apply $yaml)) { Die "cannot create Job $($J.Name)" }
}

# Creates the Job defined by Define-Job, unless this run already created it
# (--resume): it is then attached to, whatever its state; except a Job that never
# created a pod (e.g. refused by an admission policy), which has done nothing and
# is created again from the current definition
function Start-ComponentJob {
    if ((K get job $J.Name -o 'jsonpath={.metadata.labels.imaging-backup/run-id}') -eq $script:RUN_ID) {
        $pods = K get pods -l "job-name=$($J.Name)" -o name
        $st = K get job $J.Name -o "jsonpath={range .status.conditions[?(@.status=='True')]}{.type} {end}"
        if ($pods -or $st) {
            Log "Job $($J.Name) already started by this run: attached"
            return
        }
        Log "Job $($J.Name) of this run never started a pod: created again"
    }
    Create-Job
    Log "Job $($J.Name) started ($($J.Image))"
}

# Uploads lib/jobs as configmap SCRIPTS_CM (CRLF removed for Windows checkouts)
function Create-ScriptsCm([string]$src) {
    $dir = Join-Path ([IO.Path]::GetTempPath()) ("imaging-scripts-" + [guid]::NewGuid())
    New-Item -ItemType Directory -Path $dir | Out-Null
    foreach ($f in Get-ChildItem -Path $src -Filter *.sh) {
        $text = [IO.File]::ReadAllText($f.FullName) -replace "`r`n", "`n"
        [IO.File]::WriteAllText((Join-Path $dir $f.Name), $text, $UTF8)
    }
    $yaml = & $KC -n $NAMESPACE create configmap $SCRIPTS_CM "--from-file=$dir" --dry-run=client -o yaml 2>$null
    Remove-Item $dir -Recurse -Force
    if (-not (K-Apply (($yaml | ForEach-Object { "$_" }) -join "`n"))) { Die "cannot create configmap $SCRIPTS_CM" }
    K label configmap $SCRIPTS_CM "app.kubernetes.io/part-of=$PART_OF" --overwrite | Out-Null
}

# ---------------------------------------------------------------- components
# A component is one data volume of the instance with its own backup volume
# imaging-backup-<component>: postgres, neo4j, shared, castdir-<ordinal>

# Images used by the Jobs, taken from the running instance
function Detect-Images {
    $an = Sts-Resource $ANALYSIS_STS
    if (-not $script:INIT_UTIL_IMAGE -and $an) {
        $script:INIT_UTIL_IMAGE = @((K get $an -o 'jsonpath={.spec.template.spec.initContainers[*].image}') -split '\s+' | Where-Object { $_ -match 'init-util' })[0]
    }
    if (-not $script:INIT_UTIL_IMAGE) {
        $script:INIT_UTIL_IMAGE = @((K get deployments.apps -l app=castimaging -o 'jsonpath={.items[*].spec.template.spec.initContainers[*].image}') -split '\s+' | Where-Object { $_ -match 'init-util' })[0]
    }
    $script:NEO4J_IMAGE = ''
    if (Exists statefulsets.apps $NEO4J_STS) { $script:NEO4J_IMAGE = K get statefulsets.apps $NEO4J_STS -o 'jsonpath={.spec.template.spec.containers[0].image}' }
    $script:POSTGRES_IMAGE = ''
    if (Exists statefulsets.apps $POSTGRES_STS) { $script:POSTGRES_IMAGE = K get statefulsets.apps $POSTGRES_STS -o 'jsonpath={.spec.template.spec.containers[0].image}' }
    $script:ANALYSIS_IMAGE = ''
    if ($an) { $script:ANALYSIS_IMAGE = K get $an -o 'jsonpath={.spec.template.spec.containers[0].image}' }
}

# Ordinals of the analysis node CAST directory volumes (castdir-console-analysis-node-core-<n>)
function Castdir-Ordinals {
    $re = "^persistentvolumeclaim/castdir-$ANALYSIS_STS-(\d+)$"
    return @((K get pvc -o name) -split "`n" | ForEach-Object { if ($_ -match $re) { [int]$Matches[1] } } | Sort-Object)
}

function Source-Pvc([string]$c) {
    switch -Wildcard ($c) {
        'postgres'  { return 'db-data' }
        'neo4j'     { return "neo4jdata-$NEO4J_STS-0" }
        'shared'    { return $SHARED_PVC }
        'castdir-*' { return "castdir-$ANALYSIS_STS-$($c.Substring(8))" }
    }
}

# Escapes a multi-line value for a double-quoted YAML string
function Yaml-Str([string]$s) { return (($s -replace '\\', '\\' -replace '"', '\"') -replace "`r", '' -replace "`n", '\n') }

# Sets $J, the definition of the Job <phase> (backup | check | verify | restore | report) of <component>
function Define-Job([string]$phase, [string]$comp) {
    $script:J = @{ Component = $comp; Name = "imaging-$phase-$comp"; Mode = $phase; Env = ''; Mounts = ''; Volumes = ''; VerifyLevel = 'light' }
    $ro = if ($phase -eq 'restore') { 'false' } else { 'true' }
    $kind = if ($phase -eq 'backup') { 'backup' } else { 'restore' }
    # In physical mode (--physical, see InClusterBackup) the databases are copied like the file volumes
    $type = $comp
    if (($comp -eq 'postgres' -or $comp -eq 'neo4j') -and $script:DB_MODE -eq 'physical') { $type = 'files' }
    if ($type -eq 'postgres') {
        $secret = K get statefulsets.apps $POSTGRES_STS -o "jsonpath={.spec.template.spec.containers[0].env[?(@.name=='POSTGRES_PASSWORD')].valueFrom.secretKeyRef.name}"
        $key = K get statefulsets.apps $POSTGRES_STS -o "jsonpath={.spec.template.spec.containers[0].env[?(@.name=='POSTGRES_PASSWORD')].valueFrom.secretKeyRef.key}"
        $port = K get service $POSTGRES_STS -o 'jsonpath={.spec.ports[0].port}'
        if (-not $secret) { $secret = 'imaging-pwd-sec' }; if (-not $key) { $key = 'postgres-db-password' }; if (-not $port) { $port = '2285' }
        # The postgres image itself: pg_dump / pg_restore always match the server major version
        # (a pg_dump older than the server refuses to run)
        $J.Image = if ($script:PG_IMAGE) { $script:PG_IMAGE } else { $script:POSTGRES_IMAGE }
        $J.Script = "pg-$kind.sh"
        $J.SchedFrom = "statefulset.apps/$POSTGRES_STS"
        Set-JobIds $J.SchedFrom 10001 10001
        $J.CpuReq = '500m'; $J.CpuLim = "$PG_JOBS"; $J.MemReq = '512Mi'; $J.MemLim = '4Gi'   # pg_dump/pg_restore keep every object of the catalog in memory
        $J.Env = @"
            - {name: PGHOST, value: "$POSTGRES_STS"}
            - {name: PGPORT, value: "$port"}
            - {name: PGUSER, value: "postgres"}
            - {name: PGPASSWORD, valueFrom: {secretKeyRef: {name: "$secret", key: "$key"}}}
            - {name: PG_JOBS, value: "$PG_JOBS"}
            - {name: PG_COMPRESS, value: "$PG_COMPRESS"}
"@
    } elseif ($type -eq 'neo4j') {
        $J.Image = $script:NEO4J_IMAGE
        $J.Script = "neo4j-$kind.sh"
        $J.SchedFrom = "statefulset.apps/$NEO4J_STS"
        Set-JobIds $J.SchedFrom 7474 7474
        $J.CpuReq = '1'; $J.CpuLim = '2'; $J.MemReq = '2Gi'; $J.MemLim = '4Gi'
        $J.Env = '            - {name: HEAP_SIZE, value: "2g"}'
        # The store is mounted read-write even for the backup: neo4j-admin locks it.
        # verify only needs the image (Neo4j version check), not the store.
        if ($phase -ne 'verify') {
            # The store is always seen at /var/lib/neo4j/config/neo4j5_data. The Kubernetes
            # chart mounts the subPath neo4jdata there; the OpenShift chart mounts it on
            # /var/lib/neo4j, the store being then in neo4jdata/config/neo4j5_data
            $store = '/var/lib/neo4j/config/neo4j5_data'
            $sub = 'neo4jdata'
            $m = (K get $J.SchedFrom -o "jsonpath={.spec.template.spec.containers[0].volumeMounts[?(@.subPath=='neo4jdata')].mountPath}").TrimEnd('/')
            if ($m -and $m -ne $store -and $store.StartsWith("$m/")) { $sub += $store.Substring($m.Length) }
            $J.Mounts = "            - {name: neo4jdata, mountPath: $store, subPath: $sub}"
            $J.Volumes = "        - name: neo4jdata`n          persistentVolumeClaim: {claimName: neo4jdata-$NEO4J_STS-0}"
        }
    } elseif ($type -eq 'files' -or $comp -eq 'shared' -or $comp -like 'castdir-*') {
        $pvc = Source-Pvc $comp
        $J.Image = $script:INIT_UTIL_IMAGE
        $J.Script = "files-$kind.sh"
        # The Job runs with the ids of the workload owning the volume: the files it restores
        # get the owner the workload expects (postgres refuses a data directory it does not own)
        if ($comp -eq 'postgres') { $J.SchedFrom = "statefulset.apps/$POSTGRES_STS"; Set-JobIds $J.SchedFrom 999 999; $excl = '' }
        elseif ($comp -eq 'neo4j') { $J.SchedFrom = "statefulset.apps/$NEO4J_STS"; Set-JobIds $J.SchedFrom 7474 7474; $excl = $NEO4J_EXCLUDES }
        else {
            $J.SchedFrom = Sts-Resource $ANALYSIS_STS
            Set-JobIds $J.SchedFrom 10001 10001
            $excl = if ($comp -eq 'shared') { $SHARED_EXCLUDES } else { $CASTDIR_EXCLUDES }
        }
        $J.CpuReq = '250m'; $J.CpuLim = '2'; $J.MemReq = '256Mi'; $J.MemLim = '1Gi'
        $J.Env = "            - {name: EXCLUDES, value: `"$(Yaml-Str $excl)`"}"
        if ($phase -eq 'backup') { $J.Mounts = '            - {name: data, mountPath: /source, readOnly: true}' }
        elseif ($phase -eq 'restore') { $J.Mounts = '            - {name: data, mountPath: /target}' }
        if ($phase -ne 'verify') { $J.Volumes = "        - name: data`n          persistentVolumeClaim: {claimName: $pvc, readOnly: $ro}" }
    } else {
        Die "unknown component $comp"
    }
    # verify runs while the instance is up: small requests so that it fits on a busy cluster
    if ($phase -eq 'verify') {
        $J.CpuReq = '100m'; $J.MemReq = '256Mi'
        if ($type -eq 'neo4j') { $J.Env = '            - {name: HEAP_SIZE, value: "256m"}'; $J.MemLim = '1Gi' }
    }
    # report (InClusterBackupReport) and the post-backup check only use the backup
    # volume: init-util, small requests (the checksums use up to 2 CPUs)
    if ($phase -eq 'report' -or $phase -eq 'check') {
        $J.Image = $script:INIT_UTIL_IMAGE; $J.Script = "$phase.sh"; $J.Mounts = ''; $J.Volumes = ''
        $J.Env = "            - {name: VERIFY, value: `"$(if ($script:VERIFY) { 'true' } else { 'false' })`"}"
        $J.CpuReq = '100m'; $J.CpuLim = '2'; $J.MemReq = '128Mi'; $J.MemLim = '512Mi'
    }
    # The backup volume is only written by the backup and the post-backup check
    $J.BackupRo = if ($phase -eq 'verify' -or $phase -eq 'report') { 'true' } else { 'false' }
    if (-not $J.Image) { Die "no image found for the $comp Job" }
}

# ---------------------------------------------------------------- Job monitoring

function Job-Summary([string]$logFile) {
    $l = Select-String -Path $logFile -Pattern 'Backup size|present with their size|Checksums OK|RESTORE COMPLETED|Report:' | Select-Object -Last 1
    if ($l) { return ($l.Line -replace '^\[[^\]]*\] \[[^\]]*\] ', '') }
    return ''
}

# Waits for all the Jobs, saves their logs in LOG_DIR; returns $false if any of them failed
function Wait-Jobs([string[]]$jobs) {
    $pending = @($jobs); $failed = $false
    $pendingSince = @{}
    $nextReport = (Get-Date).AddSeconds(60)
    while ($pending.Count -gt 0) {
        $still = @()
        foreach ($j in $pending) {
            $st = " " + (KP get job $j -o "jsonpath={range .status.conditions[?(@.status=='True')]}{.type} {end}") + " "
            $logFile = Join-Path $LOG_DIR "$j.log"
            if ($st -like '* Complete *') {
                KP logs "job/$j" | Set-Content -Path $logFile -Encoding UTF8
                Log "  ${j}: completed ($(Job-Summary $logFile))"
                continue
            }
            if ($st -like '* Failed *') {
                KP logs "job/$j" | Set-Content -Path $logFile -Encoding UTF8
                Log "  ${j}: FAILED, last lines of its log ($logFile):"
                Get-Content $logFile -Tail 15 | ForEach-Object { Write-Host "      $_" }
                $failed = $true
                continue
            }
            # A pod that cannot be scheduled (volume zone, taints, resources) is reported instead of waiting forever
            $pod = KP get pods -l "job-name=$j" -o 'jsonpath={.items[0].metadata.name}'
            if ($pod -and (KP get pod $pod -o "jsonpath={.status.conditions[?(@.type=='PodScheduled')].reason}") -eq 'Unschedulable') {
                if (-not $pendingSince.ContainsKey($j)) { $pendingSince[$j] = Get-Date }
                if (((Get-Date) - $pendingSince[$j]).TotalSeconds -gt $PENDING_TIMEOUT) {
                    Log "  ${j}: FAILED, its pod cannot be scheduled:"
                    Write-Host ("      " + (KP get pod $pod -o "jsonpath={.status.conditions[?(@.type=='PodScheduled')].message}"))
                    K delete job $j --wait=false | Out-Null
                    $failed = $true
                    continue
                }
            } elseif (-not $pod -and $null -ne $pod) {
                # No pod: the Job controller may fail to create it (FailedCreate: SCC,
                # Pod Security admission, quota...). Reported instead of waiting forever
                $uid = KP get job $j -o 'jsonpath={.metadata.uid}'
                $msg = if ($uid) { KP get events --field-selector "involvedObject.uid=$uid,reason=FailedCreate" -o 'jsonpath={.items[-1:].message}' } else { '' }
                if ($msg) {
                    if (-not $pendingSince.ContainsKey($j)) { $pendingSince[$j] = Get-Date }
                    if (((Get-Date) - $pendingSince[$j]).TotalSeconds -gt [Math]::Min($PENDING_TIMEOUT, 120)) {
                        Log "  ${j}: FAILED, its pod cannot be created:"
                        Write-Host "      $msg"
                        K delete job $j --wait=false | Out-Null
                        $failed = $true
                        continue
                    }
                }
            } else {
                $pendingSince.Remove($j)
            }
            $still += $j
        }
        $pending = $still
        if ($pending.Count -gt 0 -and (Get-Date) -ge $nextReport) {
            foreach ($j in $pending) {
                $last = @((KP logs "job/$j" --tail=20) -split "`n" | Where-Object { $_.Trim() }) | Select-Object -Last 1
                if ($last) { $last = $last -replace '^\[[^\]]*\] \[[^\]]*\] ', ''; if ($last.Length -gt 150) { $last = $last.Substring(0, 150) } }
                else { $last = 'starting...' }
                Log "  ${j}: $last"
            }
            $nextReport = (Get-Date).AddSeconds(60)
        }
        if ($pending.Count -gt 0) { Start-Sleep -Seconds 10 }
    }
    return (-not $failed)
}

# Keeps the disk of a backup volume when its claim is deleted
# (PersistentVolumes are cluster-wide: with the rights of the namespace only, this is not
# possible; the volumes not kept are listed in NOT_RETAINED, for Retain-Reminder)
$script:NOT_RETAINED = @()
function Retain-Pv([string]$pvc) {
    $pv = K get pvc $pvc -o 'jsonpath={.spec.volumeName}'
    if (-not $pv) { return }
    if ((& $KC get pv $pv -o 'jsonpath={.spec.persistentVolumeReclaimPolicy}' 2>$null) -eq 'Retain') { return }
    if (-not (K-Patch pv $pv '{"spec":{"persistentVolumeReclaimPolicy":"Retain"}}' -Cluster)) {
        Warn "cannot set reclaimPolicy=Retain on $pv (backup volume $pvc): the disk will be deleted with the claim"
        $script:NOT_RETAINED += $pv
    }
}

# Kubernetes permission check: Can-I <verb> <resource> (cluster-wide resources are
# checked as such; namespaced ones in the namespace)
function Can-I([string]$verb, [string]$resource) {
    $r = & $KC -n $NAMESPACE auth can-i $verb $resource 2>$null
    return ("$r".Trim() -eq 'yes')
}

# Before the backup: warns when the backup volumes cannot be kept (reclaimPolicy=Retain)
function Retain-Check {
    if (Can-I patch persistentvolumes) { return }
    Write-Host ''
    Warn 'no permission on PersistentVolumes (cluster-wide): the backup volumes cannot be set to reclaimPolicy=Retain. They keep the reclaim policy of their storage class: if it is Delete, deleting a backup volume claim (or the namespace) also destroys the backup. A cluster administrator can keep them after the backup (the command is printed at the end), or provide a storage class with reclaimPolicy Retain (--storage-class).'
}

# After the backup: the command a cluster administrator runs to keep the backup volumes
function Retain-Reminder {
    if ($script:NOT_RETAINED.Count -eq 0) { return }
    Write-Host ''
    Write-Host "The backup volumes are NOT protected against the deletion of their claim (reclaimPolicy=Retain needs cluster-wide rights). To keep them, a cluster administrator runs:"
    foreach ($pv in $script:NOT_RETAINED) {
        Write-Host "  kubectl patch pv $pv -p '{`"spec`":{`"persistentVolumeReclaimPolicy`":`"Retain`"}}'"
    }
}

function Info-Value([string]$key) { return (K get configmap $INFO_CM -o "jsonpath={.data.$key}") }


# ---------------------------------------------------------------- volume sizes

# To-Bytes <quantity>: Kubernetes quantity (300Gi, 1.5Ti, 500G...) in bytes, -1 if invalid
function To-Bytes([string]$q) {
    if ($q -notmatch '^([0-9]+(\.[0-9]+)?)(Ki|Mi|Gi|Ti|Pi|k|M|G|T|P)?$') { return [double]-1 }
    $m = @{ ''=1; 'Ki'=[math]::Pow(2,10); 'Mi'=[math]::Pow(2,20); 'Gi'=[math]::Pow(2,30); 'Ti'=[math]::Pow(2,40); 'Pi'=[math]::Pow(2,50)
            'k'=1e3; 'M'=1e6; 'G'=1e9; 'T'=1e12; 'P'=1e15 }
    return [double]::Parse($Matches[1], [Globalization.CultureInfo]::InvariantCulture) * $m["$($Matches[3])"]
}

# Expand-Pvc <pvc> <size>: grows a backup volume and waits until the storage has been
# expanded (the file system itself is grown when the Job mounts the volume, if needed)
function Expand-Pvc([string]$pvc, [string]$size) {
    $target = To-Bytes $size
    if (-not (K-Patch pvc $pvc "{`"spec`":{`"resources`":{`"requests`":{`"storage`":`"$size`"}}}}")) {
        Die "cannot expand $pvc to $size (does its storage class allow volume expansion?). The instance has not been stopped. Delete the backup volumes with InClusterBackupCleanup, then run the backup again: they are created with the requested size."
    }
    Log "${pvc}: expansion to $size requested..."
    $deadline = (Get-Date).AddMinutes(10)
    while ($true) {
        $cap = KP get pvc $pvc -o 'jsonpath={.status.capacity.storage}'
        $cond = " $(KP get pvc $pvc -o 'jsonpath={.status.conditions[*].type}') "
        if ((To-Bytes $cap) -ge $target -or $cond.Contains(' FileSystemResizePending ')) { Log "$pvc expanded to $size"; return }
        if ((Get-Date) -gt $deadline) { Die "expansion of $pvc to $size not completed after 10 min (kubectl describe pvc $pvc -n $NAMESPACE)" }
        Start-Sleep -Seconds 5
    }
}
