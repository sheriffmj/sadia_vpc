variable "aws_region" {
  description = "The AWS region to deploy resources in"
  type        = string
}

variable "environment" {
  description = "The environment for the deployment (e.g., dev, staging, prod)"
  type        = string
}

variable "owner" {
  description = "The owner of the resources"
  type        = string
}

variable "project_name" {
  description = "The name of the project"
  type        = string
}

variable "availability_zone_count" {
  description = "The number of availability zones to use"
  type        = number
}

variable "vpc_cidr" {
  description = "The CIDR block for the VPC"
  type        = string
}

variable "admin_cidrs" {
  description = "The list of CIDR blocks allowed to access the admin interface"
  type        = list(string)
}

variable "access" {
  description = "How engineers reach the private EKS API. Every option is off unless set."
  type = object({
    ssm_host      = optional(bool, false)
    private_cidrs = optional(list(string), [])
    public_cidrs  = optional(list(string), [])
  })
}

variable "retention_in_days" {
  description = "The number of days to retain logs"
  type        = number
}

variable "enabled_cluster_log_types" {
  description = "The list of enabled cluster log types"
  type        = list(string)
}

variable "nodes_ami_type" {
  description = "The AMI type for the nodes"
  type        = string
}

variable "kubernetes_version" {
  description = "The version of Kubernetes to deploy"
  type        = string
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

variable "excluded_az_ids" {
  description = "A list of availability zone IDs to exclude from the VPC"
  type        = list(string)
  default     = []
}
