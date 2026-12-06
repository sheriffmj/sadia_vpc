output "instance_id" {
  value       = aws_instance.ssm_access.id
  description = "Instance ID, used as the SSM session target"
}

output "security_group_id" {
  value       = aws_security_group.ssm_access.id
  description = "SG of the access host, to allow it into targets (endpoints, EKS API)"
}