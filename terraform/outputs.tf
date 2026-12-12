output "instance_id" {
  description = "EC2 instance ID (set as the EC2_INSTANCE_ID variable of the GitHub environment)."
  value       = aws_instance.app.id
}

output "app_url" {
  description = "Public URL of the app (set as APP_URL in the GitHub environment)."
  value       = "http://${aws_eip.app.public_ip}"
}

output "deploy_role_arn" {
  description = "Role the GitHub deploy job assumes through OIDC (set as AWS_DEPLOY_ROLE_ARN)."
  value       = aws_iam_role.deploy.arn
}

output "log_group" {
  description = "CloudWatch Logs group with the app container logs."
  value       = aws_cloudwatch_log_group.app.name
}

output "ssm_session_command" {
  description = "Shell on the instance without SSH."
  value       = "aws ssm start-session --target ${aws_instance.app.id} --region ${var.aws_region}"
}
