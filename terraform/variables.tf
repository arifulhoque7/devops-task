variable "aws_region" {
  description = "AWS region to deploy into."
  type        = string
  default     = "us-east-1"
}

variable "project" {
  description = "Name prefix for every resource."
  type        = string
  default     = "devops-task"
}

variable "environment" {
  description = "Deployment environment."
  type        = string

  validation {
    condition     = contains(["staging", "production"], var.environment)
    error_message = "environment must be staging or production."
  }
}

variable "instance_type" {
  description = "EC2 instance type."
  type        = string
  default     = "t3.micro"
}

variable "root_volume_size_gb" {
  description = "Root EBS volume size in GiB."
  type        = number
  default     = 20
}

variable "app_image" {
  description = "Image the instance starts with on first boot. Later releases are rolled out by the CD pipeline, not by Terraform."
  type        = string
}

variable "log_level" {
  description = "App LOG_LEVEL."
  type        = string
  default     = "info"
}

variable "allowed_http_cidrs" {
  description = "CIDR blocks allowed to reach the app on port 80."
  type        = list(string)
  default     = ["0.0.0.0/0"]
}

variable "log_retention_days" {
  description = "CloudWatch Logs retention for the app log group."
  type        = number
  default     = 14
}

variable "github_repository" {
  description = "GitHub repository (owner/name) whose deploy job may assume the deploy role."
  type        = string
}
