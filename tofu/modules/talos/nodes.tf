locals {
  cluster_endpoint = "https://${var.cluster_vip}:6443"

  controlplane_nodes = {
    for name, node in var.nodes : name => node
    if node.machine_type == "controlplane"
  }

  worker_nodes = {
    for name, node in var.nodes : name => node
    if node.machine_type == "worker"
  }

  controlplane_ips = [for name, node in local.controlplane_nodes : node.ip]
  worker_ips       = [for name, node in local.worker_nodes : node.ip]

  # Talos' default `cluster.network.podSubnets`, which this cluster keeps.
  pod_subnet = "10.244.0.0/16"

  # Control-plane metrics for the cluster collector (apps/observability/otel-cluster), on
  # control-plane nodes only: Talos rejects any etcd config on a worker. etcd's metrics are
  # otherwise only on its client port, which takes a client certificate: 2381 is plain HTTP with
  # metrics and health only. The scheduler and controller manager bind 127.0.0.1 by default; on
  # all addresses their HTTPS ports still authenticate and authorize each request (the collector
  # needs `get` on /metrics). The metrics-ingress firewall rule in shared_patches keeps the LAN
  # off all three.
  controlplane_metrics_patch = yamlencode({
    cluster = {
      etcd = {
        extraArgs = {
          "listen-metrics-urls" = "http://0.0.0.0:2381"
        }
      }
      controllerManager = {
        extraArgs = {
          "bind-address" = "0.0.0.0"
        }
      }
      scheduler = {
        extraArgs = {
          "bind-address" = "0.0.0.0"
        }
      }
    }
  })

  shared_patches = concat(
    [
      # Installer image + kernel args
      yamlencode({
        machine = {
          install = {
            image = data.talos_image_factory_urls.this.urls.installer
            extraKernelArgs = [
              "net.ifnames=0",
              "init_on_alloc=1",
              "init_on_free=1",
              "slab_nomerge",
              "pti=on",
            ]
          }
        }
      }),
      # Disable default CNI (Cilium installed separately)
      yamlencode({
        cluster = {
          network = {
            cni = {
              name = "none"
            }
          }
          proxy = {
            disabled = true
          }
        }
      }),
      # Allow scheduling on control planes
      yamlencode({
        cluster = {
          allowSchedulingOnControlPlanes = false
        }
      }),
      # an untuned kube-apiserver grew to ~2 GB and starved the node
      # (controllers lost leases, VIP dropped). Keep the watch cache
      # small and make Go's GC work before the cgroup/OOM limit is reached.
      yamlencode({
        cluster = {
          apiServer = {
            extraArgs = {
              "default-watch-cache-size" = "20"
            }
            env = {
              GOMEMLIMIT = "3000MiB"
            }
            # Request near its 7-day peak (2.4 GiB, 2026-12-23) so the scheduler counts it (Talos'
            # default is 512Mi); limit above GOMEMLIMIT so Go's GC works before the cgroup kills it.
            resources = {
              requests = { memory = "2Gi" }
              limits   = { memory = "4Gi" }
            }
            # Talos' default logs every request (~120 events/s, mostly lease renewals and
            # controllers' reads). Keep all writes, all secret access and everything humans do.
            # First matching rule wins.
            auditPolicy = {
              apiVersion = "audit.k8s.io/v1"
              kind       = "Policy"
              omitStages = ["RequestReceived"]
              rules = [
                { level = "None", resources = [{ group = "coordination.k8s.io", resources = ["leases"] }] },
                { level = "None", resources = [{ group = "", resources = ["events"] }, { group = "events.k8s.io", resources = ["events"] }] },
                { level = "None", nonResourceURLs = ["/healthz*", "/livez*", "/readyz*", "/version", "/openapi*", "/metrics", "/api", "/api/*", "/apis", "/apis/*"] },
                { level = "Metadata", resources = [{ group = "", resources = ["secrets"] }] },
                {
                  level      = "None"
                  verbs      = ["get", "list", "watch"]
                  userGroups = ["system:serviceaccounts", "system:nodes"]
                },
                {
                  level = "None"
                  verbs = ["get", "list", "watch"]
                  users = ["system:kube-controller-manager", "system:kube-scheduler", "system:apiserver"]
                },
                { level = "Metadata" },
              ]
            }
          }
        }
      }),
      # Disable cluster discovery
      yamlencode({
        cluster = {
          discovery = {
            enabled = false
          }
        }
      }),
      # Metrics listeners on the nodes, reachable only from pods and the nodes themselves: etcd
      # (2381), Cilium's agent, operator and Envoy (9962-9964, host network), the controller manager
      # (10257) and the scheduler (10259). The default action stays accept, so this drops traffic
      # to these ports from anywhere else and leaves every other port as it was; apid, the
      # Kubernetes API and the kubelet aren't listed, so it can't lock anyone out. Pod traffic
      # to a node arrives from the pod's IP or, masqueraded, from a node's: both are allowed.
      yamlencode({
        apiVersion = "v1alpha1"
        kind       = "NetworkRuleConfig"
        name       = "metrics-ingress"
        portSelector = {
          ports    = [2381, "9962-9964", 10257, 10259]
          protocol = "tcp"
        }
        ingress = concat(
          [{ subnet = local.pod_subnet }],
          [for name, node in var.nodes : { subnet = "${node.ip}/32" }],
        )
      }),
    ],
    [
      # Tetragon (a future improvement, see docs/security.md) needs this at 1 to read /proc/kallsyms.
      # Talos defaults to kptr_restrict=2 (hidden even from root); 1 allows root to read them.
      yamlencode({
        machine = {
          sysctls = {
            "kernel.kptr_restrict" = "2"
          }
        }
      }),
    ],
    var.extra_config_patches,
  )


}

