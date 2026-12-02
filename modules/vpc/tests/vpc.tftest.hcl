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

# The input validations reject layouts that would overlap.
run "rejects_more_than_five_azs" {
  command = plan

  variables {
    availability_zone_count = 6
  }

  expect_failures = [var.availability_zone_count]
}

run "rejects_vpc_cidr_that_is_not_a_16" {
  command = plan

  variables {
    vpc_cidr = "10.0.0.0/20"
  }

  expect_failures = [var.vpc_cidr]
}