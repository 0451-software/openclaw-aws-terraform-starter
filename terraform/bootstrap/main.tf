terraform {
  required_version = ">= 1.6"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.75"
    }
  }
}

provider "aws" {
  region = var.region
}

variable "region" {
  description = "AWS region"
  type        = string
  default     = "us-east-2"
}

variable "project_name" {
  description = "Short name prefix for resources"
  type        = string
  default     = "openclaw"
}

variable "name_suffix" {
  description = "Short unique suffix to avoid S3 bucket name collisions (e.g. your initials + 2 digits)"
  type        = string
  validation {
    # S3 bucket naming rules, matching terraform/variables.tf so both roots
    # reject the same input with the same message.
    condition     = can(regex("^[a-z0-9][a-z0-9-]{1,28}[a-z0-9]$", var.name_suffix))
    error_message = "name_suffix must follow S3 bucket naming rules: lowercase letters, digits, and hyphens only, 3-30 characters, starting and ending with a letter or digit."
  }
}

variable "bucket_name" {
  description = "Override the S3 bucket name entirely (optional — leave blank to use project_name + name_suffix)"
  type        = string
  default     = ""
}

locals {
  bucket = var.bucket_name != "" ? var.bucket_name : "${var.project_name}-terraform-state-${var.name_suffix}"
}

# S3 access logging needs a second bucket plus its storage and request charges;
# CloudTrail data events are the opt-in audit path for this starter.
#tfsec:ignore:AVD-AWS-0089
resource "aws_s3_bucket" "tfstate" {
  bucket = local.bucket

  lifecycle {
    prevent_destroy = true
  }

  tags = {
    Name    = local.bucket
    Project = var.project_name
  }
}

resource "aws_s3_bucket_versioning" "tfstate" {
  bucket = aws_s3_bucket.tfstate.id

  versioning_configuration {
    status = "Enabled"
  }
}

# CMK would add a fixed monthly KMS key cost for a single state bucket;
# SSE-S3 (AES256) uses the AWS-managed key.
#tfsec:ignore:AVD-AWS-0132
resource "aws_s3_bucket_server_side_encryption_configuration" "tfstate" {
  bucket = aws_s3_bucket.tfstate.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
    bucket_key_enabled = true
  }
}

resource "aws_s3_bucket_public_access_block" "tfstate" {
  bucket                  = aws_s3_bucket.tfstate.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

# The lock table holds every state-lock record. It must outlive any
# `terraform destroy` in a child configuration, so it carries the same
# prevent_destroy guard as the state bucket.
# AWS-managed aws/dynamodb key encrypts the table; a CMK would add a fixed
# monthly key cost for a table that stores only lock rows.
#tfsec:ignore:AVD-AWS-0025
resource "aws_dynamodb_table" "tflock" {
  name         = "terraform-locks"
  billing_mode = "PAY_PER_REQUEST"
  hash_key     = "LockID"

  attribute {
    name = "LockID"
    type = "S"
  }

  server_side_encryption {
    enabled = true
  }

  # Point-in-time recovery is billed per GB-month of table size; this table
  # holds only ephemeral lock rows, so the cost is effectively zero.
  point_in_time_recovery {
    enabled = true
  }

  lifecycle {
    prevent_destroy = true
  }

  tags = {
    Name    = "terraform-locks"
    Project = "openclaw"
  }
}

output "bucket_name" {
  value = local.bucket
}

output "dynamodb_table" {
  value = aws_dynamodb_table.tflock.name
}
