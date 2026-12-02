variable "project_name" {
  description = "Short project identifier used in resource names and tags."
  type        = string
  default     = "devops-care-guide"

  validation {
    condition = (
      can(regex("^[a-z0-9-]+$", var.project_name)) &&
      length(var.project_name) <= 30
    )
    error_message = "project_name must be at most 30 lowercase letters, digits, or hyphens."
  }
}

variable "environment" {
  description = "Deployment environment; separate state keys are used for staging and production."
  type        = string

  validation {
    condition     = contains(["staging", "production"], var.environment)
    error_message = "environment must be either staging or production."
  }
}

variable "aws_region" {
  description = "AWS region for the provider and all regional resources."
  type        = string
  default     = "us-east-1"
}

variable "vpc_id" {
  description = "VPC to use; null selects the account's default VPC."
  type        = string
  default     = null
  nullable    = true
}

variable "subnet_id" {
  description = "Subnet to use; null selects the lexicographically first subnet in the selected VPC."
  type        = string
  default     = null
  nullable    = true
}

variable "instance_type" {
  description = "EC2 instance type for the application host."
  type        = string
  default     = "t3.small"
}

variable "application_port" {
  description = "Host port allowed by the security group; the existing deployment maps it to container port 8000."
  type        = number
  default     = 8080

  validation {
    condition = (
      var.application_port == floor(var.application_port) &&
      var.application_port >= 1 &&
      var.application_port <= 65535
    )
    error_message = "application_port must be an integer between 1 and 65535."
  }
}

variable "allowed_application_cidrs" {
  description = "IPv4 CIDRs allowed to reach the application port. Restrict this for production."
  type        = list(string)
  default     = ["0.0.0.0/0"]

  validation {
    condition = (
      length(var.allowed_application_cidrs) > 0 &&
      alltrue([for cidr in var.allowed_application_cidrs : can(cidrnetmask(cidr))])
    )
    error_message = "allowed_application_cidrs must contain at least one valid IPv4 CIDR."
  }
}

variable "enable_ssh" {
  description = "Whether to add an SSH ingress rule. Disabled by default; prefer SSM Session Manager."
  type        = bool
  default     = false

  validation {
    condition = !var.enable_ssh || (
      var.ssh_key_name != null &&
      length(var.ssh_cidr_blocks) > 0
    )
    error_message = "When enable_ssh is true, set ssh_key_name and at least one restricted ssh_cidr_blocks entry."
  }
}

variable "ssh_key_name" {
  description = "Existing EC2 key pair name, required only when SSH is enabled."
  type        = string
  default     = null
  nullable    = true
}

variable "ssh_cidr_blocks" {
  description = "Explicit IPv4 source CIDRs for SSH when enable_ssh is true."
  type        = list(string)
  default     = []

  validation {
    condition     = alltrue([for cidr in var.ssh_cidr_blocks : can(cidrnetmask(cidr))])
    error_message = "ssh_cidr_blocks must contain valid IPv4 CIDRs."
  }
}

variable "associate_public_ip_address" {
  description = "Assign a public IPv4 address; requires a subnet with a route to an internet gateway for direct access."
  type        = bool
  default     = true
}

variable "ecr_repository_name" {
  description = "Existing ECR repository name from which the EC2 role may pull images."
  type        = string
  default     = "devops-care-guide"

  validation {
    condition     = can(regex("^[a-z0-9]+([._/-][a-z0-9]+)*$", var.ecr_repository_name))
    error_message = "ecr_repository_name must be a valid lowercase ECR repository name."
  }
}

variable "root_volume_size_gib" {
  description = "Encrypted gp3 root volume size in GiB."
  type        = number
  default     = 20

  validation {
    condition = (
      var.root_volume_size_gib == floor(var.root_volume_size_gib) &&
      var.root_volume_size_gib >= 8
    )
    error_message = "root_volume_size_gib must be an integer of at least 8."
  }
}

variable "log_retention_days" {
  description = "CloudWatch Logs retention in days."
  type        = number
  default     = 30

  validation {
    condition = contains([
      1, 3, 5, 7, 14, 30, 60, 90, 120, 150, 180, 365, 400, 545,
      731, 1096, 1827, 2192, 2557, 2922, 3288, 3653
    ], var.log_retention_days)
    error_message = "log_retention_days must be a supported CloudWatch Logs retention value."
  }
}

variable "tags" {
  description = "Additional resource tags merged with the standard project and environment tags."
  type        = map(string)
  default     = {}
}
