terraform {
  required_version = ">= 1.11.0"

  backend "s3" {
    # Backend region is where the state bucket lives (pre-created, shared with
    # poc_1), not the deployment region. Resources are created in var.aws_region
    # (ap-south-1); a cross-region backend is normal for Terraform.
    bucket = "tf-statefile-bucket-29111999-new"
    key    = "poc_2/terraform.tfstate"
    region = "ap-southeast-2"

    encrypt      = true
    use_lockfile = true

    # kms_key_id is intentionally omitted: the state bucket already enforces
    # default SSE-S3 (AES256) with versioning enabled. Add kms_key_id here once
    # a bootstrap KMS key exists (TERRAFORM.md section 1).
  }

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }
}

provider "aws" {
  region = var.aws_region

  # Credentials come from the standard profile chain; never set access_key or
  # secret_key in the provider block (TERRAFORM.md section 5).
  default_tags {
    tags = local.default_tags
  }
}
