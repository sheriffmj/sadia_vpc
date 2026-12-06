resource "aws_default_security_group" "default" {
  vpc_id = aws_vpc.main.id

  tags = {
    Name = "${var.project_name}-default-sg"
  }
}

resource "aws_security_group" "endpoints_sg" {
  name        = "${var.project_name}-endpoints-sg"
  description = "Security group for VPC interface endpoints"
  vpc_id      = aws_vpc.main.id

  tags = {
    Name = "${var.project_name}-endpoints-sg"
  }
}

resource "aws_vpc_security_group_ingress_rule" "endpoints_from_clients" {
  for_each                     = var.endpoint_client_security_group_ids
  security_group_id            = aws_security_group.endpoints_sg.id
  referenced_security_group_id = each.value
  ip_protocol                  = "tcp"
  from_port                    = 443
  to_port                      = 443
  description                  = "HTTPS to VPC interface endpoints from ${each.key}"
}
