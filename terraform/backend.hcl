# Partial backend configuration for the Terraform S3 backend (Cloudflare R2).
# Committed because the bucket, key, and endpoint are not credentials; the
# access key pair comes from AWS_ACCESS_KEY_ID and AWS_SECRET_ACCESS_KEY.
#
# Usage: terraform init -backend-config=backend.hcl
bucket = "tfstate"
key    = "proxmox/terraform.tfstate"
region = "auto"

endpoints = {
  s3 = "https://a8a380e115e347966bdff4d344a81ba3.r2.cloudflarestorage.com"
}

skip_credentials_validation = true
skip_metadata_api_check     = true
skip_region_validation      = true
skip_requesting_account_id  = true
skip_s3_checksum            = true
use_path_style              = true
use_lockfile                = true
