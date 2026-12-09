module "vpc" {
  project_name = var.project_name
  source       = "../../modules/vpc"

  availability_zone_count        = var.availability_zone_count
  vpc_cidr                       = var.vpc_cidr
  additional_interface_endpoints = var.additional_interface_endpoints
  private_subnet_tags            = var.private_subnet_tags
  endpoint_client_security_group_ids = var.access.ssm_host ? {
    ssm_access = module.ssm_access[0].security_group_id
  } : {}
  excluded_az_ids = var.excluded_az_ids
}

module "eks" {
  source = "../../modules/eks"

  project_name                = var.project_name
  private_subnet_ids          = module.vpc.private_subnet_ids
  endpoints_security_group_id = module.vpc.endpoints_sg_id
  vpc_id                      = module.vpc.vpc_id
  api_access_security_group_ids = var.access.ssm_host ? {
    ssm_access = module.ssm_access[0].security_group_id
  } : {}
  api_access_cidrs          = var.access.private_cidrs
  public_access_cidrs       = var.access.public_cidrs
  kubernetes_version        = var.kubernetes_version
  node_groups               = var.node_groups
  retention_in_days         = var.retention_in_days
  enabled_cluster_log_types = var.enabled_cluster_log_types
  nodes_ami_type            = var.nodes_ami_type

  access_entries = {
    platform_admin = {
      principal_arn = one(data.aws_iam_roles.sso_admin.arns)
      policy        = "admin"
    }
    readonly = {
      principal_arn = one(data.aws_iam_roles.sso_readonly.arns)
      policy        = "view"
    }
  }

}

module "ssm_access" {
  source = "../../modules/ssm_access"
  count  = var.access.ssm_host ? 1 : 0

  project_name                = var.project_name
  vpc_id                      = module.vpc.vpc_id
  subnet_id                   = module.vpc.private_subnet_ids[0]
  endpoints_security_group_id = module.vpc.endpoints_sg_id
  s3_prefix_list_id           = module.vpc.s3_prefix_list_id

  forward_targets = {
    eks_api = {
      security_group_id = module.eks.api_access_security_group_id
      port              = 443
    }
  }
}

# Warn (but don't fail) when no access method is on. The cluster still works,
# but nobody can reach the private API from outside the cluster.
check "engineer_access" {
  assert {
    condition = (
      var.access.ssm_host ||
      length(var.access.private_cidrs) > 0 ||
      length(var.access.public_cidrs) > 0
    )
    error_message = "No engineer access is on. kubectl can't reach the private API. Set access.ssm_host, access.private_cidrs or access.public_cidrs."
  }
}
