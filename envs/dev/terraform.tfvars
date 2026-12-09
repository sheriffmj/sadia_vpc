project_name            = "sadia"
aws_region              = "us-east-1"
availability_zone_count = 3 #aware of cost associeated with the endpoints. running destroy workflow right after deployment.
vpc_cidr                = "10.0.0.0/16"
environment             = "dev"
owner                   = "Palmer"
access = {
  ssm_host      = true
  private_cidrs = []
  public_cidrs  = []
}
kubernetes_version = "1.37"
node_groups = {
  main = {
    desired_size  = 3
    max_size      = 12
    min_size      = 3
    instance_type = "m5.xlarge"
  }
}
additional_interface_endpoints = ["elasticloadbalancing"] # AWS Load Balancer Controller
private_subnet_tags = {
  "kubernetes.io/role/internal-elb" = "1" # internal load balancers only
}
retention_in_days         = 90
enabled_cluster_log_types = ["api", "audit", "authenticator", "controllerManager", "scheduler"]
nodes_ami_type            = "AL2023_x86_64_STANDARD"
excluded_az_ids           = ["use1-az3"] # Exclude specific availability zones by their IDs
