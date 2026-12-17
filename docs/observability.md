# Observability

What the cluster records about itself, why each source matters, and how it gets from the cluster into GreptimeDB, where alert rules read it. The goal is to know what is wrong, not only what is broken, including security events: a few days of metrics and every log source that answers "who did what".

## What to collect and why

The list of sources follows [Security logging in Kubernetes](https://blog.marcolancini.it/2026/blog-security-logging-cloud-environments-kubernetes/), adapted to a self-managed Talos cluster. On a self-managed cluster nothing is collected unless we collect it, and the node is only a short buffer: logs on it vanish when a pod is evicted or rotated.

| Source | What it answers | How it is collected here | Status |
|---|---|---|---|
| Metrics (kubelet, cAdvisor, kube-state-metrics) | Restarts, OOM kills, Pending pods, PVCs filling, node pressure | `otel-cluster` scrapes them, remote write to GreptimeDB `metrics` | Collected |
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
  collector -- remote write --> greptime[(GreptimeDB)]
  vmalert -- PromQL --> greptime
  vmalert -- "/api/v2/alerts" --> kubbot
```

Everything except the log agent runs in the `observability` namespace (PodSecurity `restricted`), deployed by its own Flux Kustomization from `apps/observability/` so a broken component can't block the rest of the cluster. The log agent needs `hostPath`, which even `baseline` forbids, so it will get its own namespace.

- **GreptimeDB** (`apps/observability/greptimedb/`): one standalone replica storing files on a `piraeus-scratch` volume. Losing the data with the node is accepted. One database per kind of data, each with its own TTL; the `greptimedb-bootstrap` CronJob creates them and keeps their TTLs in line with `bootstrap.sh`.
- **Auth:** one user per client in the SOPS Secret `greptimedb-users`, with the least mode it needs (`wo` for writers, `ro` for readers). GreptimeDB reloads the file when the Secret changes.
- **Network:** clients reach GreptimeDB through the Service on port 4000, which lands on the pod's HTTP API server (4006). Each client has an ingress rule in `apps/observability/greptimedb/ciliumnetworkpolicy.yaml`; the main server (health, metrics, debug endpoints) is reachable by kubelet probes only.
- **kube-state-metrics** (`apps/observability/kube-state-metrics/`): exposes the state of Kubernetes objects as metrics. It only watches the resources the rules need: the default list includes Secrets and ConfigMaps, and `list` on those returns their contents.
- **vmalert** (`apps/observability/vmalert/`): evaluates the rules in `rules/` every 30 s against GreptimeDB's PromQL API, as the `vmalert` user (`rw`: it also writes its alert state, `ALERTS` and `ALERTS_FOR_STATE`, and reads it back at startup so a restart doesn't reset `for:` timers). A plain Deployment, configured only by flags. It sends what fires to kubbot (`kubbot.kubbot.svc:9093`, Alertmanager's `/api/v2/alerts`) with a bearer token; kubbot posts it to the ops room and alerts when the always-firing Watchdog stops arriving.
- **otel-cluster** (`apps/observability/otel-cluster/`): an OpenTelemetry Collector (contrib) Deployment that scrapes every 30 s (kubelets and cAdvisor, kube-state-metrics, vmalert, cert-manager, itself) and remote-writes to GreptimeDB. It accepts no incoming connections.

### Decisions

- **Prometheus remote write, not OTLP, for metrics:** scraped Prometheus metrics stay Prometheus end to end, so names and the `job` and `instance` labels are exactly what PromQL rules expect. OTLP ingestion would translate names a second time and drop most resource attributes. Logs will use OTLP.
- **Kubelet TLS isn't verified:** Talos kubelets serve self-signed certificates, so there is nothing to verify against (metrics-server does the same). Enabling kubelet serving-certificate rotation would fix both.
- **No Alertmanager:** vmalert sends to kubbot, which implements Alertmanager's `/api/v2/alerts`. kubbot already deduplicates, reminds and survives restarts for its own checks, so every alert goes through one notification policy and shows up in `!problems`. Rules cover conditions (firing, then resolved) wherever a metric exists; one-off events such as CI runs stay kubbot notifications.
- **Rules drive the allowlist:** metrics have no severity level; "something went wrong" is computed from ordinary counters and gauges, often against their totals. So we keep what a rule or a real question uses and drop the rest, instead of keeping only error-looking metrics.

## Controlling cardinality

Every distinct label combination is a series GreptimeDB indexes and keeps in memory while it is active, however short the TTL. A TTL limits disk, not memory.

- **`sample_limit`** on every scrape job, counted after the relabel drops below and set about 1.5 times above what a target normally keeps: a target over the limit fails its whole scrape. Its data stops (`up` = 0) and `scrape_samples_post_metric_relabeling` shows how many samples it tried to send. Nothing partial is kept, so missing data never looks like healthy data.
- **`metric_relabel_configs`** drop series after the scrape:
  - kubelet: histogram buckets and `kubernetes_feature_enabled`.
  - cAdvisor: system cgroups (except the root, which gives node totals), pod-level aggregates (except network, which only exists per pod), virtual network interfaces, three unused metric families, and the `id` and `name` labels, which change on every container restart.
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
| `JobFailed` | warning | a Job not owned by a CronJob failed (until it's deleted) |
| `CronJobNotSucceeding` | warning | no success since the last schedule for an hour (failing or stuck), suspended ones excepted |
| `PVCFilling` | warning, critical | a mounted PVC under 15 % free for 15 m, under 5 % for 5 m |
| `PVCOutOfInodes` | critical | under 5 % of a mounted PVC's inodes free for 5 m |
| `CertificateExpiring` | critical | a certificate expires within 7 days: cert-manager renews at a third of the lifetime (~30 days for Let's Encrypt), so renewal has been failing for weeks |
| `CertificateNotReady` | warning | a certificate isn't Ready for an hour, e.g. never issued |

The always-firing `Watchdog` is never posted: kubbot alerts when it stops arriving. Pairs such as degraded and down, or the two `PVCFilling` severities, don't overlap, so a worsening problem escalates one alert instead of adding a second.

An alert's identity in kubbot is its label set, so rules keep labels that change for the same problem out of their result: `PVCFilling` groups by PVC because `instance` is the node and the pod can move, and the collector drops the `otel_scope_*` labels (`disable_scope_info`) because their version changes with every collector upgrade.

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

### Rotate the alerts token

vmalert and kubbot share one bearer token, stored twice because a pod can only use Secrets of its own namespace: `apps/observability/vmalert/secret.yaml` (`token`) and `apps/kubbot/alerts-secret.yaml` (`ALERTS_TOKEN`, at least 32 characters). Set the same new value in both with `just edit-secret <file>` and push them in one commit. kubbot reads the env var only at startup, so restart both pods after the push (`kubectl -n kubbot rollout restart deploy/kubbot`, same for `observability/vmalert`). Until both have the new value, kubbot answers 401 and vmalert logs send errors.

### Change a retention

Edit the TTLs in `apps/observability/greptimedb/bootstrap.sh`. The next CronJob run (every 10 minutes) applies them to the existing databases.

### Values changes take up to 30 minutes

Helm values live in ConfigMaps with a fixed name, so a values change doesn't change the HelmRelease and helm-controller only applies it at its next interval. To apply it at once: `flux reconcile hr <name> -n observability`.
