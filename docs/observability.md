# Observability

What the cluster records about itself, why each source matters, and how it gets from the cluster into GreptimeDB, where alert rules read it. The goal is to know what is wrong, not only what is broken, including security events: a few days of metrics and every log source that answers "who did what".

## What to collect and why

The list of sources follows [Security logging in Kubernetes](https://blog.marcolancini.it/2026/blog-security-logging-cloud-environments-kubernetes/), adapted to a self-managed Talos cluster. On a self-managed cluster nothing is collected unless we collect it, and the node is only a short buffer: logs on it vanish when a pod is evicted or rotated.

| Source | What it answers | How it is collected here | Status |
|---|---|---|---|
| Metrics (kubelet, cAdvisor, kube-state-metrics, and the platform components) | Restarts, OOM kills, Pending pods, PVCs filling, node pressure; reconcile failures, policy results, CI runs, database replication and backups | `otel-cluster` scrapes them, remote write to GreptimeDB `metrics` | Collected |
| API audit log | Who called the API, from where, with what result: secret reads, RBAC changes, `exec` | Talos writes it on the control-plane node; the log agent reads the file into `audit` | Policy in place, not collected yet |
| Container logs | Application errors, and what apps print (including secrets they shouldn't) | Agent DaemonSet reads `/var/log/pods` into `logs` | Planned |
| Kubernetes Events | Failed scheduling, image pull errors, failed mounts: incident timelines | `otel-cluster` watches Events into `logs` (the API server deletes them after one hour) | Planned |
| Node and control-plane logs | kubelet, containerd, Talos services; scheduler and controller manager | Talos `machine.logging` sends JSON lines to `otel-cluster` | Planned |
| Network flows | Which pod talked to which, and what the policies dropped | Hubble flow export (Cilium) | Planned |
| Runtime events | Shells, unexpected binaries, file access inside containers: what never touches the API | Tetragon (eBPF) | Planned |

### API audit log

Every request to kube-apiserver goes through the audit policy, top to bottom, first match wins. Levels, from least to most: `None`, `Metadata` (who, verb, resource, source IP, response code), `Request` (plus the request body), `RequestResponse` (plus the response body). Secrets, ConfigMaps and TokenReviews must stay at `Metadata`: a higher level copies secret values into the log.

The current policy and its file location are described in [Security](security.md#api-audit-log). Compared with the article's recommended starting policy, it still lacks:

- `Request` for `pods/exec`, `pods/attach`, `pods/portforward` and `pods/ephemeralcontainers`, so the command run is recorded.
- `RequestResponse` for changes to RBAC resources.
- `Request` for create, update and patch on pods and the controllers that create them.

### Detection ideas

Rules worth writing once the sources above land, from the article:

- Successful requests by `system:anonymous`.
- New bindings to `cluster-admin` or another privileged ClusterRole, or any privileged binding for a default service account.
- `exec`, `attach` or an added ephemeral container in an app namespace.
- Pods created with `privileged`, `hostPID`, `hostNetwork` or a `hostPath` mount.
- Pods running images from a registry we don't use.
- Secret reads by an identity that never read them before.
- A burst of 403 responses for one service account: someone testing a stolen token.

### Blind spots

Even with every source collected, these stay invisible or partial:

- What is typed inside `kubectl exec`: the audit log shows only the request. A runtime sensor (Tetragon) sees the processes.
- Direct calls to the kubelet API on port 10250 bypass the API server. At most a `SubjectAccessReview` appears, and the kubelet caches those decisions.
- Static pods, and init, pause and ephemeral containers, are easy to miss in tools that only follow Deployments.
- Access to a node through `talosctl` bypasses Kubernetes entirely: only Talos' own logs can show it.

## Architecture

```mermaid
flowchart LR
  kubelet[kubelet / cAdvisor] --> collector[otel-cluster]
  ksm[kube-state-metrics] --> collector
  platform[Flux, Kyverno, Tekton, CNPG, …] --> collector
  collector -- remote write --> greptime[(GreptimeDB)]
  vmalert -- PromQL --> greptime
  vmalert -- "/api/v2/alerts" --> alertmanager[Alertmanager]
  kubbot -- "tofu drift: /api/v2/alerts" --> alertmanager
  alertmanager -- webhook --> kubbot
  kubbot --> matrix[Matrix ops room]
```

Everything except the log agent runs in the `observability` namespace (PodSecurity `restricted`), deployed by its own Flux Kustomization from `apps/observability/` so a broken component can't block the rest of the cluster. The log agent needs `hostPath`, which even `baseline` forbids, so it will get its own namespace.

- **GreptimeDB** (`apps/observability/greptimedb/`): one standalone replica storing files on a `piraeus-scratch` volume. Losing the data with the node is accepted. One database per kind of data, each with its own TTL; the `greptimedb-bootstrap` CronJob creates them and keeps their TTLs in line with `bootstrap.sh`.
- **Auth:** one user per client in the SOPS Secret `greptimedb-users`, with the least mode it needs (`wo` for writers, `ro` for readers). GreptimeDB reloads the file when the Secret changes.
- **Network:** clients reach GreptimeDB through the Service on port 4000, which lands on the pod's HTTP API server (4006). Each client has an ingress rule in `apps/observability/greptimedb/ciliumnetworkpolicy.yaml`. The main server on 4000 (health, metrics, debug endpoints that change the log level or profile) is reachable by kubelet probes and, through the `greptimedb-metrics` Service, by the collector for `GET /metrics` only.
- **kube-state-metrics** (`apps/observability/kube-state-metrics/`): exposes the state of Kubernetes objects as metrics. It only watches the resources the rules need: the default list includes Secrets and ConfigMaps, and `list` on those returns their contents. Its custom-resource-state config turns the status of a few CRDs into `kube_customresource_*` metrics: Kyverno's PolicyReport results, Cilium policies' `Valid` condition, and the tofu Terraform object's conditions and pending plan. That's what kubbot's own checks used to watch, and it means one alert pipeline for everything. Labels hold only names and short fixed texts (a passing result's message is always `success`), and every Kyverno result is a series, so that metric grows with pods times policies.
- **vmalert** (`apps/observability/vmalert/`): evaluates the rules in `rules/` every 30 s against GreptimeDB's PromQL API, as the `vmalert` user (`rw`: it also writes its alert state, `ALERTS` and `ALERTS_FOR_STATE`, and reads it back at startup so a restart doesn't reset `for:` timers). A plain Deployment, configured only by flags. It sends what fires to Alertmanager, without auth: Alertmanager's network policy admits only vmalert and kubbot.
- **Alertmanager** (`apps/observability/alertmanager/`): one replica, its silences and notification log on a small PVC so a restart neither forgets a silence nor re-posts what was already posted. It groups by `alertname` and `namespace`, waits 30 s for a group to fill, and repeats a group every 24 h (4 h for critical). It posts to kubbot's webhook with a bearer token; the always-firing `Watchdog` has its own route to kubbot's `/watchdog`, repeated every minute. Its API has no authentication, so the network policy is the only access control, and the collector may only `GET /metrics` there.
- **otel-cluster** (`apps/observability/otel-cluster/`): an OpenTelemetry Collector (contrib) Deployment that scrapes every 30 s and remote-writes to GreptimeDB. It accepts no incoming connections. Its scrape jobs:

| Job | Targets | Found by |
|---|---|---|
| `kubelet`, `cadvisor` | every node's kubelet | node discovery |
| `kube-state-metrics`, `vmalert`, `cert-manager`, `greptimedb`, `alertmanager`, `gatus`, `opentelemetry-collector` | one each | Service |
| `kyverno` | both admission replicas and the reports controller | pods in `kyverno` |
| `flux` | each controller and the operator | pods in `flux-system` |
| `tekton` | pipelines controller, remote resolvers, Chains, triggers controller, each EventListener | Service |
| `cnpg` | the operator, every Postgres instance and pooler | pods in `cnpg-system`, `bookorbit`, `norish` |
| `cilium-agent`, `cilium-envoy` | every node's agent (9962) and Envoy (9964) | node discovery |
| `cilium-operator` | the operator (9963) | the chart's headless Service |
| `etcd`, `kube-scheduler`, `kube-controller-manager` | each control-plane node's etcd (2381), scheduler (10259) and controller manager (10257) | node discovery, control-plane label |
| `kube-apiserver` | the API server | the `kubernetes` Service, TLS verified against the service account CA |

### Decisions

- **Prometheus remote write, not OTLP, for metrics:** scraped Prometheus metrics stay Prometheus end to end, so names and the `job` and `instance` labels are exactly what PromQL rules expect. OTLP ingestion would translate names a second time and drop most resource attributes. Logs will use OTLP.
- **Kubelet TLS isn't verified:** Talos kubelets serve self-signed certificates, so there is nothing to verify against (metrics-server does the same). Enabling kubelet serving-certificate rotation would fix both.
- **Alertmanager for the notification policy, kubbot for Matrix:** grouping, repeats, silences and inhibition are Alertmanager's job, and reimplementing them in kubbot was most of its alert code. kubbot is a webhook receiver that posts one message per group and edits it as alerts join or resolve, plus what Alertmanager can't do: `!debug` through kubsage, `!problems`, and the Watchdog check. kubbot's one remaining own check (tofu drift, until its rule has fired on a real plan) sends to Alertmanager like the rules, so everything is grouped and silenced the same way. Rules cover conditions (firing, then resolved) wherever a metric exists; one-off events such as CI runs stay kubbot notifications. Flux and Gatus don't post to Matrix themselves for the same reason: their failures arrive as `FluxNotReady` and `EndpointDown`, and only Flux's `matrix-audit` (changes made in its web UI, which are events) still posts directly.
- **Pod discovery per namespace, not cluster-wide:** targets with several pods (Kyverno, Flux, CNPG) are found by listing pods, which the collector may do only in the namespaces bound in `apps/observability/otel-cluster/discovery/rbac.yaml`. Listing pods cluster-wide would let it read every pod spec, including any secret put in a plain env var. The cost: a new app's CNPG cluster isn't scraped until its namespace is bound there and added to the `cnpg` job. A rule on CNPG `Cluster` objects without a scraped instance is planned, so that gap alerts instead of staying silent. Single-replica targets go through their Service and need no RBAC. Cilium's agent and Envoy run once per node on the host network, so node discovery finds them and the collector never lists pods in `kube-system`.
- **One job per component, not an opt-in annotation:** with `prometheus.io/scrape`, any workload could have the collector scrape a port of its choosing and flood GreptimeDB, and all of them would share one sample limit and one set of drops. Here only what's named in git is scraped, each with its own limit.
- **Control-plane metrics on all addresses, firewalled:** etcd's metrics are otherwise only on its client port, which takes a client certificate, and the scheduler and controller manager bind `127.0.0.1` by default. A Talos patch opens etcd's plain-HTTP metrics port and binds the other two on all addresses, where their HTTPS ports still check the collector's token against its `get /metrics` permission; the Talos firewall keeps the LAN off all three ([Security](security.md#node-firewall)).
- **Layer 7 rules on unauthenticated ports:** GreptimeDB's main server and Alertmanager's API serve `/metrics` next to endpoints that change state (log level, profiling, silences). The collector's ingress rule there allows only `GET /metrics`, enforced by Cilium's Envoy. Ports that serve only metrics, such as Kyverno's 8000 or Tekton's 9090, get a plain port rule; their profiling ports stay closed.
- **Rules drive the allowlist:** metrics have no severity level; "something went wrong" is computed from ordinary counters and gauges, often against their totals. So we keep what a rule or a real question uses and drop the rest, instead of keeping only error-looking metrics.

## Controlling cardinality

Every distinct label combination is a series GreptimeDB indexes and keeps in memory while it is active, however short the TTL. A TTL limits disk, not memory.

- **`sample_limit`** on every scrape job, counted after the relabel drops below and set about 1.5 times above what a target normally keeps: a target over the limit fails its whole scrape. Its data stops (`up` = 0) and `scrape_samples_post_metric_relabeling` shows how many samples it tried to send. Nothing partial is kept, so missing data never looks like healthy data.
- **`metric_relabel_configs`** drop series after the scrape:
  - kubelet: histogram buckets and `kubernetes_feature_enabled`.
  - cAdvisor: system cgroups (except the root, which gives node totals), pod-level aggregates (except network, which only exists per pod), virtual network interfaces, three unused metric families, and the `id` and `name` labels, which change on every container restart.
  - Every platform component (GreptimeDB, Alertmanager, Kyverno, Flux, Tekton, CNPG, Cilium's agent and operator): histogram buckets, more than half of each endpoint. Their `_sum` and `_count` keep averages.
  - kube-apiserver: all but requests that failed (5xx) or were throttled (429), admission webhook requests, rejections, latency and fail-opens, objects stored per resource, and in-flight requests. It serves 110k samples, 93k of them buckets, and 1.2k of its 1.6k request series are 200s; the rest answer "is the API failing", "is a webhook (Kyverno) rejecting, slow or failing open" and "is something piling up objects".
  - Cilium Envoy: everything but requests by status class, connect failures and healthy endpoints per backend, and `envoy_server_live`. The Gateway's Envoy reports thousands of per-backend counters per node; those few give 5xx rates and dead backends per route.
- **`metricDenylist`** in kube-state-metrics stops it from generating metrics nobody reads.

Relabel regexes are fully anchored and RE2 has no negative lookahead, so "drop everything except X" uses a temporary `__tmp_*` label that a later rule tests and a final `labeldrop` removes.

## Alerts

The rules alert on symptoms someone has to act on, not on every cause. Critical means something is down or about to be; warning means degraded, or broken in a way that hurts later.

| Rule | Severity | Fires when |
|---|---|---|
| `RuleEvaluationFailing` | critical | a rule errors in more than half of its last 20 evaluations: it can't fire |
| `TargetDown` | critical | a scrape target fails for 5 m: every rule on its metrics is blind |
| `MetricsMissing` | critical | no `up` series at all for 5 m: the collector or its write path is down |
| `NodeNotReady` | critical | a node isn't Ready for 5 m |
| `NodeUnderPressure` | warning | a node has Memory, Disk or PID pressure for 5 m (the kubelet evicts pods) |
| `DeploymentDown`, `StatefulSetDown`, `DaemonSetDown` | critical | no available replica for 5 m, while some are desired |
| `DeploymentDegraded`, `StatefulSetDegraded`, `DaemonSetDegraded` | warning | fewer available than desired, but not zero, for 15 m |
| `ContainerRestarting` | warning | more than 3 restarts in 6 hours: a fast crash loop, or a slow steady one such as an OOM kill every 48 minutes |
| `PodStuck` | warning | a container waits for 5 m in `CrashLoopBackOff`, `ImagePullBackOff`/`ErrImagePull` or `CreateContainerConfigError` (the reason is an annotation, so the two pull reasons stay one alert) |
| `ContainerOOMKilled` | warning | a container was OOM-killed in the last 15 m, with its memory limit: an event, so it resolves on its own |
| `PodPending` | warning | a pod is Pending for 15 m: unschedulable, a volume that never attaches, an image that never arrives |
| `JobFailed` | warning | a Job not owned by a CronJob failed (until it's deleted) |
| `CronJobNotSucceeding` | warning | no success since the last schedule for an hour (failing or stuck), suspended ones excepted |
| `PVCFilling` | warning, critical | a mounted PVC under 15 % free for 15 m, under 5 % for 5 m |
| `PVCOutOfInodes` | critical | under 5 % of a mounted PVC's inodes free for 5 m |
| `PostgresWALArchivingStuck` | critical | a CNPG cluster has more than 2 WAL segments waiting for upload to RustFS for 15 m: unarchived WAL fills its volume until the database stops ([Database backups](storage.md#database-backups)) |
| `PostgresBackupFailed` | warning | a CNPG cluster's newest backup attempt failed, for 5 m |
| `PostgresBackupMissing` | warning | a CNPG cluster has no successful backup newer than 26 h (nightly plus slack), for 30 m; also a stopped or suspended schedule |
| `CertificateExpiring` | critical | a certificate expires within 7 days: cert-manager renews at a third of the lifetime (~30 days for Let's Encrypt), so renewal has been failing for weeks |
| `FluxNotReady` | warning | a Flux object (source, Kustomization, HelmRelease, image automation) isn't Ready for 10 m, unless it's suspended or only waiting on a dependency |
| `EndpointDown` | critical | a route fails Gatus' probe for 3 m |
| `CertificateNotReady` | warning | a certificate isn't Ready for an hour, e.g. never issued |
| `KyvernoPolicyFailure` | warning | a Kyverno policy rule fails or errors on a resource for 5 m (an error means it can't be evaluated there, so it isn't enforced either) |
| `CiliumPolicyInvalid` | warning | Cilium rejects a network policy for 2 m: it skips the whole policy, so nothing in it is enforced |
| `TofuDrift` | warning | the tofu Terraform object has a plan waiting for approval for 5 m; `!tofu` shows it |
| `TofuNotReady` | warning | the tofu Terraform object's plan or apply fails for 15 m (Flux's own metrics don't cover Terraform objects) |

The always-firing `Watchdog` is never posted: kubbot alerts when it stops arriving, which covers vmalert, GreptimeDB, Alertmanager and the network between them. Pairs such as degraded and down, or the two `PVCFilling` severities, don't overlap, so a worsening problem escalates one alert instead of adding a second.

An alert's identity in Alertmanager is its label set, so rules keep labels that change for the same problem out of their result: `PVCFilling` groups by PVC because `instance` is the node and the pod can move, and the collector drops the `otel_scope_*` labels (`disable_scope_info`) because their version changes with every collector upgrade.

## Operating

### Query the data

GreptimeDB's PromQL API needs a metric name in every selector (`{job="x"}` alone is rejected). From a machine with cluster access, port-forward and use the read-only `vmalert` user:

```sh
kubectl -n observability port-forward svc/greptimedb 14000:4000
curl -u "vmalert:$PASSWORD" --data-urlencode 'query=up' 'http://127.0.0.1:14000/v1/prometheus/api/v1/query?db=metrics'
```

A port-forward goes through the API server, so it bypasses the network policies; in-cluster clients need their ingress rule.

### Add a client

1. Add a `user:mode=pbkdf2_sha256:…` line to `greptimedb-users` and a Secret with the client's credentials, with `just edit-secret apps/observability/greptimedb/secrets.yaml`.
2. Add an ingress rule on port 4006 for the client's pods in `apps/observability/greptimedb/ciliumnetworkpolicy.yaml`, and an egress rule on 4006 in the client's own policy.

### Add or change a rule

Rules are standard Prometheus rule files in `apps/observability/vmalert/rules/`; a new file also goes in that directory's `configMapGenerator`. The generated ConfigMap name changes with its content, so a push rolls the vmalert pod, and a broken file keeps the new pod from starting while the old one keeps evaluating.

Each rule gets a unit test in `tests/` (`promtool test rules` format), covering the cases that would silently go wrong: the boundary, what must not fire, and labels that must stay stable. Run them, the same way CI's `test-alert-rules` task does:

```sh
just test-rules
```

CI also parses the files with the vmalert that runs them, whose template functions differ slightly from Prometheus'. Locally:

```sh
podman run --rm -v "$PWD/apps/observability/vmalert/rules:/r:ro" docker.io/victoriametrics/vmalert:v1.158.0 '-rule=/r/*.yaml' -dryRun
```

promtool knows Prometheus' PromQL, not GreptimeDB's, which passes about half of Prometheus' compliance tests. `vector(time())` fails there (use `timestamp(<series>)`, the scrape time: up to 30 s behind the clock), `absent_over_time` of a missing series returns nothing, and `first_over_time` doesn't exist. So after the push, check the rule evaluates on the cluster (empty `lastError` in vmalert's `/api/v1/rules`, below) and fire it once on a forced case. A rule that errors never fires; `RuleEvaluationFailing` reports it.

To see what fires, port-forward and read vmalert's own API:

```sh
kubectl -n observability port-forward deploy/vmalert 18880:8880
curl -s http://127.0.0.1:18880/api/v1/alerts
```

### Probe a route

Gatus requests every HTTPRoute on the `homelab` and `homelab-local` Gateways once a minute, through DNS and the Gateway like a user, and expects a 200. Coverage is opt-out, so a new app is watched without anyone remembering to add it. Gatus only measures: `EndpointDown` in vmalert alerts on its metrics, so a Gateway outage is one grouped message and silences work as usual.

A route that doesn't answer 200 on its first path gets an override in its `gatus.home-operations.com/endpoint` annotation (`path`, `method`, `conditions`, `name`); `infrastructure/configs/tekton/triggers/httproute.yaml` is an example. To leave a route out, set `gatus.home-operations.com/enabled: "false"` with a comment saying why. Only a route's first hostname is probed.

The Gateways carry the defaults (group, interval) in the same annotation. The sidecar doesn't re-render existing routes when only a Gateway changes: run `kubectl -n gatus rollout restart deploy/gatus` afterwards.

### Silence an alert

A silence mutes notifications for the alerts it matches, and `!problems` leaves them out. It doesn't stop the rule: the alert keeps firing in Alertmanager, and its resolution isn't posted while silenced either. From a machine with cluster access:

```sh
kubectl -n observability exec alertmanager-0 -c alertmanager -- amtool --alertmanager.url=http://localhost:9093 silence add alertname=PodStuck namespace=example --duration=2h --author="$USER" --comment="why it's muted"
kubectl -n observability exec alertmanager-0 -c alertmanager -- amtool --alertmanager.url=http://localhost:9093 silence query
kubectl -n observability exec alertmanager-0 -c alertmanager -- amtool --alertmanager.url=http://localhost:9093 silence expire <id>
```

Match on the labels that identify the problem, never on `alertname` alone. Expire the silence once it's fixed instead of waiting for it to run out, so a recurrence isn't muted.

### Planned maintenance

A node reboot or an apply that restarts the API server makes every controller with a leader lease (Flux, cert-manager, CNPG, the Cilium operator, kube-state-metrics and others) exit and restart once. `ContainerRestarting` counts restarts over 6 hours, so it fires for each of them and stays up until the window passes. Silence it for the maintenance plus those 6 hours:

```sh
kubectl -n observability exec alertmanager-0 -c alertmanager -- amtool --alertmanager.url=http://localhost:9093 silence add alertname=ContainerRestarting --duration=7h --author="$USER" --comment="planned maintenance: <what>"
```

This is the one silence on `alertname` alone: the restarts it hides are expected, and a container that keeps crashing still shows up as `PodStuck` (CrashLoopBackOff), which stays live. After the maintenance, check `!problems` for anything else that's firing. Expire the silence early if a restart count keeps growing afterwards.

A node upgrade (`just upgrade-nodes`) drains the node first, and the drain stops at a single-instance CNPG Cluster's primary: CNPG gives it a PodDisruptionBudget with `minAvailable: 1`, so it can never be evicted, and Talos gives up after 5 minutes with the node still cordoned and not upgraded. Before draining a node that runs such a primary, put its Cluster in maintenance mode, which drops the PDB and lets the pod restart on the same volume:

```sh
kubectl -n <namespace> patch clusters.postgresql.cnpg.io <cluster> --type merge --field-manager maintenance -p '{"spec":{"nodeMaintenanceWindow":{"inProgress":true,"reusePVC":true}}}'
```

The database is down while its pod moves, including the image pull on a freshly rebooted node (several minutes for a Postgres image). Git doesn't set the field, so Flux leaves it alone: remove it afterwards and check that `<cluster>-primary` is back in `kubectl get pdb -A`:

```sh
kubectl -n <namespace> patch clusters.postgresql.cnpg.io <cluster> --type json -p '[{"op":"remove","path":"/spec/nodeMaintenanceWindow"}]'
```

CNPG suggests `.spec.enablePDB` instead of the maintenance window; the maintenance window is what has been tried here.

After every node reboot, check that the Gateways still have their certificates: `kubectl -n cilium-secrets get secrets` lists one `cilium-sync-secret-*` per certificate. A Cilium operator that restarts while the API server is slow can start its secret sync without the Gateway registration (its log line `Setting up Secret synchronization` then lists only the network policy kinds), and it then deletes the synced certificates as unreferenced. Envoys that already had them keep serving, so this breaks TLS only when a fresh Envoy takes the Gateway's traffic, which can be an hour later: every route answers Cloudflare 525 and LAN pulls from the registry fail. `kubectl -n kube-system rollout restart deploy/cilium-operator` brings the registration and the certificates back.

### Profile a memory spike

The Kyverno controllers serve Go's pprof on port 6060 when `profiling.enabled` is set in `infrastructure/controllers/kyverno/values.yaml`. The admission controller's and the reports controller's profiling is switched on until their memory spikes are explained. A profile is only useful while the spike is happening, so take it as soon as memory jumps (after a node reboot or API server restart for the reports controller, during the first image verifications for a cold admission controller):

```sh
kubectl -n kyverno port-forward deploy/kyverno-reports-controller 6060:6060
curl -so heap.pb.gz localhost:6060/debug/pprof/heap
go tool pprof -top -inuse_space heap.pb.gz
```

`go tool pprof` comes from `nix shell nixpkgs#go`. If the pod doesn't answer within a minute it's too busy (it doesn't answer `/metrics` then either): keep the request running with `--max-time 120` and retry. Compare with a profile from a healthy pod: a normal heap holds about 80MB of live data, mostly decoded Kubernetes objects. Profile the admission controller the same way with `deploy/kyverno-admission-controller`.

### Rotate the alerts token

Alertmanager and kubbot share one bearer token, stored twice because a pod can only use Secrets of its own namespace: `apps/observability/vmalert/secret.yaml` (`token`, mounted by Alertmanager; the Secret keeps its old name because renaming means re-encrypting) and `apps/kubbot/alerts-secret.yaml` (`ALERTS_TOKEN`, at least 32 characters). Set the same new value in both with `just edit-secret <file>` and push them in one commit. kubbot reads the env var only at startup, so restart it after the push (`kubectl -n kubbot rollout restart deploy/kubbot`); Alertmanager reads the file at each send. Until both have the new value, kubbot answers 401 and Alertmanager retries.

### Change a retention

Edit the TTLs in `apps/observability/greptimedb/bootstrap.sh`. The next CronJob run (every 10 minutes) applies them to the existing databases.

### Values changes

Helm values live in ConfigMaps with a fixed name, so a values change doesn't change the HelmRelease. Each values ConfigMap carries `reconcile.fluxcd.io/watch: Enabled`, which makes helm-controller apply a change at once instead of at the release's next interval (up to 30 minutes). A new values ConfigMap needs the label too; without it, `flux reconcile hr <name> -n <namespace>` applies it.

### Scrape a new component

1. Measure it first: port-forward to the pod's metrics port and count the samples (`curl -s localhost:<port>/metrics | grep -vc '^#'`), and how many are `_bucket`.
2. Add a job to `apps/observability/otel-cluster/values.yaml`: through its Service when it runs one replica, else by pod discovery in its namespace (then bind the namespace in `apps/observability/otel-cluster/discovery/rbac.yaml`). Set `sample_limit` about 1.5 to 2 times what it keeps, and drop buckets no rule reads.
3. Allow the collector in: an ingress rule on the metrics port in the component's network policy (layer 7, `GET /metrics` only, if that port serves anything else), and an egress rule in `apps/observability/otel-cluster/ciliumnetworkpolicy.yaml`.
4. After the push, check `up{job="<job>"}` is 1 for every target and `scrape_samples_post_metric_relabeling` is under the limit. `TargetDown` covers it from then on.
