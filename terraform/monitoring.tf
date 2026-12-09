# ---------------------------------------------------------------------------
# CloudWatch Monitoring & SNS Alerts
# ---------------------------------------------------------------------------

# SNS Topic for alerts
# SSE via the AWS-managed SNS key — no extra key cost, no key policy to manage,
# and message bodies are encrypted at rest. A CMK would add a fixed monthly key
# cost for an alert topic (tfsec reports this as AVD-AWS-0095 plus the
# CMK check aws-sns-topic-encryption-use-cmk, which only resolves by its legacy
# ID).
#tfsec:ignore:aws-sns-topic-encryption-use-cmk
resource "aws_sns_topic" "alerts" {
  name              = "${var.project_name}-alerts"
  kms_master_key_id = "alias/aws/sns"

  tags = {
    Name    = "${var.project_name}-alerts"
    Project = "openclaw"
  }
}

resource "aws_sns_topic_subscription" "alerts_email" {
  topic_arn = aws_sns_topic.alerts.arn
  protocol  = "email"
  endpoint  = var.budget_alert_email
}

# Disk alarm (CWAgent namespace, fires at >= 70%)
# Note: device dimension intentionally omitted — disk_used_percent is per-path,
# and device names (e.g. nvme0n1p1) vary across instance types and OS versions.
# Including it would cause false negatives on non-matching device names.
resource "aws_cloudwatch_metric_alarm" "disk_used" {
  alarm_name          = "${var.project_name}-disk-used-high"
  comparison_operator = "GreaterThanOrEqualToThreshold"
  evaluation_periods  = 1
  metric_name         = "disk_used_percent"
  namespace           = "CWAgent"
  period              = 300
  statistic           = "Average"
  threshold           = 70
  alarm_description   = "Disk usage >= 70% on root volume"
  alarm_actions       = [aws_sns_topic.alerts.arn]
  ok_actions          = [aws_sns_topic.alerts.arn]
  treat_missing_data  = "notBreaching"
  dimensions = {
    InstanceId = aws_instance.openclaw.id
    path       = "/"
    fstype     = "ext4"
  }
  tags = {
    Project = "openclaw"
  }
}

# Memory alarm (CWAgent namespace, fires at >= 80%)
resource "aws_cloudwatch_metric_alarm" "memory_high" {
  alarm_name          = "${var.project_name}-memory-high"
  comparison_operator = "GreaterThanOrEqualToThreshold"
  evaluation_periods  = 3
  metric_name         = "mem_used_percent"
  namespace           = "CWAgent"
  period              = 300
  statistic           = "Average"
  threshold           = 80
  alarm_description   = "Memory >= 80% sustained for 15 minutes"
  alarm_actions       = [aws_sns_topic.alerts.arn]
  ok_actions          = [aws_sns_topic.alerts.arn]
  treat_missing_data  = "notBreaching"
  dimensions = {
    InstanceId = aws_instance.openclaw.id
  }
  tags = {
    Project = "openclaw"
  }
}

# CPU sustained alarm (>80% for 3 consecutive 5-min periods = 15 minutes sustained)
resource "aws_cloudwatch_metric_alarm" "cpu_high" {
  alarm_name          = "${var.project_name}-cpu-high"
  comparison_operator = "GreaterThanOrEqualToThreshold"
  evaluation_periods  = 3
  metric_name         = "CPUUtilization"
  namespace           = "AWS/EC2"
  period              = 300
  statistic           = "Average"
  threshold           = 80
  alarm_description   = "CPU >= 80% sustained for 15 minutes"
  alarm_actions       = [aws_sns_topic.alerts.arn]
  ok_actions          = [aws_sns_topic.alerts.arn]
  treat_missing_data  = "notBreaching"
  dimensions = {
    InstanceId = aws_instance.openclaw.id
  }
  tags = {
    Project = "openclaw"
  }
}

