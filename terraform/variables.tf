variable "region" {
  description = "AWS region to deploy into"
  type        = string
  default     = "us-east-2"
}

variable "instance_type" {
  description = "EC2 instance type"
  type        = string
  default     = "t3.small"
}

variable "my_ip" {
  description = "Your public IP in CIDR notation (e.g. 1.2.3.4/32) — used to allowlist SSH"
  type        = string
  validation {
    condition     = can(cidrhost(var.my_ip, 0))
    error_message = "my_ip must be a valid CIDR notation IP address (e.g. 1.2.3.4/32)."
  }
}

variable "key_name" {
  description = "Name of an existing EC2 key pair for SSH access"
  type        = string
}

variable "domain" {
  description = "Domain or subdomain to point at the instance (e.g. openclaw.example.com)"
  type        = string
}

variable "hosted_zone_name" {
  description = "Name of the existing Route 53 hosted zone (e.g. example.com)"
  type        = string
}

variable "project_name" {
  description = "Short name used to prefix AWS resources (S3 buckets, IAM roles, security groups)"
  type        = string
  default     = "openclaw"
}

variable "name_suffix" {
  description = "Short unique suffix to avoid S3 bucket name collisions (e.g. your initials + 2 digits: 'gs08')"
  type        = string
  validation {
    # S3 bucket naming rules: lowercase letters, digits, hyphens; 3-30 chars.
    condition     = can(regex("^[a-z0-9][a-z0-9-]{1,28}[a-z0-9]$", var.name_suffix))
    error_message = "name_suffix must follow S3 bucket naming rules: lowercase letters, digits, and hyphens only, 3-30 characters, starting and ending with a letter or digit."
  }
}

variable "budget_alert_email" {
  description = "Email address to notify when monthly cost exceeds the budget threshold"
  type        = string
}

variable "budget_limit_usd" {
  description = "Monthly budget threshold in USD — alert fires when forecasted cost exceeds this"
  type        = number
  default     = 25
  validation {
    condition     = var.budget_limit_usd > 0
    error_message = "budget_limit_usd must be greater than 0."
  }
}

variable "openclaw_ssh_public_key" {
  description = "Optional public key for an extra openclaw-ssh key pair; SSH is granted by key_name. Accepts ssh-rsa, ssh-ed25519, or ecdsa-sha2-nistp256 keys."
  type        = string
  default     = ""
  sensitive   = true
  validation {
    condition     = var.openclaw_ssh_public_key == "" || can(regex("^(ssh-rsa|ssh-ed25519|ecdsa-sha2-nistp256) ", var.openclaw_ssh_public_key))
    error_message = "openclaw_ssh_public_key must be empty or a valid SSH public key beginning with ssh-rsa, ssh-ed25519, or ecdsa-sha2-nistp256."
  }
}
