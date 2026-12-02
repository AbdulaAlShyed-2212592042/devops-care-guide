output "instance_id" {
  description = "EC2 application host instance ID."
  value       = aws_instance.application.id
}

output "public_ip" {
  description = "Public IPv4 address when one is assigned; null for private-only instances."
  value       = aws_instance.application.public_ip
}

output "security_group_id" {
  description = "Security group attached to the application host."
  value       = aws_security_group.application.id
}

output "log_group_name" {
  description = "CloudWatch Logs group receiving Docker container logs."
  value       = aws_cloudwatch_log_group.application.name
}
