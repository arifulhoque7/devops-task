locals {
  name = "${var.project}-${var.environment}"
}

# The default VPC keeps the footprint inside the free tier; see README for the
# production layout (private subnets behind an ALB).
data "aws_vpc" "default" {
  default = true
}

data "aws_subnets" "default" {
  filter {
    name   = "vpc-id"
    values = [data.aws_vpc.default.id]
  }
  filter {
    name   = "default-for-az"
    values = ["true"]
  }
}

# Latest Amazon Linux 2023 AMI, resolved through the public SSM parameter.
data "aws_ssm_parameter" "al2023_ami" {
  name = "/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64"
}

resource "aws_security_group" "app" {
  name        = "${local.name}-app"
  description = "HTTP to the app only. No SSH: operators use SSM Session Manager."
  vpc_id      = data.aws_vpc.default.id
}

resource "aws_vpc_security_group_ingress_rule" "http" {
  for_each = toset(var.allowed_http_cidrs)

  security_group_id = aws_security_group.app.id
  description       = "HTTP to the app container"
  cidr_ipv4         = each.value
  ip_protocol       = "tcp"
  from_port         = 80
  to_port           = 80
}

# Outbound is limited to web ports: the image registry, SSM, CloudWatch Logs
# and the package mirrors are all HTTPS (80 kept for package mirror redirects).
# trivy:ignore:AWS-0104 Registry, SSM and CloudWatch endpoints have no fixed IPs; VPC endpoints would remove this (see README).
resource "aws_vpc_security_group_egress_rule" "https" {
  security_group_id = aws_security_group.app.id
  description       = "HTTPS to AWS APIs, registry and package mirrors"
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
}

# trivy:ignore:AWS-0104 Package mirrors only; same reason as above.
resource "aws_vpc_security_group_egress_rule" "http" {
  security_group_id = aws_security_group.app.id
  description       = "HTTP to package mirrors"
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "tcp"
  from_port         = 80
  to_port           = 80
}

resource "aws_cloudwatch_log_group" "app" {
  name              = "/${var.project}/${var.environment}/app"
  retention_in_days = var.log_retention_days
}

resource "aws_instance" "app" {
  ami                    = data.aws_ssm_parameter.al2023_ami.value
  instance_type          = var.instance_type
  subnet_id              = data.aws_subnets.default.ids[0]
  vpc_security_group_ids = [aws_security_group.app.id]
  iam_instance_profile   = aws_iam_instance_profile.app.name

  # IMDSv2 only; hop limit 1 keeps containers on the bridge network away from
  # the instance credentials (only the Docker daemon on the host can reach them).
  metadata_options {
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
  }

  root_block_device {
    volume_type = "gp3"
    volume_size = var.root_volume_size_gb
    encrypted   = true
  }

  user_data = templatefile("${path.module}/user_data.sh.tftpl", {
    environment   = var.environment
    log_level     = var.log_level
    aws_region    = var.aws_region
    log_group     = aws_cloudwatch_log_group.app.name
    app_image     = var.app_image
    deploy_script = file("${path.module}/../scripts/deploy.sh")
  })

  tags = {
    Name = local.name
    App  = var.project
  }

  lifecycle {
    # After first boot the CD pipeline owns the running image, and a newer AMI
    # should be rolled out on purpose, not as a side effect of an unrelated apply.
    ignore_changes = [ami, user_data]
  }
}

# Stable public address that survives instance replacement.
resource "aws_eip" "app" {
  instance = aws_instance.app.id
  domain   = "vpc"
  tags = {
    Name = local.name
  }
}
