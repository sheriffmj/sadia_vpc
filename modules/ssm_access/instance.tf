resource "aws_instance" "ssm_access" {
  ami                         = data.aws_ami.al2023.id
  instance_type               = var.instance_type
  subnet_id                   = var.subnet_id
  vpc_security_group_ids      = [aws_security_group.ssm_access.id]
  iam_instance_profile        = aws_iam_instance_profile.ssm_access.name
  associate_public_ip_address = false

  metadata_options {
    http_tokens = "required" # IMDSv2 only
  }

  root_block_device {
    encrypted = true
  }

  lifecycle {
    ignore_changes = [ami] # a newer AMI shouldn't replace the host on every apply
  }

  tags = {
    Name = "${var.project_name}-ssm-access"
  }
}