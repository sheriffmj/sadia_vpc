# modules/eks

A private EKS cluster with managed node groups, built for a VPC with no internet egress.

It goes into private subnets that reach AWS through interface endpoints, like the ones `modules/vpc` creates. It opens the endpoints SG to the cluster SG itself, so nodes can bootstrap.

## Reusable

- It takes a VPC ID, subnet IDs and an endpoints SG ID, not a VPC module, so any zero-egress VPC with private subnets and endpoints works.
- Node groups are a map. One entry is one node group, so going from one group to several is a tfvars change, not a module edit.
- Sizing, Kubernetes version, AMI and logging are all inputs.
- Add-ons are a map too (`cluster_addons`). A team adds one, or pins a version, in tfvars.
- The region comes from the caller's provider, so there's no region input to get wrong.
- Required inputs are the things a caller has to decide. Everything else has a sensible default.
- **Secure by default.** With only the required inputs, the API is private, nothing outside the cluster can reach it, nobody has access, and Kubernetes secrets and control plane logs are encrypted with a KMS key that has rotation on.
- **It doesn't care how people get in.** Who can use the cluster is a map of IAM roles (`access_entries`), and how they reach the private API is a list of SGs or CIDRs. SSO roles, a VPN, an SSM host or a zero-trust tool all plug in the same way.
- **Bring your own key.** Leave `kms_key_arn` empty and the module creates a key. Pass a key ARN (for example, one a security team owns) and the module uses it and creates none.
- Bootstrap admin is off, so the result is the same whether a person or a CI role runs `apply`.
- Tested on its own with a mocked provider (see Testing).

It's built for **zero-egress environments** on purpose. It assumes the VPC has no internet route and reaches AWS only through VPC endpoints, and it always wires the cluster into those endpoints. It isn't meant for NAT-based VPCs.

## Design decisions

**Private API by default. Public only when `public_access_cidrs` is set.**
Why: nodes always talk to the control plane privately, and engineers should too. The public endpoint is opt-in, limited to listed CIDRs, and `0.0.0.0/0` is rejected at plan, even though EKS itself allows it.
Trade-off: with the public endpoint off, someone has to provide a private path in (`api_access_security_group_ids` or `api_access_cidrs`).

**Access entries as a map of roles and policies.**
Why: a company has several kinds of users (platform admins, read-only, a team limited to its own namespace). Each entry is an IAM principal, a policy (`admin`, `edit`, `view`) and optional namespaces, so adding a person or team is a tfvars change. The module doesn't care whether the role comes from SSO, a pipeline or an IAM user.
Trade-off: `admin` maps to `AmazonEKSClusterAdminPolicy` (Kubernetes `cluster-admin`), so it's cluster-wide only. Namespace access uses `edit` or `view` (validated at plan), so each word means one thing.

**A module-owned SG on the control plane ENIs controls private API access.**
Why: the cluster SG is created by EKS and is also on every node, so a rule there would open 443 to the nodes too. The `api_access` SG is created by this module and attached through `vpc_config`, so it only sits on the control plane ENIs. It starts with no rules, and callers add SGs or CIDRs through inputs.
Trade-off: changing `security_group_ids` on an existing cluster may replace it. It was added while the stack was down.

**Secrets and control plane logs encrypted with one KMS key.**
Why: without `encryption_config`, Kubernetes secrets are only protected by AWS-managed disk encryption, and you don't control the key. With a customer managed key you control rotation, access and audit (every use is in CloudTrail). The control plane logs include the audit log, so they use the same key. The key policy only lets CloudWatch Logs use the key for this cluster's log group.
Trade-off: secrets encryption is one-way. It can't be turned off, and changing `kms_key_arn` later replaces the cluster. Pick the key path before the first deploy.

**The module creates a key unless one is passed in.**
Why: a new user gets encryption with zero setup, and a company with central key management passes its own key. The rest of the module uses one local (`kms_key_arn`), so it works the same on both paths. The created key has rotation on and a 7-day deletion window by default, which suits stacks that are often destroyed. Production can raise it to 30.

**The cluster role can only use the key.**
Why: the cluster role gets `Encrypt`, `Decrypt`, `ListGrants` and `DescribeKey` on that one key, nothing else. The grant EKS needs is created with the **deploying** role's credentials at cluster creation, so `kms:CreateGrant` stays off the runtime role. The cluster waits for this policy (`depends_on`), so it can use the key from the start.

