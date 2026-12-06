output "eks_cluster_name" {
  value       = module.eks.eks_cluster_name
  description = "The name of the EKS cluster"
}

output "ssm_access_instance_id" {
  value       = one(module.ssm_access[*].instance_id)
  description = "Target for the SSM port-forwarding session (null when access.ssm_host is off)"
}

output "eks_cluster_endpoint" {
  value       = module.eks.eks_cluster_endpoint
  description = "Private API endpoint, the remote host for port forwarding"
}