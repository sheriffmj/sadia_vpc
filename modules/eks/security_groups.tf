# Attached to the control plane ENIs only, not the nodes.
# Starts with no rules: nothing outside the cluster reaches the private API
# until the caller allows it.
resource "aws_security_group" "api_access" {
  name        = "${var.project_name}-eks-api-access-sg"
  description = "Private access to the EKS API"
  vpc_id      = var.vpc_id

  tags = {
    Name = "${var.project_name}-eks-api-access-sg"
  }
}

resource "aws_vpc_security_group_ingress_rule" "api_from_security_groups" {
  for_each                     = var.api_access_security_group_ids
  security_group_id            = aws_security_group.api_access.id
  referenced_security_group_id = each.value
  ip_protocol                  = "tcp"
  from_port                    = 443
  to_port                      = 443
  description                  = "HTTPS to the EKS API from ${each.key}"
}

resource "aws_vpc_security_group_ingress_rule" "api_from_cidrs" {
  for_each          = toset(var.api_access_cidrs)
  security_group_id = aws_security_group.api_access.id
  cidr_ipv4         = each.value
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
  description       = "HTTPS to the EKS API from ${each.value}"
}