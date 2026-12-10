# ------------------------------------------------------------------------------
# Ansible transport bucket.
#
# amazon.aws.aws_ssm ships module code and task files to the target through S3
# presigned URLs, so the connection plugin needs a bucket even for shell tasks.
# This is deliberately NOT the Terraform state bucket: versioning is suspended
# and objects expire after a day, so transferred files (and anything secret that
# passes through a task) do not accumulate in version history.
# ------------------------------------------------------------------------------

data "aws_caller_identity" "current" {}

resource "aws_s3_bucket" "ansible_transfer" {
  bucket = "${var.name_prefix}-ansible-transfer-${data.aws_caller_identity.current.account_id}-${var.aws_region}"

  tags = {
    Name    = "${var.name_prefix}-ansible-transfer"
    Purpose = "ansible-ssm-file-transfer"
  }
}

resource "aws_s3_bucket_versioning" "ansible_transfer" {
  bucket = aws_s3_bucket.ansible_transfer.id

  # Suspended, not enabled: the SSM connection plugin documents that versioned
  # history keeps transferred module files indefinitely.
  versioning_configuration {
    status = "Suspended"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "ansible_transfer" {
  bucket = aws_s3_bucket.ansible_transfer.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
    bucket_key_enabled = true
  }
}

resource "aws_s3_bucket_public_access_block" "ansible_transfer" {
  bucket = aws_s3_bucket.ansible_transfer.id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_lifecycle_configuration" "ansible_transfer" {
  bucket = aws_s3_bucket.ansible_transfer.id

  rule {
    id     = "expire-transfer-objects"
    status = "Enabled"

    filter {}

    expiration {
      days = 1
    }

    abort_incomplete_multipart_upload {
      days_after_initiation = 1
    }
  }
}
