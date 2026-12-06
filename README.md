# openclaw-aws-terraform-starter

Terraform + GitHub Actions for deploying [OpenClaw](https://github.com/openclaw/openclaw) on AWS EC2 with security hardening and automatic TLS.

**Estimated cost:** ~$20/month (t3.small + 20GB gp3 + Elastic IP)

## Prerequisites

- AWS account with permissions for EC2, VPC, EIP, S3, DynamoDB, Route 53, IAM, CloudWatch, SNS, and Budgets
- Permission to create an IAM OIDC provider and role for GitHub Actions
- An existing EC2 key pair for SSH access
- A Route 53 hosted zone for your domain
- Terraform ≥ 1.6 in both `terraform/` and `terraform/bootstrap/`
- AWS CLI v2 on your workstation, with credentials, for the bootstrap and teardown steps

The deployment region comes from the `region` variable, which defaults to `us-east-2`. The workflows do not pass a region variable, so change the default in `terraform/variables.tf` if you deploy elsewhere. The `AWS_REGION` secret sets the region for the OIDC credentials only.

## Getting Started

### 1. Bootstrap remote state (local)

Fork this repo, clone it, then provision the S3 bucket and DynamoDB table for Terraform remote state:

```bash
cd terraform/bootstrap/
terraform init
terraform apply -var="name_suffix=your-suffix"
# your-suffix: lowercase letters, digits, and hyphens only, 3-30 characters,
# starting and ending with a letter or digit (e.g. gs08). It becomes part of
# the bucket name openclaw-terraform-state-<suffix>, so it must be unique.
```

This step creates the state bucket and the lock table. Both resources are protection-enabled (`prevent_destroy = true`).

### 2. Configure GitHub Actions

The workflows use GitHub OIDC. They assume an IAM role and never store long-lived AWS access keys.

Add these secrets to your fork (**Settings → Secrets and variables → Actions**):

| Secret | Value |
|--------|-------|
| `AWS_ROLE_ARN` | IAM role ARN for OIDC (required) |
| `NAME_SUFFIX` | Your bootstrap suffix (required — the backend bucket name is resolved from it) |
| `AWS_REGION` | Region for the OIDC credentials, e.g. `us-east-2` (optional) |
| `OPERATOR_IP` | Your public IP in CIDR, e.g. `1.2.3.4/32` |
| `EC2_KEY_NAME` | Name of an existing EC2 key pair |
| `OPENCLAW_DOMAIN` | Domain for OpenClaw, e.g. `openclaw.example.com` |
| `HOSTED_ZONE_NAME` | Route 53 hosted zone, e.g. `example.com` |
| `BUDGET_ALERT_EMAIL` | Email for cost alerts |

The reusable workflows also declare `ORG_PAT`, which clones private Terraform modules. This repository has no private modules, so leave it unset.

The workflow passes each secret to Terraform only when you set it. Terraform requires a value for every secret listed without "(optional)", and fails with "No value for required variable" when one is missing.

#### Create the OIDC role

1. In IAM, add an identity provider for `https://token.actions.githubusercontent.com` with audience `sts.amazonaws.com`.
2. Create a role with this trust policy. Replace `<ACCOUNT_ID>`, `<owner>`, and `<repo>`.

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Principal": {
        "Federated": "arn:aws:iam::<ACCOUNT_ID>:oidc-provider/token.actions.githubusercontent.com"
      },
      "Action": "sts:AssumeRoleWithWebIdentity",
      "Condition": {
        "StringEquals": {
          "token.actions.githubusercontent.com:aud": "sts.amazonaws.com"
        },
        "StringLike": {
          "token.actions.githubusercontent.com:sub": [
            "repo:<owner>/<repo>:pull_request",
            "repo:<owner>/<repo>:environment:production"
          ]
        }
      }
    }
  ]
}
```

The plan job runs without an environment, so its subject is `repo:<owner>/<repo>:pull_request`. The apply job declares `environment: production`, and GitHub replaces the ref with the environment in the subject — that is why the second pattern is `:environment:production` and not `:ref:refs/heads/main`.

If the role cannot assume, read the `sub` value GitHub prints in the error and match it exactly. Repositories created recently use an immutable subject that also carries the owner and repository IDs.

3. Attach a permissions policy that covers the services the configuration manages: S3 and DynamoDB for remote state, EC2/VPC/security groups/Elastic IP, IAM roles and instance profiles, Route 53 records, SNS, CloudWatch alarms, and Budgets. Scope it to this account and tag the role so an operator can review it.

#### Environment and first run

Create a **`production`** environment in your fork (**Settings → Environments → New environment**). The apply workflow runs in this environment.

Add required reviewers to `production` before your first merge. A merge that touches `terraform/**` runs `terraform apply -auto-approve` immediately and creates billable resources; the environment reviewers are the only brake.

GitHub disables workflows on forks. Open the **Actions** tab of your fork and click *I understand my workflows, go ahead and enable them* before you open a pull request.

Open a pull request to `main`. The plan workflow posts the plan as a comment for pull requests that touch Terraform files.

### 3. Onboard OpenClaw

The instance installs OpenClaw on first boot, which takes several minutes. Wait for cloud-init to finish before you connect:

```bash
ssh -i ~/.ssh/<your-key>.pem openclaw@<elastic-ip> \
  'cloud-init status --wait && tail -5 /var/log/user-data.log'
```

Then run the onboarding wizard:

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

Contributors can reproduce every lint gate locally without AWS credentials. Run `terraform init` and `tflint --init` once per module first, because both download providers and plugins:

```bash
terraform fmt -check -recursive
(cd terraform && terraform init -backend=false && terraform validate && tflint --init && tflint)
(cd terraform/bootstrap && terraform init -backend=false && terraform validate && tflint --init && tflint)
tfsec terraform
tfsec terraform/bootstrap
shellcheck -s bash terraform/user_data.sh
```

The lint workflow does not run `terraform validate`; the plan workflow does, and that one needs the OIDC role.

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
| `name_suffix` | Unique suffix for S3 bucket names — lowercase letters, digits, hyphens, 3-30 characters, e.g. `gs08` | _(required)_ |
| `region` | AWS region | `us-east-2` |
| `instance_type` | EC2 instance type | `t3.small` |
| `my_ip` | Your IP in CIDR — SSH allowlist | _(required)_ |
| `key_name` | Name of existing EC2 key pair that grants SSH | _(required)_ |
| `domain` | Domain/subdomain for OpenClaw | _(required)_ |
| `hosted_zone_name` | Route 53 hosted zone name | _(required)_ |
| `budget_alert_email` | Email for monthly cost alerts | _(required)_ |
| `budget_limit_usd` | Monthly budget threshold in USD | `25` |
| `openclaw_ssh_public_key` | Optional public key for an extra `openclaw-ssh` key pair. Accepts `ssh-rsa`, `ssh-ed25519`, or `ecdsa-sha2-nistp256` keys | `""` |

When `openclaw_ssh_public_key` is empty, Terraform creates no extra key pair. The key pair named by `key_name` grants SSH access. The workflows do not pass this variable, so set it with a local `terraform apply` only.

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
- The `openclaw` account is not in the `sudo` group and has a locked password. Its only root path is the scoped command allowlist under [Root access](#root-access).

## Updating OpenClaw

To update OpenClaw, SSH onto the instance and run:

```bash
ssh -i ~/.ssh/<your-key>.pem openclaw@<elastic-ip>
openclaw update
```

If the Terraform config needs a change (e.g. a new instance type or security group rule), push the change to `main`. The apply workflow runs `terraform apply -auto-approve` after the `production` environment gate.

## Restoring from Backup

Run these commands on the instance, as the `openclaw` user. The archive members are relative to `/home/openclaw`, so extract there:

```bash
# List available backups
aws s3 ls s3://<project-name>-backups-<name_suffix>/backups/

# Download and extract a specific backup
aws s3 cp s3://<project-name>-backups-<name_suffix>/backups/<backup-timestamp>.tar.gz /tmp/openclaw-backup.tar.gz
tar -xzf /tmp/openclaw-backup.tar.gz -C /home/openclaw/

# Restart OpenClaw to pick up restored config
sudo systemctl restart openclaw
```

The archive does not contain `openclaw.json`. That file holds secrets and credentials, and the backup excludes it by design. Recreate it with `openclaw onboard`, or restore it from your secret store, before you restart.

## Backup System

OpenClaw backs up its config to S3 daily at 03:00 UTC. A systemd timer (`openclaw-backup.timer`) runs the backup script as the `openclaw` user. The script uploads a `.tar.gz` archive to `s3://<project-name>-backups-<name_suffix>/backups/`. The archive excludes `openclaw.json` (secrets), `logs/`, `media/`, and `workspace/`.

The bootstrap runs one backup at the end of the first boot. That run proves the S3 and CloudWatch path on a new instance and gives the alarm real data from the start.

The bucket uses SSE-S3 (AES256) default encryption, blocks all public access, and enforces object ownership. The lifecycle policy expires current objects after 30 days and noncurrent versions after 30 days. Versioning stays enabled. Default encryption applies to objects written after the setting exists; S3 does not re-encrypt older objects in place.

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

SNS sends one email per subscription per state change. Each alarm can also send a recovery email, because every alarm sets `ok_actions`. Confirm the SNS email subscription once, or no alarm mail arrives.

The disk and memory alarms read the `CWAgent` namespace. The agent publishes `disk_used_percent` with `InstanceId`, `path`, and `fstype` dimensions because the agent config sets `drop_device`, so the alarm matches the published series.

## Root access

The `openclaw` account has no general sudo access. It has a scoped passwordless sudoers entry for these commands only:

```bash
sudo systemctl restart openclaw
sudo systemctl status openclaw
sudo systemctl restart caddy
sudo systemctl status caddy
sudo journalctl -u openclaw
```

For any other root task, use SSM Session Manager, then run `sudo -i`. The instance profile grants SSM access. If the AMI does not ship the SSM agent, install it as root first:

```bash
snap install amazon-ssm-agent --classic
systemctl enable --now snap.amazon-ssm-agent.amazon-ssm-agent.service
```

Do not plan on the EC2 serial console: the `openclaw` account has no password, so the console cannot log in.

## Upgrading an existing deployment

Terraform sends new `user_data` to an existing instance but AWS does not re-run it: cloud-init runs once per instance. A `terraform apply` that changes `user_data` stops and starts the instance, and the script does not run again.

This release changes three things the script writes. Apply them by hand on an existing instance, or rebuild the instance and run `openclaw onboard` again, because the config file is excluded from the backups. Run these commands as root (SSM session, then `sudo -i`). The 30-day lifecycle rule also takes effect at the next apply, so backups older than 30 days are deleted then.

```bash
# 1. Scoped sudoers allowlist, replacing the removed blanket rule
cat > /etc/sudoers.d/openclaw-ops <<'EOF'
openclaw ALL=(root) NOPASSWD: /usr/bin/systemctl restart openclaw, /usr/bin/systemctl status openclaw, /usr/bin/systemctl restart caddy, /usr/bin/systemctl status caddy, /usr/bin/journalctl -u openclaw
EOF
chmod 440 /etc/sudoers.d/openclaw-ops
gpasswd -d openclaw sudo

# 2. Recreate /home/openclaw/bin/openclaw-backup.sh from terraform/user_data.sh, then run it once as openclaw
sudo -u openclaw /home/openclaw/bin/openclaw-backup.sh

# 3. Add "drop_device": true to the disk block in the CloudWatch agent config, then restart it
systemctl restart amazon-cloudwatch-agent
```

Check the first step with `sudo -l -U openclaw`, which lists the allowed commands.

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
- Confirm the SNS email subscription (**SNS → Topics → `<project_name>-alerts` → Subscriptions**) shows `Confirmed`. An unconfirmed subscription receives nothing.
- Test metric submission manually, from a shell with the instance region:

  ```bash
  INSTANCE_ID=$(curl -s -H "X-aws-ec2-metadata-token: $(curl -sX PUT 'http://169.254.169.254/latest/api/token' -H 'X-aws-ec2-metadata-token-ttl-seconds: 60')" http://169.254.169.254/latest/meta-data/instance-id)
  aws cloudwatch put-metric-data --region us-east-2 --namespace CWAgent \
    --metric-name mem_used_percent --value 50 --dimensions InstanceId="$INSTANCE_ID"
  ```

### Backup script fails

- Verify the IAM instance profile has S3 permissions (checked in the `openclaw-s3-backups` policy)
- Run the backup script manually to see error output: `/home/openclaw/bin/openclaw-backup.sh`
- Ensure the S3 bucket exists and the instance can reach it: `aws s3 ls s3://<project-name>-backups-<name_suffix>/` (add `--region <region>`)
- Check the systemd timer, as the `openclaw` user: `systemctl --user list-timers` (from a root shell: `sudo -u openclaw XDG_RUNTIME_DIR=/run/user/$(id -u openclaw) systemctl --user list-timers`)
- Read the backup log: `journalctl --user -u openclaw-backup` (from a root shell: `sudo -u openclaw journalctl --user -u openclaw-backup`)

### Terraform plan/apply fails in CI

- Verify `NAME_SUFFIX` matches the suffix used during bootstrap. Without it, `terraform init` targets the placeholder bucket `openclaw-terraform-state-YOURSUFFIX` and fails.
- Confirm `AWS_ROLE_ARN` holds a valid OIDC role ARN.
- Confirm the role trust policy lists `repo:<owner>/<repo>:pull_request` for the plan job and `repo:<owner>/<repo>:environment:production` for the apply job.
- Confirm the `production` environment exists and that you approved the run if it requires reviewers.
- Check that the bootstrap state bucket and lock table still exist. Both are protection-enabled.

## Teardown

Run the teardown from your workstation, with AWS credentials that can delete the resources, and with `terraform.tfvars` present (copy `terraform/example.tfvars`).

```bash
cd terraform/
# The backend bucket name is not interpolated in main.tf; point init at the real bucket.
terraform init -backend-config="bucket=openclaw-terraform-state-<your-suffix>"
terraform destroy -var-file=terraform.tfvars
```

The state bucket and the lock table have `prevent_destroy = true`. To remove them:

1. Delete both `lifecycle` blocks in `terraform/bootstrap/main.tf` (the state bucket and the lock table).
2. Empty the versioned state bucket, including every object version and delete marker.
3. Run `terraform destroy` inside `terraform/bootstrap/`.

The empty step is required. A versioned bucket cannot be deleted while it holds object versions, and `prevent_destroy` does not cover the bucket's contents.
