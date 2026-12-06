# openclaw-aws-terraform-starter

Terraform + GitHub Actions for deploying [OpenClaw](https://github.com/openclaw/openclaw) on AWS EC2 with security hardening and automatic TLS.

**Estimated cost:** ~$20/month (t3.small + 20GB gp3 + Elastic IP)

## Prerequisites

- AWS account with permissions for EC2, VPC, EIP, S3, DynamoDB, Route 53, IAM, CloudWatch, SNS, and Budgets
- An existing EC2 key pair for SSH access
- A Route 53 hosted zone for your domain
- Terraform ≥ 1.6 (for the local bootstrap step only)

## Getting Started

### 1. Bootstrap remote state (local)

Fork this repo, clone it, then provision the S3 bucket and DynamoDB table for Terraform remote state:

```bash
cd terraform/bootstrap/
terraform init
terraform apply -var="name_suffix=YOUR_SUFFIX"
# YOUR_SUFFIX: short unique string, e.g. initials + 2 digits (gs08)
```

This step creates the state bucket and the lock table. Both resources are protection-enabled.

### 2. Configure GitHub Actions

The workflows use GitHub OIDC. They assume an IAM role and never store long-lived AWS access keys.

Add these secrets to your fork (**Settings → Secrets and variables → Actions**):

| Secret | Value |
|--------|-------|
| `AWS_ROLE_ARN` | IAM role ARN for OIDC (required) |
| `AWS_REGION` | AWS region, e.g. `us-east-2` (optional) |
| `NAME_SUFFIX` | Must match your bootstrap suffix (optional) |
| `OPERATOR_IP` | Your public IP in CIDR, e.g. `1.2.3.4/32` (optional) |
| `EC2_KEY_NAME` | Name of an existing EC2 key pair (optional) |
| `OPENCLAW_DOMAIN` | Domain for OpenClaw, e.g. `openclaw.example.com` (optional) |
| `HOSTED_ZONE_NAME` | Route 53 hosted zone, e.g. `example.com` (optional) |
| `BUDGET_ALERT_EMAIL` | Email for cost alerts (optional) |

The workflow passes each optional secret to Terraform only when you set it. Terraform still requires values for `my_ip`, `key_name`, `domain`, `hosted_zone_name`, and `budget_alert_email`.

The IAM role needs a trust policy for the GitHub OIDC provider. Set these trust values:

- Principal: `token.actions.githubusercontent.com`
- Action: `sts:AssumeRoleWithWebIdentity`
- Condition: allow `repo:<owner>/<repo>:ref:refs/heads/main` and `repo:<owner>/<repo>:pull_request`

Replace `<owner>/<repo>` with your fork. The plan job runs on pull requests and needs the `pull_request` condition. The apply job runs on `main`.

Create a **`production`** environment in your fork (**Settings → Environments → New environment**). The apply workflow runs in this environment. Add required reviewers to the environment if you want manual approval.

Open a pull request to `main`. The plan workflow posts the plan as a comment. Apply runs on push to `main`.

### 3. Onboard OpenClaw

Once the instance is up:

```bash
ssh -i ~/.ssh/<your-key>.pem openclaw@<elastic-ip>
openclaw onboard
```

`<your-key>` is the key pair named by `key_name`.

---

## CI

The repository has three GitHub Actions workflows:

| Workflow | Trigger | AWS credentials |
|----------|---------|-----------------|
| Terraform Lint | Pull requests and pushes that touch `terraform/**` | None |
| Terraform Plan | Pull requests that touch `terraform/**` | `AWS_ROLE_ARN` (OIDC) |
| Terraform Apply | Push to `main` for Terraform changes, or manual dispatch with `confirm=apply` | `AWS_ROLE_ARN` (OIDC) |

Terraform Lint runs `terraform fmt -check -recursive`, `tflint`, and `tfsec` on `terraform/` and `terraform/bootstrap/`. It also runs `shellcheck` on `terraform/user_data.sh`.

Terraform Plan posts the plan as a pull request comment. Terraform Apply runs in the `production` environment.

Contributors can reproduce every lint gate locally without AWS credentials:

```bash
terraform fmt -check -recursive
(cd terraform && terraform init -backend=false && terraform validate)
(cd terraform/bootstrap && terraform init -backend=false && terraform validate)
(cd terraform && tflint)
tfsec terraform
shellcheck -s bash terraform/user_data.sh
```

## Architecture

```
Internet
    │
    ▼
AWS Security Group
    ├── Port 22  (SSH)   — operator IP only
    ├── Port 80  (HTTP)  — 0.0.0.0/0 (ACME challenge redirect)
    └── Port 443 (HTTPS) — operator IP only
         │
         ▼
    EC2 t3.small — Ubuntu 24.04 LTS
    ├── Caddy          (reverse proxy + automatic TLS)
    ├── OpenClaw       (loopback-only, port 18789)
    ├── fail2ban       (SSH brute-force protection)
    └── UFW            (host firewall)
```

## Installed tooling

The bootstrap script runs as root on first boot and installs:

- Caddy (HTTPS reverse proxy) and fail2ban
- OpenClaw, installed natively for the `openclaw` user, with a `openclaw.service` systemd unit
- AWS CLI v2 and the CloudWatch Agent
- `gh` (GitHub CLI), `op` (1Password CLI), and Terraform
- An `openclaw-backup.timer` user timer that runs the S3 backup daily at 03:00 UTC
- An empty `~/source` directory for repository clones

## Variables

| Variable | Description | Default |
|----------|-------------|---------|
| `project_name` | Prefix for all AWS resource names | `openclaw` |
| `name_suffix` | Unique suffix for S3 bucket names (e.g. `gs08`) | _(required)_ |
| `region` | AWS region | `us-east-2` |
| `instance_type` | EC2 instance type | `t3.small` |
| `my_ip` | Your IP in CIDR — SSH allowlist | _(required)_ |
| `key_name` | Name of existing EC2 key pair that grants SSH | _(required)_ |
| `domain` | Domain/subdomain for OpenClaw | _(required)_ |
| `hosted_zone_name` | Route 53 hosted zone name | _(required)_ |
| `budget_alert_email` | Email for monthly cost alerts | _(required)_ |
| `budget_limit_usd` | Monthly budget threshold in USD | `25` |
| `openclaw_ssh_public_key` | Optional public key for an extra `openclaw-ssh` key pair | `""` |

When `openclaw_ssh_public_key` is empty, Terraform creates no extra key pair. The key pair named by `key_name` grants SSH access.

## Security

- No long-lived AWS credentials in CI. The workflows use GitHub OIDC.
- SSH: key-only, root login disabled, max 3 auth tries
- EC2 Security Group: SSH and HTTPS restricted to the operator IP; HTTP open for the ACME challenge
- fail2ban: SSH jail (5 retries, 1-hour ban)
- UFW: default deny, only 22/80/443 open
- IMDSv2 enforced with hop limit 1
- EBS encrypted at rest, Terraform state encrypted in S3
- S3 backups encrypted at rest with SSE-S3 (AES256); public access fully blocked
- SNS alerts topic encrypted with `alias/aws/sns`

## Updating OpenClaw

To update OpenClaw, SSH onto the instance and run:

```bash
ssh -i ~/.ssh/<your-key>.pem openclaw@<elastic-ip>
openclaw update
```

If the Terraform config needs a change (e.g. new instance type or security group rule), push the change to `main`. The apply workflow updates the infrastructure.

## Restoring from Backup

If you need to restore OpenClaw config from an S3 backup:

```bash
# List available backups
aws s3 ls s3://<project-name>-backups-<name_suffix>/backups/

# Download and extract a specific backup
aws s3 cp s3://<project-name>-backups-<name_suffix>/backups/<backup-timestamp>.tar.gz /tmp/openclaw-backup.tar.gz
tar -xzf /tmp/openclaw-backup.tar.gz -C /home/openclaw/

# Restart OpenClaw to pick up restored config
sudo systemctl restart openclaw
```

## Backup System

OpenClaw backs up its config to S3 daily at 03:00 UTC. A systemd timer (`openclaw-backup.timer`) runs the backup script as the `openclaw` user. The script uploads a `.tar.gz` archive to `s3://<project-name>-backups-<name_suffix>/backups/`. The archive excludes secrets, logs, media, and workspace.

The bucket uses SSE-S3 (AES256) default encryption, blocks all public access, and enforces object ownership. The lifecycle policy expires current objects after 30 days and noncurrent versions after 30 days. Versioning stays enabled.

**Monitor backup health.** The backup script publishes `BackupSucceeded=1` to the `OpenClaw/Backup` namespace with dimension `Deployment=<project_name>-<name_suffix>`. It publishes the metric only after a successful S3 upload. The alarm `openclaw-backup-missing` fires when that metric is absent for 26 consecutive hours. The alarm uses a 3600-second period and 26 evaluations, with `treat_missing_data=breaching`.

The 26-hour window gives the daily job about a 2-hour margin past its 03:00 UTC run. If the timer dies or the script fails, the alarm fires about 26 hours after the last successful upload.

## Monitoring

The deployment creates these CloudWatch alarms. All of them notify the `${project_name}-alerts` SNS topic, which sends email to `budget_alert_email`. Alarm names use the `project_name` prefix, shown here as `openclaw`.

| Alarm | Metric | Fires when |
|-------|--------|------------|
| `openclaw-disk-used-high` | `CWAgent` `disk_used_percent` (`path=/`) | Root disk is at or above 70% |
| `openclaw-memory-high` | `CWAgent` `mem_used_percent` | Memory is at or above 80% for 15 minutes |
| `openclaw-cpu-high` | `AWS/EC2` `CPUUtilization` | CPU is at or above 80% for 15 minutes |
| `openclaw-network-in-anomaly` | `AWS/EC2` `NetworkIn` anomaly band | Inbound traffic stays above the 3-sigma band for 40 minutes |
| `openclaw-network-out-anomaly` | `AWS/EC2` `NetworkOut` anomaly band | Outbound traffic stays above the 3-sigma band for 30 minutes |
| `openclaw-backup-missing` | `OpenClaw/Backup` `BackupSucceeded` | No successful backup for 26 hours |

An AWS Budget named `${project_name}-monthly` also sends an email at 80% forecast and at 100% actual spend.

## Root access

The `openclaw` account has no general sudo access. It has a scoped passwordless sudoers entry for these commands only:

```bash
sudo systemctl restart openclaw
sudo systemctl status openclaw
sudo systemctl restart caddy
sudo systemctl status caddy
sudo journalctl -u openclaw
```

For any other root task, open an SSM Session Manager shell or the EC2 serial console, then run `sudo -i`.

## Troubleshooting

### SSH access denied

- Verify your public IP has not changed (check [ifconfig.me](https://ifconfig.me))
- Confirm the `OPERATOR_IP` secret matches your current IP in CIDR notation (e.g. `1.2.3.4/32`)
- Ensure the security group allows port 22 from your IP

### OpenClaw not reachable after instance start

- Check that the Route 53 A record points to the correct Elastic IP
- Check Caddy status: `sudo systemctl status caddy`
- Check OpenClaw status: `sudo systemctl status openclaw`
- Check Caddy logs: open a root shell (see [Root access](#root-access)) and run `tail -f /var/log/caddy/access.log`
- Check OpenClaw logs: `sudo journalctl -u openclaw`

### CloudWatch alarms not firing

- Open a root shell (see [Root access](#root-access)) and run `systemctl status amazon-cloudwatch-agent`
- Verify the agent config: `cat /opt/aws/amazon-cloudwatch-agent/etc/amazon-cloudwatch-agent.json`
- Test metric submission manually: `aws cloudwatch put-metric-data --namespace CWAgent --metric-name mem_used_percent --value 50 --dimensions InstanceId=<instance-id>`

### Backup script fails

- Verify the IAM instance profile has S3 permissions (checked in the `openclaw-s3-backups` policy)
- Run the backup script manually to see error output: `/home/openclaw/bin/openclaw-backup.sh`
- Ensure the S3 bucket exists and the instance can reach it: `aws s3 ls s3://<project-name>-backups-<name_suffix>/`
- Check the systemd timer: `XDG_RUNTIME_DIR=/run/user/$(id -u) systemctl --user list-timers`

### Terraform plan/apply fails in CI

- Verify `NAME_SUFFIX` matches the suffix used during bootstrap
- Confirm `AWS_ROLE_ARN` holds a valid OIDC role ARN
- Confirm the role trust policy allows `token.actions.githubusercontent.com` for your repository and branch
- Confirm the `production` environment exists and the apply job can use it
- Check that the bootstrap state bucket and lock table still exist. Both are protection-enabled.

## Teardown

```bash
cd terraform/
terraform destroy -var-file=terraform.tfvars
```

The state bucket and the lock table are protection-enabled (`prevent_destroy = true`). To remove them, delete the `lifecycle` block in `terraform/bootstrap/main.tf`, then run `terraform destroy` inside `terraform/bootstrap/`.
