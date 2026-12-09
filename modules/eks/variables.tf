variable "public_access_cidrs" {
  description = "Public CIDRs allowed to reach the public API endpoint. Empty = no public endpoint (private only)"
  type        = list(string)
  default     = []

  validation {
    condition     = alltrue([for c in var.public_access_cidrs : can(cidrnetmask(c)) && c != "0.0.0.0/0"])
    error_message = "public_access_cidrs must be valid IPv4 CIDRs and can't be 0.0.0.0/0."
  }
}

variable "project_name" {
  description = "The name of the project"
  type        = string
}

variable "access_entries" {
  description = "Who can use the cluster. Key => IAM principal, policy (admin, edit, view) and optional namespaces"
  type = map(object({
    principal_arn = string
    policy        = string
    namespaces    = optional(list(string), [])
  }))
  default = {}

  validation {
    condition     = alltrue([for e in values(var.access_entries) : contains(["admin", "edit", "view"], e.policy)])
    error_message = "policy must be admin, edit or view."
  }

  validation {
    condition     = alltrue([for e in values(var.access_entries) : !(e.policy == "admin" && length(e.namespaces) > 0)])
    error_message = "admin is cluster-wide. Use edit or view for namespace access."
  }
}

variable "api_access_security_group_ids" {
  description = "Name => SG allowed to reach the private API on 443 (e.g. SSM host, VPN endpoint)"
  type        = map(string)
  default     = {}
}

variable "api_access_cidrs" {
  description = "Private CIDRs allowed to reach the private API on 443 (e.g. VPN client range, Transit Gateway)"
  type        = list(string)
  default     = []

  validation {
    condition     = alltrue([for c in var.api_access_cidrs : can(cidrnetmask(c)) && c != "0.0.0.0/0"])
    error_message = "api_access_cidrs must be valid IPv4 CIDRs and can't be 0.0.0.0/0."
  }
}

variable "kubernetes_version" {
  description = "The Kubernetes version for the EKS cluster"
  type        = string
}

variable "endpoints_security_group_id" {
  description = "The security group ID for the VPC endpoints that the EKS cluster must reach"
  type        = string
}

variable "private_subnet_ids" {
  description = "The list of private subnet IDs for the EKS cluster"
  type        = list(string)

  validation {
    condition     = length(var.private_subnet_ids) >= 2
    error_message = "EKS needs at least 2 private subnets in different AZs."
  }
}

variable "retention_in_days" {
  description = "The retention period for CloudWatch logs"
  type        = number
  default     = 90
}

variable "enabled_cluster_log_types" {
  description = "The types of cluster logs to enable"
  type        = list(string)
  default     = ["api", "audit", "authenticator", "controllerManager", "scheduler"]
}

variable "nodes_ami_type" {
  description = "The AMI type for the EKS nodes"
  type        = string
  default     = "AL2023_x86_64_STANDARD"
}

variable "auth_mode" {
  description = "The authentication mode for the EKS cluster"
  type        = string
  default     = "API_AND_CONFIG_MAP"
}

variable "node_groups" {
  description = "The configuration for the EKS node groups"
  type = map(object({
    desired_size  = number
    max_size      = number
    min_size      = number
    instance_type = string
  }))
}

variable "vpc_id" {
  description = "VPC the cluster runs in"
  type        = string
}

variable "kms_key_arn" {
  description = "KMS key for secrets and log group encryption. null = the module creates one with rotation on"
  type        = string
  default     = null
}

variable "kms_deletion_window_in_days" {
  description = "Days before a module-created KMS key is deleted after destroy"
  type        = number
  default     = 7

  validation {
    condition     = var.kms_deletion_window_in_days >= 7 && var.kms_deletion_window_in_days <= 30
    error_message = "kms_deletion_window_in_days must be between 7 and 30."
  }
}

variable "cluster_addons" {
  description = "EKS managed add-ons. Key = add-on name. version null = EKS's default for the cluster's Kubernetes version. before_compute = installed before the node groups"
  type = map(object({
    version              = optional(string)
    before_compute       = optional(bool, false)
    configuration_values = optional(string)
  }))
  default = {
    vpc-cni                = { before_compute = true }
    kube-proxy             = { before_compute = true }
    eks-pod-identity-agent = { before_compute = true }
    coredns                = {}
    metrics-server         = {}
  }
}