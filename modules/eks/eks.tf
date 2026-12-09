resource "aws_eks_cluster" "eks_cluster" {
  name                          = "${var.project_name}-eks-cluster"
  role_arn                      = aws_iam_role.eks_cluster.arn
  version                       = var.kubernetes_version
  bootstrap_self_managed_addons = false

  access_config {
    authentication_mode                         = var.auth_mode
    bootstrap_cluster_creator_admin_permissions = false
  }

  vpc_config {
    subnet_ids              = var.private_subnet_ids
    security_group_ids      = [aws_security_group.api_access.id]
    endpoint_private_access = true
    endpoint_public_access  = length(var.public_access_cidrs) > 0
    public_access_cidrs     = length(var.public_access_cidrs) > 0 ? var.public_access_cidrs : null
  }

  encryption_config {
    provider {
      key_arn = local.kms_key_arn
    }
    resources = ["secrets"]
  }
  enabled_cluster_log_types = var.enabled_cluster_log_types

  depends_on = [
    aws_iam_role_policy_attachment.eks_cluster_policy,
    aws_iam_role_policy.eks_cluster_kms,
    aws_cloudwatch_log_group.eks_cluster_logs,
  ]

  tags = {
    Name = "${var.project_name}-eks-cluster"
  }
}

resource "aws_eks_node_group" "eks_node_group" {
  for_each        = var.node_groups
  cluster_name    = aws_eks_cluster.eks_cluster.name
  node_group_name = "${var.project_name}-eks-node-group-${each.key}"
  node_role_arn   = aws_iam_role.eks_nodegroup.arn
  instance_types  = [each.value.instance_type]
  ami_type        = var.nodes_ami_type
  subnet_ids      = var.private_subnet_ids

  scaling_config {
    desired_size = each.value.desired_size
    max_size     = each.value.max_size
    min_size     = each.value.min_size
  }
  lifecycle {
    ignore_changes = [scaling_config[0].desired_size]
  }

  timeouts {
    create = "25m"
    update = "25m"
  }

  depends_on = [
    aws_iam_role_policy_attachment.eks_nodegroup_attach,
    aws_iam_role_policy_attachment.eks_nodegroup_cni_attach,
    aws_iam_role_policy_attachment.eks_nodegroup_ecr_attach,
    aws_iam_role_policy_attachment.eks_nodegroup_ssm_attach,
    aws_vpc_security_group_ingress_rule.endpoints_from_cluster,
    aws_eks_addon.before_compute,
  ]

}

resource "aws_cloudwatch_log_group" "eks_cluster_logs" {
  name              = local.log_group_name
  kms_key_id        = local.kms_key_arn
  retention_in_days = var.retention_in_days

  tags = {
    Name = "${var.project_name}-eks-cluster-logs"
  }
}