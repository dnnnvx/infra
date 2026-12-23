# RustFS (apps/rustfs) root credentials. Alphanumeric: they end up in env vars and S3 signatures.
resource "random_password" "rustfs_access_key" {
  length  = 20
  special = false
}

resource "random_password" "rustfs_secret_key" {
  length  = 40
  special = false
}

# Not reachable until Flux has deployed apps/rustfs: bootstrap with `-exclude=module.rustfs` first
provider "rustfs" {
  endpoint   = var.rustfs_endpoint
  access_key = random_password.rustfs_access_key.result
  secret_key = random_password.rustfs_secret_key.result
}

# Client keys live here, not in module "rustfs": the cluster's Secrets and flux-substitutions use
# them at bootstrap, and anything depending on the module would be skipped by -exclude=module.rustfs
# (Flux's deploy key included, since all bootstrap Secrets are one resource). The access key is the
# client name; the module creates each user with these keys once RustFS runs.
locals {
  # Apps whose CNPG cluster backs up to RustFS: each gets its own user and a Secret in its namespace
  cnpg_backup_apps = toset(["bookorbit", "norish"])
  rustfs_clients = setunion(
    ["nix-cache-read", "nix-cache-write", "nvd-mirror-write"],
    [for app in local.cnpg_backup_apps : "cnpg-backups-${app}"],
  )
  rustfs_credentials = {
    for name in local.rustfs_clients : name => {
      AWS_ACCESS_KEY_ID     = name
      AWS_SECRET_ACCESS_KEY = random_password.rustfs_clients[name].result
    }
  }
}

resource "random_password" "rustfs_clients" {
  for_each = local.rustfs_clients

  length  = 40
  special = false
}

# Same passwords, new address: without this, tofu would replace them and rotate the nix-cache keys.
moved {
  from = module.rustfs.random_password.clients
  to   = random_password.rustfs_clients
}

module "rustfs" {
  source = "../modules/rustfs"

  secret_keys      = { for name, key in random_password.rustfs_clients : name => key.result }
  cnpg_backup_apps = local.cnpg_backup_apps
}
