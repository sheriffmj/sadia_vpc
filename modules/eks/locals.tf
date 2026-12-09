locals {
  access_policies = {
    admin = "arn:aws:eks::aws:cluster-access-policy/AmazonEKSClusterAdminPolicy"
    edit  = "arn:aws:eks::aws:cluster-access-policy/AmazonEKSEditPolicy"
    view  = "arn:aws:eks::aws:cluster-access-policy/AmazonEKSViewPolicy"
  }

  create_kms_key = var.kms_key_arn == null
  kms_key_arn    = local.create_kms_key ? aws_kms_key.eks[0].arn : var.kms_key_arn
  log_group_name = "/aws/eks/${var.project_name}-eks-cluster/cluster"

  addons_before_compute = { for name, addon in var.cluster_addons : name => addon if addon.before_compute }
  addons_after_compute  = { for name, addon in var.cluster_addons : name => addon if !addon.before_compute }
}