**Every add-on is a managed EKS add-on, and EKS's own copies are turned off.**
Why: by default, EKS installs unmanaged vpc-cni, kube-proxy and CoreDNS when it creates a cluster. Terraform doesn't track them and they don't upgrade with the cluster. With `bootstrap_self_managed_addons = false`, the cluster starts empty and only what's in `cluster_addons` gets installed, so every add-on and its version is in code. The add-ons use `OVERWRITE` on conflicts, so a change made by hand in the cluster is undone on the next apply.
Trade-off: changing `bootstrap_self_managed_addons` replaces the cluster. It was added while the stack was down.

**Add-ons install in two groups: before and after the nodes.**
Why: vpc-cni, kube-proxy and the Pod Identity agent have to be running when a node starts, or it never becomes Ready (with EKS's own copies off, nothing else gives it networking). CoreDNS and metrics-server run as normal pods, so they need nodes first, or they sit Degraded until they time out. `before_compute` on each entry decides which group it's in, and the node groups wait for the first group.

**Pod Identity agent by default.**
Why: it's how pods get AWS roles without stored keys (the Load Balancer Controller is the first user). It's AWS's current recommendation over IRSA and needs no OIDC provider per cluster.
Trade-off: in a zero-egress VPC, pods only get credentials if the VPC has the `eks-auth` endpoint. `modules/vpc` includes it in its base list.

**Bootstrap creator admin off, access granted explicitly.**
Why: with bootstrap on, whoever runs the first `apply` silently becomes admin, which differs between a laptop and CI. If the declared admin is the same identity, the two entries collide (`ResourceInUseException`). Declaring access explicitly is predictable and auditable.
Trade-off: an empty `access_entries` means nobody can use kubectl. Only leave it empty if access entries are managed somewhere else.

**Node groups as a map.**
Why: real clusters usually need more than one group (a small system group, an app group, later Spot or ARM). With `for_each` over a map, the number of groups comes from tfvars, and the module code stays the same for everyone.
Trade-off: callers have to pick a key for each group. The key is part of the group's name and identity, so renaming it replaces the group.

**Region in the IAM role names.**
Why: IAM is global to the account. Without the region in the name, deploying the same `project_name` in a second region fails with `EntityAlreadyExists`. The region is read from the provider with `data "aws_region"`, so it always matches where the cluster actually is.

**`vpc_id` is an input, not looked up from a subnet.**
Why: a data source inside a module is delayed whenever the caller has a pending change it depends on, and the `api_access` SG's VPC would then show as unknown, which forces a replacement in the plan. Passing the ID in keeps plans stable.

**Zero egress only. The endpoints rule is required (no `count`).**
Why: the module exists for clusters with no internet route, where nodes can only reach ECR, STS and EKS through VPC endpoints. In that setup a cluster without the rule can't join nodes, so it's never optional.

**Every node group depends on the endpoints rule.**
Why: without it, nodes can boot before they can reach ECR, STS and EKS, and fail to join. With no internet route there's no fallback. The rule uses the VPC module's `endpoints_sg_id`, which itself waits for the endpoints, so callers don't need a module-level `depends_on`.

**The log group is created before the cluster.**
Why: otherwise EKS creates its own log group with no retention and no KMS key, so logs pile up forever and Terraform doesn't manage it.

**Node groups time out at 25 minutes, not 60.**
Why: a healthy node group is ready in 5 to 15 minutes. Slower than that, it's almost always stuck (vCPU quota, no capacity, nodes that can't join), and the default 60 minutes just delays finding out. Delete keeps the default, since draining nodes can take a while.

**`desired_size` ignored after creation.**
Why: an autoscaler or an on-call engineer will own the live count. Without the ignore, every routine `apply` would reset it and evict pods. Terraform keeps the guardrails (`min_size`, `max_size`).
Trade-off: until an autoscaler exists, resizing an existing group doesn't happen through tfvars.

**SSM policy kept on the nodes.**
Why: in a cluster with no egress, SSM Session Manager is the only way into a node that never joined. `kubectl debug` only works on nodes already in the cluster.

## Resources

