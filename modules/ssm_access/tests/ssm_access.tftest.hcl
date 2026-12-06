mock_provider "aws" {
  mock_data "aws_region" {
    defaults = {
      name   = "us-east-1"
      region = "us-east-1"
    }
  }

  mock_data "aws_subnet" {
    defaults = {
      vpc_id = "vpc-12345678"
    }
  }

  mock_data "aws_ami" {
    defaults = {
      id = "ami-12345678"
    }
  }
}

variables {
  project_name                = "test"
  subnet_id                   = "subnet-a"
  endpoints_security_group_id = "sg-11111111"
  s3_prefix_list_id           = "pl-12345678"
}

run "locked_down_by_default" {
  command = plan

  assert {
    condition     = aws_instance.ssm_access.associate_public_ip_address == false
    error_message = "The access host must not get a public IP."
  }

  assert {
    condition     = aws_instance.ssm_access.metadata_options[0].http_tokens == "required"
    error_message = "IMDSv2 must be required."
  }

  assert {
    condition     = length(aws_vpc_security_group_egress_rule.to_targets) == 0
    error_message = "No forward targets unless the caller adds them."
  }
}

run "forward_target_gets_egress" {
  command = plan

  variables {
    forward_targets = {
      eks_api = {
        security_group_id = "sg-22222222"
        port              = 443
      }
    }
  }

  assert {
    condition     = aws_vpc_security_group_egress_rule.to_targets["eks_api"].from_port == 443
    error_message = "The EKS API target should get 443 egress."
  }
}

run "rejects_bad_port" {
  command = plan

  variables {
    forward_targets = {
      bad = {
        security_group_id = "sg-22222222"
        port              = 70000
      }
    }
  }

  expect_failures = [var.forward_targets]
}