data "talos_machine_configuration" "this" {
  for_each = var.nodes

  cluster_name       = var.cluster_name
  cluster_endpoint   = local.cluster_endpoint
  machine_type       = each.value.machine_type
  machine_secrets    = talos_machine_secrets.this.machine_secrets
  talos_version      = var.talos_version
  kubernetes_version = var.kubernetes_version

  docs     = false
  examples = false

  config_patches = concat(
    local.shared_patches,
    [
      local.node_patches[each.key],
      # HostnameConfig document — sets hostname without conflicting with v1alpha1 auto hostname
      yamlencode({
        apiVersion = "v1alpha1"
        kind       = "HostnameConfig"
        hostname   = each.key
        auto       = "off"
      }),
    ],
    each.value.machine_type == "controlplane" ? [local.controlplane_metrics_patch] : [],
    each.value.extra_patches,
  )
}

resource "talos_machine_configuration_apply" "this" {
  for_each = var.nodes

  client_configuration        = talos_machine_secrets.this.client_configuration
  machine_configuration_input = data.talos_machine_configuration.this[each.key].machine_configuration
  node                        = each.value.ip
  endpoint                    = coalesce(each.value.endpoint, each.value.ip)

  # "auto" means Talos decides whether to live-apply or reboot based on what changed.
  # # If a new system extension requires a reboot, all 4 nodes will reboot.
  apply_mode = "auto"
}

# Opt-in check (health_check_enabled): reading it blocks plan/apply until Talos reports the cluster
# healthy. Nothing consumes it on purpose: the k8s module can't wait for node readiness before it
# installs Cilium.
# tflint-ignore: terraform_unused_declarations
data "talos_cluster_health" "this" {
  count      = var.health_check_enabled ? 1 : 0
  depends_on = [talos_machine_bootstrap.this]

  client_configuration = talos_machine_secrets.this.client_configuration
  endpoints            = local.controlplane_ips
  control_plane_nodes  = local.controlplane_ips
  worker_nodes         = local.worker_ips

  timeouts = {
    read = "10m"
  }
}
