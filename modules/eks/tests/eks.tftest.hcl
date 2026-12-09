mock_provider "aws" {
  mock_data "aws_region" {
    defaults = {
      name   = "us-east-1"
      region = "us-east-1"
    }
  }

  mock_data "aws_caller_identity" {
    defaults = {
      account_id = "123456789012"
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

run "creates_kms_key_by_default" {
  command = plan

  assert {
    condition     = length(aws_kms_key.eks) == 1 && length(aws_kms_alias.eks) == 1
    error_message = "With no kms_key_arn, the module must create a key and an alias."
  }

  assert {
    condition     = aws_kms_key.eks[0].enable_key_rotation == true
    error_message = "The created key must have rotation on."
  }
}

run "uses_passed_kms_key" {
  command = plan

  variables {
    kms_key_arn = "arn:aws:kms:us-east-1:123456789012:key/11111111-2222-3333-4444-555555555555"
  }

  assert {
    condition     = length(aws_kms_key.eks) == 0
    error_message = "With kms_key_arn set, the module must not create a key."
  }

  assert {
    condition     = aws_eks_cluster.eks_cluster.encryption_config[0].provider[0].key_arn == var.kms_key_arn
    error_message = "Secrets must be encrypted with the passed key."
  }

  assert {
    condition     = aws_cloudwatch_log_group.eks_cluster_logs.kms_key_id == var.kms_key_arn
    error_message = "The log group must be encrypted with the passed key."
  }
}

run "rejects_short_kms_deletion_window" {
  command = plan

  variables {
    kms_deletion_window_in_days = 6
  }

  expect_failures = [var.kms_deletion_window_in_days]
}

run "default_addons_split_by_order" {
  command = plan

  assert {
    condition = (
      length(aws_eks_addon.before_compute) == 3 &&
      contains(keys(aws_eks_addon.before_compute), "vpc-cni") &&
      contains(keys(aws_eks_addon.before_compute), "kube-proxy") &&
      contains(keys(aws_eks_addon.before_compute), "eks-pod-identity-agent")
    )
    error_message = "vpc-cni, kube-proxy and eks-pod-identity-agent must be installed before the node groups."
  }

  assert {
    condition = (
      length(aws_eks_addon.after_compute) == 2 &&
      contains(keys(aws_eks_addon.after_compute), "coredns") &&
      contains(keys(aws_eks_addon.after_compute), "metrics-server")
    )
    error_message = "coredns and metrics-server must be installed after the node groups."
  }
}

run "no_self_managed_addons" {
  command = plan

  assert {
    condition     = aws_eks_cluster.eks_cluster.bootstrap_self_managed_addons == false
    error_message = "EKS must not install unmanaged add-ons. Every add-on comes from cluster_addons."
  }
}

run "custom_addons_replace_defaults" {
  command = plan

  variables {
    cluster_addons = {
      vpc-cni = {
        before_compute = true
        version        = "v1.19.0-eksbuild.1"
      }
    }
  }

  assert {
    condition     = length(aws_eks_addon.before_compute) == 1 && length(aws_eks_addon.after_compute) == 0
    error_message = "A caller's cluster_addons map must replace the defaults, not merge with them."
  }

  assert {
    condition     = aws_eks_addon.before_compute["vpc-cni"].addon_version == "v1.19.0-eksbuild.1"
    error_message = "A pinned version must be passed to the add-on."
  }
}