| Area | What gets created |
|---|---|
| Cluster | `aws_eks_cluster` named `<project_name>-eks-cluster`, with secrets encrypted by the KMS key |
| API endpoint | Private always on. Public only when `public_access_cidrs` isn't empty, limited to those CIDRs |
| API access | `<project_name>-eks-api-access-sg` on the control plane ENIs, with 443 from each SG in `api_access_security_group_ids` and each CIDR in `api_access_cidrs` |
| Nodes | One managed node group per `node_groups` entry, named `<project_name>-eks-node-group-<key>`, across the private subnets |
| Endpoints access | 443 ingress on the endpoints SG from the cluster SG |
| KMS | Only when `kms_key_arn` is empty: a key with rotation on and alias `alias/<project_name>-eks` |
| Cluster IAM | `<project_name>-<region>-eks-cluster-role` with `AmazonEKSClusterPolicy`, plus inline policy `<project_name>-eks-cluster-kms` to use the key |
| Node IAM | `<project_name>-<region>-eks-nodegroup-role` with `AmazonEKSWorkerNodePolicy`, `AmazonEKS_CNI_Policy`, `AmazonEC2ContainerRegistryReadOnly`, `AmazonSSMManagedInstanceCore` (shared by all node groups) |
| Access | One access entry and policy association per `access_entries` entry |
| Logs | CloudWatch log group encrypted with the KMS key, created before the cluster so retention applies |
| Add-ons | One managed add-on per `cluster_addons` entry. Default: vpc-cni, kube-proxy and eks-pod-identity-agent before the nodes, coredns and metrics-server after |

## Usage

```hcl
module "eks" {
  source = "../../modules/eks"

  project_name                = var.project_name
  vpc_id                      = module.vpc.vpc_id
  private_subnet_ids          = module.vpc.private_subnet_ids
  endpoints_security_group_id = module.vpc.endpoints_sg_id
  kubernetes_version          = "<supported version>"

  node_groups = {
    main = {
      instance_type = "m5.xlarge"
      desired_size  = 3
      min_size      = 3
      max_size      = 12
    }
  }

  access_entries = {
    platform_admin = {
      principal_arn = "arn:aws:iam::<account-id>:role/aws-reserved/sso.amazonaws.com/AWSReservedSSO_PlatformAdmin_<suffix>"
      policy        = "admin"
    }
    team_a = {
      principal_arn = "arn:aws:iam::<account-id>:role/team-a"
      policy        = "edit"
      namespaces    = ["team-a"]
    }
  }

  # How people reach the private API. Pick what fits; all default to empty.
  api_access_security_group_ids = { ssm_access = module.ssm_access.security_group_id }
  api_access_cidrs              = []   # e.g. a VPN client range
  public_access_cidrs           = []   # e.g. ["203.0.113.5/32"] for a solo setup

  # Optional. Leave out for the 5 defaults. A map you pass replaces them, so list every add-on you want.
  # cluster_addons = {
  #   vpc-cni                = { before_compute = true }
  #   kube-proxy             = { before_compute = true }
  #   eks-pod-identity-agent = { before_compute = true }
  #   coredns                = {}
  #   metrics-server         = {}
  #   kube-state-metrics     = {}
  # }

  # Leave out to have the module create a key. Set to use your own.
  # kms_key_arn = "arn:aws:kms:<region>:<account-id>:key/<key-id>"
}
```

To add a second node group, add another entry to `node_groups` (for example `system = { ... }`).

### Three ways to connect

