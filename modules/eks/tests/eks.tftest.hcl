mock_provider "aws" {
  mock_data "aws_region" {
    defaults = {
      name   = "us-east-1"
      region = "us-east-1"
    }
  }
}


variables {
  project_name                = "test"
  vpc_id                      = "vpc-12345678"
  kubernetes_version          = "1.33"
  endpoints_security_group_id = "sg-12345678"
  private_subnet_ids          = ["subnet-a", "subnet-b", "subnet-c"]
  node_groups = {
    main = {
      instance_type = "m5.large"
      desired_size  = 1
      min_size      = 1
      max_size      = 2
    }
  }
}

run "private_by_default" {
  command = plan

  assert {
    condition     = aws_eks_cluster.eks_cluster.vpc_config[0].endpoint_public_access == false
    error_message = "With no public_access_cidrs, the public endpoint must be off."
  }

  assert {
    condition = (
      length(aws_vpc_security_group_ingress_rule.api_from_security_groups) == 0 &&
      length(aws_vpc_security_group_ingress_rule.api_from_cidrs) == 0
    )
    error_message = "The private API should have no ingress unless the caller adds it."
  }
}

run "no_access_entries_by_default" {
  command = plan

  assert {
    condition     = length(aws_eks_access_entry.cluster_access) == 0
    error_message = "No access entries should exist unless declared."
  }
}

run "admin_gets_cluster_scope" {
  command = plan

  variables {
    access_entries = {
      admin = {
        principal_arn = "arn:aws:iam::111122223333:role/admin"
        policy        = "admin"
      }
    }
  }

  assert {
    condition     = aws_eks_access_policy_association.cluster_access["admin"].access_scope[0].type == "cluster"
    error_message = "Admin should be cluster-scoped."
  }

  assert {
    condition     = aws_eks_access_policy_association.cluster_access["admin"].policy_arn == "arn:aws:eks::aws:cluster-access-policy/AmazonEKSClusterAdminPolicy"
    error_message = "admin should map to AmazonEKSClusterAdminPolicy."
  }
}

run "namespaces_give_namespace_scope" {
  command = plan

  variables {
    access_entries = {
      team_a = {
        principal_arn = "arn:aws:iam::111122223333:role/team-a"
        policy        = "edit"
        namespaces    = ["team-a"]
      }
    }
  }

  assert {
    condition     = aws_eks_access_policy_association.cluster_access["team_a"].access_scope[0].type == "namespace"
    error_message = "Namespaces given should mean namespace scope."
  }
}

run "rejects_unknown_policy" {
  command = plan

  variables {
    access_entries = {
      bad = {
        principal_arn = "arn:aws:iam::111122223333:role/bad"
        policy        = "owner"
      }
    }
  }

  expect_failures = [var.access_entries]
}

run "rejects_namespaced_admin" {
  command = plan

  variables {
    access_entries = {
      bad = {
        principal_arn = "arn:aws:iam::111122223333:role/bad"
        policy        = "admin"
        namespaces    = ["team-a"]
      }
    }
  }

  expect_failures = [var.access_entries]
}

run "api_access_from_security_group" {
  command = plan

  variables {
    api_access_security_group_ids = {
      ssm_access = "sg-abcdef12"
    }
  }

  assert {
    condition     = aws_vpc_security_group_ingress_rule.api_from_security_groups["ssm_access"].from_port == 443
    error_message = "The SSM host SG should get 443 to the API."
  }
}

run "rejects_open_api_cidr" {
  command = plan

  variables {
    api_access_cidrs = ["0.0.0.0/0"]
  }

  expect_failures = [var.api_access_cidrs]
}

run "rejects_single_subnet" {
  command = plan

  variables {
    private_subnet_ids = ["subnet-a"]
  }

  expect_failures = [var.private_subnet_ids]
}

run "public_cidr_turns_on_public_endpoint" {
  command = plan

  variables {
    public_access_cidrs = ["203.0.113.5/32"]
  }

  assert {
    condition     = aws_eks_cluster.eks_cluster.vpc_config[0].endpoint_public_access == true
    error_message = "A public CIDR should turn the public endpoint on."
  }
}

run "rejects_open_public_cidr" {
  command = plan

  variables {
    public_access_cidrs = ["0.0.0.0/0"]
  }

  expect_failures = [var.public_access_cidrs]
}