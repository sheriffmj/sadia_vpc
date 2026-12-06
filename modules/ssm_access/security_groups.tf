# No ingress rules. SSM works because the agent calls out to the endpoints,
# so nothing ever needs to connect in.
resource "aws_security_group" "ssm_access" {
  name        = "${var.project_name}-ssm-access-sg"
  description = "SSM access host. No ingress."
  vpc_id      = data.aws_subnet.selected.vpc_id

  tags = {
    Name = "${var.project_name}-ssm-access-sg"
  }
}

resource "aws_vpc_security_group_egress_rule" "to_endpoints" {
  security_group_id            = aws_security_group.ssm_access.id
  referenced_security_group_id = var.endpoints_security_group_id
  ip_protocol                  = "tcp"
  from_port                    = 443
  to_port                      = 443
  description                  = "HTTPS to VPC endpoints (SSM)"
}

resource "aws_vpc_security_group_egress_rule" "to_s3" {
  security_group_id = aws_security_group.ssm_access.id
  prefix_list_id    = var.s3_prefix_list_id
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
  description       = "HTTPS to S3 gateway endpoint"
}

resource "aws_vpc_security_group_egress_rule" "to_targets" {
  for_each                     = var.forward_targets
  security_group_id            = aws_security_group.ssm_access.id
  referenced_security_group_id = each.value.security_group_id
  ip_protocol                  = "tcp"
  from_port                    = each.value.port
  to_port                      = each.value.port
  description                  = "Forward to ${each.key}"
}