# Network In anomaly alarm
# Uses 3σ band (vs 2σ) and 10-min periods over 4 evaluation windows (40 min sustained)
# to avoid false positives from normal chat interaction bursts while still catching
# sustained anomalies like data exfil, crypto mining, or botnet traffic.
resource "aws_cloudwatch_metric_alarm" "network_in_anomaly" {
  alarm_name          = "${var.project_name}-network-in-anomaly"
  comparison_operator = "GreaterThanUpperThreshold"
  evaluation_periods  = 4
  threshold_metric_id = "e1"
  alarm_description   = "NetworkIn anomaly (>3σ above band sustained for 40 minutes)"
  alarm_actions       = [aws_sns_topic.alerts.arn]
  ok_actions          = [aws_sns_topic.alerts.arn]
  treat_missing_data  = "notBreaching"
  tags = {
    Project = "openclaw"
  }

  metric_query {
    id          = "e1"
    expression  = "ANOMALY_DETECTION_BAND(m1, 3)"
    label       = "NetworkIn (expected)"
    return_data = true
  }
  metric_query {
    id          = "m1"
    return_data = true
    metric {
      metric_name = "NetworkIn"
      namespace   = "AWS/EC2"
      period      = 600
      stat        = "Average"
      dimensions = {
        InstanceId = aws_instance.openclaw.id
      }
    }
  }
}

# Network Out anomaly alarm
# Uses 3σ band (vs 2σ) and 10-min periods over 3 evaluation windows (30 min sustained)
# to avoid false positives from normal chat interaction bursts while still catching
# sustained anomalies like data exfil, crypto mining, or botnet traffic.
resource "aws_cloudwatch_metric_alarm" "network_out_anomaly" {
  alarm_name          = "${var.project_name}-network-out-anomaly"
  comparison_operator = "GreaterThanUpperThreshold"
  evaluation_periods  = 3
  threshold_metric_id = "e1"
  alarm_description   = "NetworkOut anomaly (>3σ above band sustained for 30 minutes)"
  alarm_actions       = [aws_sns_topic.alerts.arn]
  ok_actions          = [aws_sns_topic.alerts.arn]
  treat_missing_data  = "notBreaching"
  tags = {
    Project = "openclaw"
  }

  metric_query {
    id          = "e1"
    expression  = "ANOMALY_DETECTION_BAND(m1, 3)"
    label       = "NetworkOut (expected)"
    return_data = true
  }
  metric_query {
    id          = "m1"
    return_data = true
    metric {
      metric_name = "NetworkOut"
      namespace   = "AWS/EC2"
      period      = 600
      stat        = "Average"
      dimensions = {
        InstanceId = aws_instance.openclaw.id
      }
    }
  }
}

# Backup freshness alarm.
# Replaces the previous AWS/S3 NumberOfObjects alarm: NumberOfObjects is a DAILY
# storage metric, so a 300s-period alarm with treat_missing_data=breaching sat in
# ALARM almost all day and still could not detect a failed backup while older
# objects remained in the bucket. Instead the backup script publishes
# OpenClaw/Backup BackupSucceeded=1 only after a successful upload; 26 missing
# hourly periods (a 26-hour grace window over a daily 03:00 UTC job) means no
# backup has succeeded and the alarm fires.
resource "aws_cloudwatch_metric_alarm" "backup_failure" {
  alarm_name          = "${var.project_name}-backup-missing"
  namespace           = "OpenClaw/Backup"
  metric_name         = "BackupSucceeded"
  statistic           = "Maximum"
  period              = 3600
  evaluation_periods  = 26
  comparison_operator = "LessThanThreshold"
  threshold           = 1
  treat_missing_data  = "breaching"
  alarm_description   = "No successful OpenClaw backup within the 26-hour grace window (daily 03:00 UTC job) — backup may be failing or the timer did not fire"
  alarm_actions       = [aws_sns_topic.alerts.arn]
  ok_actions          = [aws_sns_topic.alerts.arn]
  dimensions = {
    Deployment = "${var.project_name}-${var.name_suffix}"
  }
  tags = {
    Project = "openclaw"
  }
}
