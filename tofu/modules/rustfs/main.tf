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