| Setup | `public_access_cidrs` | `api_access_cidrs` | `api_access_security_group_ids` |
|---|---|---|---|
| Solo developer | your `/32` | `[]` | `{}` |
| Company VPN or Transit Gateway | `[]` | VPN client or TGW range | `{}` (or the VPN endpoint's SG) |
| Fully private, no VPN | `[]` | `[]` | the SSM host's SG (`modules/ssm_access`) |

Identity is the same in all three: `access_entries` maps the roles people sign in with, usually SSO roles.

## Inputs

| Name | Type | Default | Description |
|---|---|---|---|
| `project_name` | string | required | Prefix for every resource name |
| `vpc_id` | string | required | VPC the cluster runs in |
| `private_subnet_ids` | list(string) | required | Subnets for the control plane ENIs and nodes. At least 2, in different AZs |
| `endpoints_security_group_id` | string | required | Endpoints SG the cluster needs to reach |
| `kubernetes_version` | string | required | Must be a version EKS currently offers |
| `node_groups` | map(object) | required | Group key => `instance_type`, `desired_size`, `min_size`, `max_size` |
| `access_entries` | map(object) | `{}` | Key => `principal_arn`, `policy` (`admin`, `edit`, `view`), optional `namespaces` |
| `api_access_security_group_ids` | map(string) | `{}` | Name => SG allowed to the private API on 443 |
| `api_access_cidrs` | list(string) | `[]` | Private CIDRs allowed to the private API on 443. `0.0.0.0/0` rejected |
| `public_access_cidrs` | list(string) | `[]` | CIDRs allowed to the public API. Empty = no public endpoint. `0.0.0.0/0` rejected |
| `kms_key_arn` | string | `null` | KMS key for secrets and the log group. `null` = the module creates one |
| `kms_deletion_window_in_days` | number | `7` | Waiting period before a module-created key is deleted. 7 to 30 |
| `cluster_addons` | map(object) | 5 add-ons (see Resources) | Add-on name => optional `version` (null = EKS default for the cluster version), `before_compute` (default false) and `configuration_values` (JSON). A map you pass replaces the defaults |
| `nodes_ami_type` | string | `AL2023_x86_64_STANDARD` | AMI type for all node groups |
| `auth_mode` | string | `API_AND_CONFIG_MAP` | Cluster authentication mode |
| `retention_in_days` | number | `90` | Log retention (must be a value CloudWatch accepts) |
| `enabled_cluster_log_types` | list(string) | all five | `api`, `audit`, `authenticator`, `controllerManager`, `scheduler` |

## Outputs

| Name | Description |
|---|---|
| `eks_cluster_name` | Cluster name, for `update-kubeconfig` |
| `eks_cluster_arn` | Cluster ARN |
| `eks_cluster_endpoint` | API server endpoint (private when the public endpoint is off) |
| `eks_cluster_security_group_id` | Cluster SG created by EKS |
| `api_access_security_group_id` | SG on the control plane ENIs that controls private API access |
| `log_group_name` | CloudWatch log group name |
| `kms_key_arn` | KMS key encrypting secrets and the log group, created or passed in |

## Access

- Bootstrap admin is off. Access is only what you declare in `access_entries`.
- Role ARNs can include a path, so SSO roles (`role/aws-reserved/sso.amazonaws.com/...`) work as-is. Use the role ARN, not `assumed-role/...`.
- `view` maps to the Kubernetes `view` role: namespaced resources only, so it can list pods but not nodes. `AmazonEKSAdminViewPolicy` would show everything, including Secrets, so it isn't offered by default.
- A CI role that only runs Terraform doesn't need an access entry, since everything here is the EKS API, not the Kubernetes API.

## Encryption

- **What's encrypted:** Kubernetes Secrets (envelope encryption in etcd) and the control plane log group.
- **The role that runs `apply` needs `kms:CreateGrant` and `kms:DescribeKey` on the key.** EKS creates its grant with the caller's credentials. Admin roles have this already. Keep it in mind when scoping down a CI apply role.
- **Passing your own key:** its key policy must allow IAM policies in the account to use it (the standard `root` statement), and must let `logs.<region>.amazonaws.com` use it for `/aws/eks/<project_name>-eks-cluster/cluster`. Otherwise the log group or the cluster fails to create.
- **The key ARN must be known at plan.** Pass a key that already exists (another stack, a data source lookup), not one created in the same apply, or Terraform can't decide whether to create its own.
- **Cost:** a customer managed key is about $1/month, billed hourly. A short-lived test stack costs cents.

## Scaling

- Sizes are per node group. `desired_size` is ignored after creation so an autoscaler can own it, and Terraform owns `min_size` and `max_size`.
- Changing a group's `instance_type`, or renaming its key, replaces that group, so expect a short gap with no nodes in it.
- Each group spans all private subnets and is balanced across AZs best effort, not exactly N per AZ.
- Check EC2 vCPU quotas before scaling up (9 × m5.xlarge = 36 vCPU). If the quota is too low, some nodes launch and the rest fail with `VcpuLimitExceeded` in the Auto Scaling group's activity, and the node group times out after 25 minutes.

## Getting into nodes

- `kubectl debug node/<name>` works through the Kubernetes API (the debug image has to be in ECR).
- SSM Session Manager works with zero egress through the SSM endpoints. It's the only way in when a node never joins, which is why the SSM policy stays on the node role.

## Testing

`tests/eks.tftest.hcl` runs with a mocked AWS provider, so it needs no credentials, costs nothing and creates nothing.

| Test | Checks |
|---|---|
| `private_by_default` | No public endpoint, and no ingress to the private API, unless the caller adds it |
| `no_access_entries_by_default` | Nobody gets access unless declared |
| `admin_gets_cluster_scope` | `admin` maps to `AmazonEKSClusterAdminPolicy`, cluster-scoped |
| `namespaces_give_namespace_scope` | Namespaces turn the scope to `namespace` |
| `api_access_from_security_group` | An SG passed in gets 443 to the API |
| `public_cidr_turns_on_public_endpoint` | A public CIDR turns the public endpoint on |
| `creates_kms_key_by_default` | With no `kms_key_arn`, a key and alias are created, with rotation on |
| `uses_passed_kms_key` | A passed key is used for secrets and the log group, and no key is created |
| `rejects_unknown_policy` | A policy other than `admin`, `edit` or `view` fails |
| `rejects_namespaced_admin` | `admin` with namespaces fails |
| `rejects_open_api_cidr` | `0.0.0.0/0` in `api_access_cidrs` fails |
| `rejects_open_public_cidr` | `0.0.0.0/0` in `public_access_cidrs` fails |
| `rejects_single_subnet` | Fewer than 2 subnets fails |
| `rejects_short_kms_deletion_window` | A deletion window under 7 days fails |
| `default_addons_split_by_order` | vpc-cni, kube-proxy and the Pod Identity agent install before the nodes, coredns and metrics-server after |
| `no_self_managed_addons` | EKS doesn't install its own unmanaged add-ons |
| `custom_addons_replace_defaults` | A caller's `cluster_addons` replaces the defaults (it doesn't merge), and a pinned version reaches the add-on |

