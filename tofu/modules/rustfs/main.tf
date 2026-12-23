# Buckets and their clients on RustFS (apps/rustfs). Each client is a plain user with one
# bucket-scoped policy. Its secret key comes in from the caller (var.secret_keys), not from here:
# the cluster gets the keys at bootstrap, before RustFS runs and this module can be applied.

locals {
  read = ["s3:GetObject", "s3:GetBucketLocation", "s3:ListBucket"]
  write = concat(local.read, [
    "s3:PutObject",
    "s3:AbortMultipartUpload",
    "s3:ListBucketMultipartUploads",
    "s3:ListMultipartUploadParts",
  ])

  # client => bucket + actions
  clients = {
    # nix-build substitutes from the cache
    nix-cache-read = { bucket = rustfs_bucket.nix_cache.name, actions = local.read }
    # nix-build's push-cache step uploads (and signs) what the build produced
    nix-cache-write = { bucket = rustfs_bucket.nix_cache.name, actions = local.write }
    # the nvd-mirror CronJob uploads the NVD feeds; scans read them anonymously (below)
    nvd-mirror-write = { bucket = rustfs_bucket.nvd_mirror.name, actions = local.write }
  }
}

# NVD CVE feeds for vulnix in CI scans (vulnix --mirror), refreshed by the nvd-mirror CronJob, so
# scans don't download them over the internet on every run. Disposable: the CronJob refills it.
resource "rustfs_bucket" "nvd_mirror" {
  name          = "nvd-mirror"
  force_destroy = true
}

# vulnix fetches with plain HTTP GETs (no S3 signing), so reads are anonymous. The feeds are
# public data, and RustFS's S3 API is in-cluster and LAN-only. Objects only: no listing.
resource "rustfs_bucket_policy" "nvd_mirror" {
  bucket = rustfs_bucket.nvd_mirror.name
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect    = "Allow"
        Principal = { AWS = ["*"] }
        Action    = ["s3:GetObject"]
        Resource  = ["arn:aws:s3:::${rustfs_bucket.nvd_mirror.name}/*"]
      },
    ]
  })
}

# Nix binary cache for CI (docs/cicd.md). Disposable: anything missing is rebuilt.
resource "rustfs_bucket" "nix_cache" {
  name          = "nix-cache"
  force_destroy = true
}

resource "rustfs_bucket_lifecycle_configuration" "nix_cache" {
  bucket = rustfs_bucket.nix_cache.name
  rule = [
    {
      # Paths still in use are pushed again by the next build that has to rebuild them
      id     = "expire"
      status = "Enabled"
      expiration = {
        days = var.nix_cache_expiration_days
      }
      abort_incomplete_multipart_upload = {
        days_after_initiation = 1
      }
    },
  ]
}

resource "rustfs_policy" "clients" {
  for_each = local.clients

  name = each.key
  statement = [
    {
      effect   = "Allow"
      action   = each.value.actions
      resource = ["arn:aws:s3:::${each.value.bucket}", "arn:aws:s3:::${each.value.bucket}/*"]
    },
  ]
}

resource "rustfs_user" "clients" {
  for_each = local.clients

  access_key = each.key
  secret_key = var.secret_keys[each.key]
  status     = "enabled"

  policy = rustfs_policy.clients[each.key].name
}

# CNPG base backups and WAL (docs/storage.md#database-backups), one prefix per app. Not disposable:
# no force_destroy, and no lifecycle rule, because expiring objects by age would delete WAL that a
# kept backup still needs. The plugin's retentionPolicy removes old backups together with their WAL.
resource "rustfs_bucket" "cnpg_backups" {
  name = "cnpg-backups"
}

# Each app's user reaches only its own prefix, so a compromised database can't read or delete
# another app's backups. Delete is needed: the plugin enforces retention itself.
resource "rustfs_policy" "cnpg_backups" {
  for_each = var.cnpg_backup_apps

  name = "cnpg-backups-${each.key}"
  statement = [
    {
      effect   = "Allow"
      action   = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject", "s3:AbortMultipartUpload", "s3:ListMultipartUploadParts"]
      resource = ["arn:aws:s3:::${rustfs_bucket.cnpg_backups.name}/${each.key}/*"]
    },
    {
      effect    = "Allow"
      action    = ["s3:ListBucket", "s3:GetBucketLocation"]
      resource  = ["arn:aws:s3:::${rustfs_bucket.cnpg_backups.name}"]
      condition = { StringLike = { "s3:prefix" = ["${each.key}/*"] } }
    },
  ]
}

resource "rustfs_user" "cnpg_backups" {
  for_each = var.cnpg_backup_apps

  access_key = "cnpg-backups-${each.key}"
  secret_key = var.secret_keys["cnpg-backups-${each.key}"]
  status     = "enabled"

  policy = rustfs_policy.cnpg_backups[each.key].name
}
