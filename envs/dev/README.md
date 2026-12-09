# envs/dev

The dev root module. Run `terraform` from here. It deploys into the organization's `dev` account, with its state in a bucket in that account.

This folder only holds values and wiring. All the logic is in the modules, so changing dev means changing `terraform.tfvars`.

Currently: one node group, `main`, with **3 × m5.xlarge**, one per AZ, and room to grow to 12. The AZ `use1-az3` is excluded. The cluster API is **private only**: engineers sign in with SSO and reach it through an SSM tunnel.

`aws_region` is only used by the provider. The modules read the region from the provider, so it's set in one place.

## Design decisions

**No defaults on any variable here.**
Why: this is where decisions get made. A missing value fails at plan instead of silently using something out of date.

**3 × m5.xlarge, 3 AZs, min 3 / max 12.**
Why: sized for the load it actually has. Nothing runs on the cluster yet, so 9 nodes was paying for idle capacity. One node per AZ keeps the cluster up through an AZ outage, and max 12 leaves room for an autoscaler to add nodes under load.
Trade-off: there's no autoscaler yet, so for now it's a fixed 3 nodes, and losing one costs a third of capacity. It ran at 9 × m5.xlarge (min 9) before, which is the sizing I'd use once real workloads are on it. Moving between the two is a tfvars change.

**`use1-az3` excluded.**
Why: EKS doesn't allow cluster subnets in that AZ in us-east-1. It's excluded by AZ ID, because names like `us-east-1e` point to different physical AZs in different AWS accounts.

**Access is one `access` block in tfvars, all off by default.**
Why: how engineers reach the private API is an environment choice, not module code. One block shows exactly how people get in, and a team can turn on one option or several (for example a VPN plus SSM as a backup).

| Option | What it turns on |
|---|---|
| `ssm_host = true` | Creates the SSM access host and lets it reach the endpoints and the private API |
| `private_cidrs` | Lets those private ranges (a VPN or Transit Gateway) reach the private API |
| `public_cidrs` | Turns on the public endpoint for those CIDRs only (`0.0.0.0/0` is rejected) |

Dev uses `ssm_host = true` only. There's no public endpoint and no IP allowlist.

**A warning when no access is on.**
Why: with every option off, the cluster still works, but nobody can use kubectl. A `check` block warns at plan time without blocking, because a team might want it locked down on purpose.

**SSO roles looked up by pattern, not hard-coded.**
Why: Identity Center names its roles `AWSReservedSSO_<permission set>_<random suffix>`, and the suffix differs per account. `data "aws_iam_roles"` finds them with an exact pattern (`[0-9a-f]{16}$`), and `one()` fails the plan if it finds zero or two, so a missing or duplicate role never silently grants nothing or the wrong thing. It also means no ARN with the account ID has to be stored anywhere.

**The EKS module creates the KMS key.**
Why: dev doesn't pass `kms_key_arn`, so the module creates a key with rotation on, and secrets and control plane logs use it. Dev is destroyed after each test, so each deploy makes a new key and each destroy schedules it for deletion after 7 days. That costs cents, and there's no cluster to replace when the key changes.
Trade-off: in a company, a long-lived key owned by a platform or security team would be passed in instead, so destroying an environment never touches the key. That's on the TODO list, and the module already supports it (tested).

**Load balancers are internal only.**
Why: dev adds `elasticloadbalancing` on top of the VPC's base endpoints, for the Load Balancer Controller, and tags only the private subnets with `kubernetes.io/role/internal-elb`. The public subnets aren't tagged, so an internet-facing load balancer finds no subnets and fails. Nothing in dev can be exposed to the internet by accident.

**The EKS module's default add-ons.**
Why: dev doesn't set `cluster_addons`, so it gets vpc-cni, kube-proxy, the Pod Identity agent, CoreDNS and metrics-server, all managed by EKS and Terraform.

**PlatformAdmin gets `admin`, ReadOnly gets `view`.**
Why: read-only by default, with admin only when needed.

## Files

- `backend.tf`: S3 state, native locking
- `provider.tf`: AWS `~> 5.0`, default tags
- `data.tf`: SSO role lookups
- `main.tf`: calls `vpc`, `eks` and `ssm_access` (when `access.ssm_host` is on), plus the no-access `check`
- `variables.tf`: no defaults, every value is set in tfvars
- `outputs.tf`: cluster name and endpoint, SSM host instance ID (null when off)
- `terraform.tfvars`: committed. Every value, used by both local runs and CI. Nothing in it is sensitive

There's no `secrets.auto.tfvars` anymore. My IP and the admin ARN were the only private values, and neither is needed now.

## tfvars

```hcl
aws_region                = "us-east-1"
environment               = "dev"
owner                     = "your-name"
project_name              = "my-project"
availability_zone_count   = 3
excluded_az_ids           = ["use1-az3"]
vpc_cidr                  = "10.0.0.0/16"
kubernetes_version        = "<supported version>"
nodes_ami_type            = "AL2023_x86_64_STANDARD"
node_groups = {
  main = {
    instance_type = "m5.xlarge"
    desired_size  = 3
    min_size      = 3
    max_size      = 12
  }
}
retention_in_days         = 90
enabled_cluster_log_types = ["api", "audit", "authenticator", "controllerManager", "scheduler"]

access = {
  ssm_host      = true
  private_cidrs = []
  public_cidrs  = []
}

additional_interface_endpoints = ["elasticloadbalancing"] # AWS Load Balancer Controller

private_subnet_tags = {
  "kubernetes.io/role/internal-elb" = "1" # internal load balancers only
}
```

## Connect

```
aws sso login --profile <your-admin-profile>
export AWS_PROFILE=<your-admin-profile>
terraform output ssm_access_instance_id
terraform output eks_cluster_endpoint
```

`<your-admin-profile>` is an AWS CLI profile for your SSO admin role in the account the stack runs in (for sadia, the `dev` account). Create one with `aws configure sso --profile <name>`.

Then start the tunnel and set up kubeconfig as described in `modules/ssm_access/README.md`.

## Gotchas

- **`access` all off means no kubectl.** Terraform warns, but still applies.
- **SSO sessions expire.** If Terraform says "No valid credential sources found" or "refresh cached SSO token failed", run `aws sso login --profile <your-admin-profile>`.
- **A terminal without `AWS_PROFILE` uses the default credentials.** CloudTrail showed a plan quietly running on an old IAM user's key that way. Setting `AWS_PROFILE` in your shell profile prevents it.
- `desired_size` is ignored after the first apply. Changing a group's `instance_type`, or renaming its key (`main`), replaces that node group.
- To add a node group, add another entry under `node_groups`. No module change needed.
- `availability_zone_count` can't go above 5 here: us-east-1 has 6 AZs, and `use1-az3` is excluded.
- Check your EC2 vCPU quota before scaling up. 3 × m5.xlarge is 12 vCPU, but 9 is 36 and the full `max_size` of 12 is 48. New accounts can start at 32, which is how my first 9-node deploy got 8 nodes and then stuck until the node group failed. Check it with `aws service-quotas get-service-quota --service-code ec2 --quota-code L-1216C47A`, and request an increase (this account is at 48, enough for `max_size` 12).
- **After a destroy, the KMS console shows the old key as "Pending deletion"** for 7 days. That's expected. It isn't used anymore, and the next apply creates a new key.
- If an apply fails with "log group already exists", EKS recreated `/aws/eks/<cluster>/cluster` during an earlier destroy. The destroy workflow deletes it as its last step, but a destroy run locally doesn't, so delete it by hand and re-run.