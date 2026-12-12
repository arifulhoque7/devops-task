# Plans both environments against a mocked AWS provider, so the configuration's
# security properties are checked in CI without an AWS account or credentials.
# Run: terraform init -backend=false && terraform test

mock_provider "aws" {
  mock_data "aws_caller_identity" {
    defaults = { account_id = "123456789012" }
  }
  mock_data "aws_vpc" {
    defaults = { id = "vpc-0123456789abcdef0" }
  }
  mock_data "aws_subnets" {
    defaults = { ids = ["subnet-0123456789abcdef0"] }
  }
  mock_data "aws_ssm_parameter" {
    defaults = { value = "ami-0123456789abcdef0" }
  }
  mock_data "aws_iam_openid_connect_provider" {
    defaults = { arn = "arn:aws:iam::123456789012:oidc-provider/token.actions.githubusercontent.com" }
  }
  mock_data "aws_iam_policy_document" {
    defaults = { json = "{}" }
  }
}

variables {
  app_image         = "ghcr.io/arifulhoque7/devops-task:1.0.1"
  github_repository = "arifulhoque7/devops-task"
}

run "staging" {
  command = plan

  variables {
    environment        = "staging"
    instance_type      = "t3.micro"
    log_retention_days = 7
  }

  assert {
    condition     = aws_instance.app.instance_type == "t3.micro"
    error_message = "staging must use t3.micro"
  }
  assert {
    condition     = aws_instance.app.metadata_options[0].http_tokens == "required" && aws_instance.app.metadata_options[0].http_put_response_hop_limit == 1
    error_message = "IMDSv2 must be required with hop limit 1"
  }
  assert {
    condition     = aws_instance.app.root_block_device[0].encrypted
    error_message = "root volume must be encrypted"
  }
  assert {
    condition     = alltrue([for r in aws_vpc_security_group_ingress_rule.http : r.from_port == 80 && r.to_port == 80 && r.ip_protocol == "tcp"])
    error_message = "the only inbound rule must be TCP 80 (no SSH)"
  }
  assert {
    condition     = toset([aws_vpc_security_group_egress_rule.https.from_port, aws_vpc_security_group_egress_rule.http.from_port]) == toset([443, 80])
    error_message = "outbound must be limited to 443 and 80"
  }
  assert {
    condition     = aws_cloudwatch_log_group.app.name == "/devops-task/staging/app" && aws_cloudwatch_log_group.app.retention_in_days == 7
    error_message = "staging log group must be /devops-task/staging/app with 7 days retention"
  }
  assert {
    condition     = toset(one(data.aws_iam_policy_document.app_logs.statement).actions) == toset(["logs:CreateLogStream", "logs:PutLogEvents", "logs:DescribeLogStreams"])
    error_message = "the instance role may only write logs"
  }
  assert {
    condition     = contains(flatten([for c in one(data.aws_iam_policy_document.github_assume.statement).condition : c.values]), "repo:arifulhoque7/devops-task:environment:staging")
    error_message = "the deploy role must trust only this repository's staging environment"
  }
  assert {
    condition     = strcontains(aws_instance.app.user_data, "/usr/local/bin/deploy.sh 'ghcr.io/arifulhoque7/devops-task:1.0.1'") && strcontains(aws_instance.app.user_data, "AWSLOGS_GROUP=/devops-task/staging/app")
    error_message = "user data must start the image and ship logs to the staging log group"
  }
}

run "production" {
  command = plan

  variables {
    environment        = "production"
    instance_type      = "t3.small"
    log_retention_days = 30
  }

  assert {
    condition     = aws_instance.app.instance_type == "t3.small"
    error_message = "production must use t3.small"
  }
  assert {
    condition     = aws_cloudwatch_log_group.app.name == "/devops-task/production/app" && aws_cloudwatch_log_group.app.retention_in_days == 30
    error_message = "production log group must be /devops-task/production/app with 30 days retention"
  }
  assert {
    condition     = contains(flatten([for c in one(data.aws_iam_policy_document.github_assume.statement).condition : c.values]), "repo:arifulhoque7/devops-task:environment:production")
    error_message = "the production deploy role must trust only the production environment"
  }
  assert {
    condition     = aws_iam_role.deploy.name == "devops-task-production-github-deploy" && aws_security_group.app.name == "devops-task-production-app"
    error_message = "resource names must carry the environment"
  }
}

run "rejects_unknown_environment" {
  command = plan

  variables {
    environment = "dev"
  }

  expect_failures = [var.environment]
}
