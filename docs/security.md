# Security

## Pod Security Standards

All workloads target the Kubernetes `restricted` Pod Security Standard. The following security context is applied to every app deployment.

### Full restricted (stateless/standard apps)

Used for: `norish`, `silverbullet`, `gatus`

```yaml
spec:
  securityContext:
    runAsNonRoot: true
    runAsUser: 1000
    fsGroup: 1000
    seccompProfile:
      type: RuntimeDefault
  containers:
    - securityContext:
        allowPrivilegeEscalation: false
        capabilities:
          drop: ["ALL"]
```

### Partial (apps requiring root)

Used for: `home-assistant` — needs root for hardware/device access.

```yaml
spec:
  securityContext:
    seccompProfile:
      type: RuntimeDefault
  containers:
    - securityContext:
        allowPrivilegeEscalation: false
        capabilities:
          drop: ["ALL"]
```

> `runAsNonRoot` is intentionally omitted. Add it back if the image ever supports non-root.

### Port 53 (DNS services)

Used for: `adguard-home` — needs `NET_BIND_SERVICE` to bind to port 53.

```yaml
spec:
  securityContext:
    seccompProfile:
      type: RuntimeDefault
  containers:
    - securityContext:
        allowPrivilegeEscalation: false
        capabilities:
          drop: ["ALL"]
          add: ["NET_BIND_SERVICE"]
```

## Pod Security Admission (PSA)

Talos enforces `baseline` cluster-wide. Namespaces then pick a level with labels:

| Level | Namespaces |
|-------|------------|
| `enforce: restricted` | birdnet-go, bookorbit, casasulgorgo, ddns, gatus, kubbot, kubsage, llama-cpp, marcods, matrix, norish, observability, radicle, silverbullet, tekton-ci, webauth (+ tekton-pipelines, tekton-pipelines-resolvers from upstream) |
| `warn` + `audit: restricted` (not compliant yet, or has hook/runner pods we can't vouch for) | adguard-home (root), zot (root), cert-manager, cnpg-system, kyverno, flux-system |
| `enforce: privileged` | home-assistant (`hostNetwork`, matter-server), piraeus-datastore |

New apps should start at `enforce: restricted`. To check whether a namespace can move up, ask kube-apiserver which
running pods would violate it (server-side dry run, changes nothing):

```bash
kubectl label --dry-run=server --overwrite ns <namespace> pod-security.kubernetes.io/enforce=restricted
```

No `Warning:` lines means it's safe to set `enforce: restricted` in the namespace manifest. Only running pods are
checked: Jobs/hook pods that come and go (Helm hooks, tofu-controller runners) aren't, which is why infrastructure
namespaces stay at `warn`.

## Secrets

Secrets are encrypted at rest using [SOPS](https://github.com/getsops/sops) with an age key. See [Secrets](secrets.md) for details.

## API audit log

kube-apiserver writes `/var/log/audit/kube/kube-apiserver.log` on nuc-101 (read with
`talosctl -n 192.168.0.101 read …`). Talos keeps 10 × 100 MB, so size limits retention, not the
30-day max age: the log-everything default filled a file every ~27 min (~4.5 h of history). The policy (`auditPolicy` in
`tofu/modules/talos/nodes.tf`) logs every write, every secret access and every request by a human at
`Metadata` level (who, what, when; no bodies). It skips lease renewals, events, health/discovery
endpoints and reads by service accounts, nodes and control-plane components: Talos' log-everything
default produced ~120 events/s on the smallest node.

## Network Policies

The `CiliumClusterwideNetworkPolicy` `default-deny` (`infrastructure/configs/cilium/default-deny.yaml`) puts every pod outside the platform namespaces (`kube-system`, `piraeus-datastore`, `cnpg-system`, `cert-manager`, `flux-system`, `default`) into default-deny for ingress and egress. Each app's own `CiliumNetworkPolicy` then allows only what it needs. Without the cluster-wide policy a pod that no policy selects, or one selected only for one direction, would be open: Cilium enforces a direction only once a rule with that direction selects the pod.

The cluster-wide policy has one empty rule per direction (`- {}`). An empty list (`ingress: []`) isn't the same: it serializes as no section at all, Cilium rejects the policy, and nothing is enforced. kubbot's `CiliumPolicyInvalid` alert reports a rejected policy.

The selector requires the `io.kubernetes.pod.namespace` label to exist before excluding namespaces with `NotIn`. `NotIn` alone also matches identities without that label: Cilium's `reserved:ingress` (the Gateway's Envoy) and `reserved:health`. Denying the Gateway's egress made it answer every site with 403 `Access denied`.

To see what a node enforces per pod, run `kubectl -n kube-system exec <cilium-pod> -c cilium-agent -- cilium-dbg endpoint list` and read the ingress and egress enforcement columns. The `CiliumEndpoint` objects don't carry it.

### Key rules

- **DNS egress** — every namespace allows egress to `kube-system/kube-dns` on UDP/TCP 53
- **Gateway ingress** — apps with an HTTPRoute allow `fromEntities: [ingress]` (Cilium's reserved entity for the Envoy proxy). A standard `namespaceSelector: {}` does **not** cover Gateway traffic
- **Cross-namespace egress** — apps explicitly allow egress to the namespaces they need.

### Adding a new app

1. Create `apps/<name>/ciliumnetworkpolicy.yaml`
2. Allow DNS egress + gateway ingress as a minimum
3. Add cross-namespace rules for postgres, valkey, etc. as needed
4. Add it to `apps/<name>/kustomization.yaml` resources

### Pattern reference

```yaml
apiVersion: cilium.io/v2
kind: CiliumNetworkPolicy
metadata:
  name: default
  namespace: myapp
spec:
  endpointSelector: {}
  ingress:
    - fromEntities:
        - ingress
  egress:
    - toEndpoints:
        - matchLabels:
            io.kubernetes.pod.namespace: kube-system
            k8s-app: kube-dns
      toPorts:
        - ports:
            - port: "53"
              protocol: UDP
            - port: "53"
              protocol: TCP
    - toEndpoints:
        - matchLabels:
            io.kubernetes.pod.namespace: cnpg-system
      toPorts:
        - ports:
            - port: "5432"
              protocol: TCP
```

## Node firewall

Network policies cover pods, not what listens on a node's own addresses: Talos services, and pods on the host network such as Cilium's. The Talos ingress firewall covers those. Its default action stays `accept`, and the `metrics-ingress` rule (`tofu/modules/talos/nodes.tf`) restricts the metrics listeners to the pod network (`10.244.0.0/16`) and the nodes, dropping everything else to them:

| Port | Listener | Protocol |
|---|---|---|
| 2381 | etcd metrics and health (control plane) | plain HTTP |
| 9962 | Cilium agent metrics | plain HTTP |
| 9963 | Cilium operator metrics | plain HTTP |
| 9964 | Cilium Envoy metrics | plain HTTP |
| 10257 | kube-controller-manager (control plane) | HTTPS, token and RBAC |
| 10259 | kube-scheduler (control plane) | HTTPS, token and RBAC |

Pod traffic to a node arrives from the pod's IP or, masqueraded, from a node's, so both are allowed. The rule lists no other port, so it can't lock anyone out of apid (50000), the Kubernetes API (6443) or the kubelet (10250); a default-deny firewall would need rules for all of those, and for Cilium's VXLAN (UDP 8472) between nodes. A new host-network listener needs its port added to the rule.

## Image signatures (Kyverno)

Kyverno (`infrastructure/controllers/kyverno`) runs two ImageValidatingPolicies:

- **`chains-signed-images`** (`infrastructure/configs/tekton/image-policy.yaml`), enforced: images from our
  registry need a Tekton Chains signature and provenance. See [CI/CD](cicd.md#build-sign-release).
- **`upstream-signed-images`** (`infrastructure/configs/kyverno/upstream-image-policy.yaml`), audit-only
  (`failurePolicy: Ignore`, never blocks): images of projects that sign with cosign keyless must carry a
  signature from that project's CI identity: Flux, Flux Operator, tofu-controller, CloudNativePG, Piraeus,
  Cilium, everything from `registry.k8s.io` (`krel-trust@k8s-releng-prod`), OpenTofu, Home Assistant,
  cloudflare-ddns, Kyverno (signatures in `ghcr.io/kyverno/signatures`). The list only holds identities
  verified against the running digests (Nov 2026). Other images aren't checked. Only `CREATE` goes through
  the webhook: operators re-apply unchanged workloads all the time, and checking every `UPDATE` overloaded
  the admission controller.

Results: `kubectl get policyreports -A` (one per namespace; `FAIL` rows name the pod and the message). The
reports controller rescans running pods hourly, so a report also covers pods admitted before a policy
existed, plus kube-system and kyverno, which never go through the webhook. Keyless checks are offline
against Sigstore's public TUF root, so Kyverno needs `world:443` egress (registries and their CDNs, TUF).

To add a project: verify its running digest first, then add a glob, an attestor and a validation:

```bash
cosign verify --certificate-identity-regexp '^https://github.com/<org>/' \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com <image>@<digest>
```

Not covered: cert-manager and Tekton sign with keys (their legacy `.sig`s didn't verify against the published
`cert-manager-pubkey-2021-09-20.pem` / `tektoncd/chains/tekton.pub`), Hubble UI and most app images are
unsigned. Once a project has a clean report for a while, its validation could move to an enforced policy
(scoped like `chains-signed-images`, without the infrastructure namespaces).

## Future improvements

- **Runtime security with [Tetragon](https://tetragon.io):** eBPF observability (and optional
  enforcement) through `TracingPolicy` resources, e.g. credential changes, kernel module loads,
  `mount`/`ptrace` calls, writes to sensitive files. Start observe-only (`action: Post`) and narrow
  noisy hooks (`tcp_connect`, `cap_capable`) with selectors. It runs from the Cilium Helm repo and
  needs `/sys/kernel/tracing` mounted plus `kernel.kptr_restrict = 1` on Talos (currently `2`, see
  `tofu/modules/talos/nodes.tf`).
- **Keyless registry pushes (zot workload identity):** zot v2.1.x can authenticate projected
  ServiceAccount tokens (`http.auth.bearer.oidc`, zot#3711), which would replace the static
  `registry-push` htpasswd credential. Blockers found (Nov 2026):
  - zot fetches the issuer's discovery and JWKS anonymously, with no static-JWKS option. Talos runs
    kube-apiserver with `--anonymous-auth=false`, so `https://192.168.0.100:6443/.well-known/openid-configuration`
    returns 401. Fixing it would need an `AuthenticationConfiguration` that allows anonymous access to
    only the two discovery paths, plus binding `system:service-account-issuer-discovery` to
    `system:unauthenticated`. That's a control-plane auth change.
  - Enabling `bearer` turns every push challenge into Bearer. zot's `/zot/auth/token` accepts only
    API keys or trusted JWTs, never htpasswd passwords, so `nix-build`, `sbom`, `release-image` and
    Chains must all switch in the same change. Anonymous pulls (containerd, Flux) are unaffected.
  - Chains only reads static credentials from `pipeline-runner`'s `secrets`. It needs a CronJob that
    refreshes a short-lived TokenRequest (`aud: registry.local.casasulgorgo.net`) into that Secret, or
    a zot API key.

  Revisit if zot gains a static JWKS file or authenticated discovery (worth a feature request). Then
  it becomes a projected token in the three tasks, plus the Chains token refresher.
