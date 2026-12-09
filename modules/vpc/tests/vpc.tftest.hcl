# Tests for the VPC module. They run fully offline with a mocked AWS
# provider: no credentials, no cost, nothing created.
#
# Run from modules/vpc:
#   terraform init -backend=false
#   terraform test

mock_provider "aws" {
  mock_data "aws_availability_zones" {
    defaults = {
      names = ["us-east-1a", "us-east-1b", "us-east-1c", "us-east-1d", "us-east-1e", "us-east-1f"]
    }
  }

  mock_data "aws_region" {
    defaults = {
      name = "us-east-1"
    }
  }
}

variables {
  project_name            = "test"
  availability_zone_count = 3
  vpc_cidr                = "10.0.0.0/16"
}

# The subnet layout documented in the README.
run "subnet_layout_matches_design" {
  command = plan

  assert {
    condition     = length(aws_subnet.private_subnets) == 3
    error_message = "Expected one private subnet per AZ."
  }

  assert {
    condition     = aws_subnet.public_subnets["us-east-1a"].cidr_block == "10.0.0.0/24"
    error_message = "First public subnet should be 10.0.0.0/24."
  }

  assert {
    condition     = aws_subnet.db_private_subnets["us-east-1a"].cidr_block == "10.0.6.0/24"
    error_message = "First DB subnet should be 10.0.6.0/24."
  }

  assert {
    condition     = aws_subnet.private_subnets["us-east-1a"].cidr_block == "10.0.16.0/20"
    error_message = "First private subnet should be a /20 at 10.0.16.0 (room for pod IPs)."
  }
}

# Fixed offsets: adding an AZ only adds subnets, existing ones never move.
run "adding_an_az_keeps_existing_subnets" {
  command = plan

  variables {
    availability_zone_count = 4
  }

  assert {
    condition     = aws_subnet.private_subnets["us-east-1a"].cidr_block == "10.0.16.0/20"
    error_message = "Adding an AZ moved the first private subnet. That would replace it."
  }

  assert {
    condition     = aws_subnet.db_private_subnets["us-east-1c"].cidr_block == "10.0.8.0/24"
    error_message = "Adding an AZ moved an existing DB subnet. That would replace it."
  }

  assert {
    condition     = aws_subnet.private_subnets["us-east-1d"].cidr_block == "10.0.64.0/20"
    error_message = "The new AZ's private subnet should take the next /20 block."
  }
}

# Public subnets are for load balancers only: nothing gets a public IP by default.
run "public_subnets_assign_no_public_ips" {
  command = plan

  assert {
    condition     = alltrue([for s in aws_subnet.public_subnets : s.map_public_ip_on_launch == false])
    error_message = "Public subnets must not auto-assign public IPs."
  }
}

# Zero egress: the only internet route belongs to the public route table.
run "internet_route_only_on_public_route_table" {
  command = apply

  assert {
    condition     = aws_route.public_internet_access.route_table_id == aws_route_table.public_rt.id
    error_message = "The internet route must be on the public route table."
  }

  assert {
    condition     = aws_route.public_internet_access.route_table_id != aws_route_table.private_rt.id
    error_message = "The private route table must never get the internet route."
  }
}

# EKS supports at most 5 AZs in any region: us-east-1 has 6, and EKS doesn't allow
# cluster subnets in use1-az3. The layout has room for 6, so the cap is EKS's limit, not space.
run "rejects_more_than_five_azs" {
  command = plan

  variables {
    availability_zone_count = 6
  }

  expect_failures = [var.availability_zone_count]
}

# The fixed subnet offsets assume a /16. A smaller VPC would make the tiers overlap.
run "rejects_vpc_cidr_that_is_not_a_16" {
  command = plan

  variables {
    vpc_cidr = "10.0.0.0/20"
  }

  expect_failures = [var.vpc_cidr]
}

# With no extras, the endpoints are exactly the base set a private EKS cluster needs.
run "default_endpoints_are_the_eks_base" {
  command = plan

  assert {
    condition = alltrue([
      for service in ["ssm", "ssmmessages", "ec2messages", "ec2", "eks", "eks-auth", "sts", "ecr.api", "ecr.dkr", "logs"] :
      contains(keys(aws_vpc_endpoint.interface), service)
    ])
    error_message = "The default endpoints must include every service a private EKS cluster needs."
  }

  assert {
    condition     = length(aws_vpc_endpoint.interface) == 10
    error_message = "The default must be exactly the 10 base endpoints, with nothing extra."
  }
}

# Extras add to the base and never replace it. ecr.api is listed twice on purpose:
# a duplicate must not create a second endpoint.
run "additional_endpoints_add_to_base" {
  command = plan

  variables {
    additional_interface_endpoints = ["elasticloadbalancing", "ecr.api"]
  }

  assert {
    condition     = contains(keys(aws_vpc_endpoint.interface), "elasticloadbalancing")
    error_message = "Additional endpoints must be created."
  }

  assert {
    condition = alltrue([
      for service in ["ssm", "ssmmessages", "ec2messages", "ec2", "eks", "eks-auth", "sts", "ecr.api", "ecr.dkr", "logs"] :
      contains(keys(aws_vpc_endpoint.interface), service)
    ])
    error_message = "Adding endpoints must not remove any of the base ones."
  }

  assert {
    condition     = length(aws_vpc_endpoint.interface) == 11
    error_message = "A duplicate (ecr.api) must not create a second endpoint: 10 base + 1 new = 11."
  }
}

# Extra tags reach every private subnet and keep Name. Public subnets stay untagged,
# so the Load Balancer Controller can only place internal load balancers.
run "private_subnet_tags_applied" {
  command = plan

  variables {
    private_subnet_tags = {
      "kubernetes.io/role/internal-elb" = "1"
    }
  }

  assert {
    condition     = alltrue([for subnet in aws_subnet.private_subnets : lookup(subnet.tags, "kubernetes.io/role/internal-elb", "") == "1"])
    error_message = "Every private subnet must get the extra tags."
  }

  assert {
    condition     = alltrue([for subnet in aws_subnet.private_subnets : contains(keys(subnet.tags), "Name")])
    error_message = "Extra tags must be added to the Name tag, not replace it."
  }

  assert {
    condition     = alltrue([for subnet in aws_subnet.public_subnets : !contains(keys(subnet.tags), "kubernetes.io/role/internal-elb")])
    error_message = "Private subnet tags must not reach the public subnets."
  }
}