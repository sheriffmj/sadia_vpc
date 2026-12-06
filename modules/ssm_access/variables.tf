variable "project_name" {
  description = "Prefix for resource names"
  type        = string
}

variable "vpc_id" {
  description = "The ID of the VPC"
  type        = string
}

variable "subnet_id" {
  description = "Private subnet for the access instance"
  type        = string
}

variable "instance_type" {
  description = "Instance type. Must be arm64 (Graviton) to match the AMI"
  type        = string
  default     = "t4g.micro"
}

variable "endpoints_security_group_id" {
  description = "VPC endpoints SG, so the SSM agent can reach SSM"
  type        = string
}

variable "s3_prefix_list_id" {
  description = "S3 gateway endpoint prefix list ID"
  type        = string
}

variable "forward_targets" {
  description = "Name => SG and port this host may forward to (e.g. an EKS API on 443, a database on 5432)"
  type = map(object({
    security_group_id = string
    port              = number
  }))
  default = {}

  validation {
    condition     = alltrue([for t in values(var.forward_targets) : t.port >= 1 && t.port <= 65535])
    error_message = "Each forward target port must be between 1 and 65535."
  }
}