```
cd modules/eks
terraform init -backend=false
terraform test
```

The tests run in the plan workflow on every PR, before the AWS login.

## Current limits

Things a caller can't change without editing the module yet:

- **Node groups share one AMI type, one node role and the same subnets.** Per-group AMI, subnets and labels can be added to the `node_groups` object later.
- **The same `project_name` in the same region and account collides.** Give each environment its own `project_name`.
- **No CA data or OIDC issuer outputs.** These are needed for the `helm`/`kubernetes` providers and for IRSA.
- **`cluster_addons` replaces, it doesn't merge.** A caller who wants one extra add-on has to list all of them. A separate `additional_addons` input, like the VPC module's endpoints, would fix that.
- **The VPC CNI uses the node role.** Moving it to its own Pod Identity role would take that permission off the nodes.
- **No launch template options.** Node EBS volumes use the account's default encryption, not the module's key.
- **No namespace-admin policy.** `admin` is cluster-wide only. `AmazonEKSAdminPolicy` could be added as a fourth option.
- **Standard AWS partition only.** ARNs are written as `arn:aws:...`. GovCloud and China need partition-aware ARNs (`data "aws_partition"`).
- **Sizes and retention values aren't validated yet.**

## Notes

- **Images must come from ECR.** Public registry pulls fail with `ImagePullBackOff`. The EKS add-ons pull from AWS-managed ECR, so they work. That includes metrics-server, which is a community add-on: EKS packages and scans it, and hosts its image in its own ECR.
- **Endpoints this module relies on:** `eks-auth` for Pod Identity, and `elasticloadbalancing` if you install the Load Balancer Controller. The VPC module's base list has `eks-auth`, and `elasticloadbalancing` goes in its `additional_interface_endpoints`.
- **The cluster SG allows all outbound**, so no egress rules are needed here.
- **EKS can recreate the log group during destroy.** It writes a last batch of logs while shutting down, after Terraform has deleted the group. The next apply then fails with "log group already exists". The destroy workflow deletes it as a final step.
- **A destroyed key waits before deletion.** After `destroy`, a module-created key is "Pending deletion" for `kms_deletion_window_in_days`, and can be restored until then. A new apply creates a new key, so there's no clash.
- **AWS provider `>= 5.57, < 6.0`.** The floor is for `bootstrap_self_managed_addons` (access entries need 5.40). The cap is there because v6 renames `data.aws_region.current.name` (used in the IAM role names and the key policy) to `.region`, and the module hasn't been tested on v6 yet.
- **Trivy:** clean for this module. Secrets and log encryption (AWS-0039, AWS-0017) are covered by the KMS key, and with the public endpoint off, AWS-0040 and AWS-0041 don't fire.