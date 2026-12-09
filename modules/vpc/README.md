# modules/vpc

A three-tier, zero-egress VPC. There's no NAT gateway, and the private subnets have no route to the internet, so everything in them reaches AWS through VPC endpoints.

Built to host EKS, but any workload in the private subnets can use it by bringing its own security group.

## Reusable

- No provider or backend config. Region, tags and state come from the caller. The region is read from the caller's provider (`data "aws_region"`), so there's no region input to get wrong.
- Nothing hardcoded. Subnet CIDRs are computed from `vpc_cidr` with fixed offsets, so 1 to 5 AZs work without code changes, and adding an AZ never moves existing subnets.
- AZs to skip are an input (`excluded_az_ids`), set by the caller for their region.
- Its code doesn't reference EKS or any other workload. It creates security groups only for what it owns (the endpoints). Each workload brings its own security group and plugs into the endpoints through `endpoint_client_security_group_ids`. The default endpoint list is sized for a private EKS cluster, though.
- Extra endpoints and subnet tags are inputs, added on top of the defaults.
- Tested on its own, with a mocked provider, so the tests travel with the module (see Testing).

## Design decisions

The first two came out of adjusting this project for EKS. It started as a classic EC2 + ALB + RDS layout, where equal /24s and AZ-count-based offsets were fine. Running Kubernetes on it changed what the network needs.

**Bigger private subnets (/20 instead of /24).**
Why: on EKS, every pod takes a VPC IP from the private subnet, and the VPC CNI keeps spare IPs on each node. With EC2 instances a /24 was plenty, but at 4 m5.xlarge nodes per AZ it's nearly full. A subnet's size can't change without replacing it, so I resized it during the EKS rework, before real workloads made it expensive.
Trade-off: the private tier uses a much bigger share of the VPC, so the layout assumes a /16.

**Fixed subnet offsets, sized for 6 AZs.**
Why: the original offsets came from the AZ count, so adding an AZ shifted every private and DB CIDR and replaced those subnets. That didn't matter much for a few EC2 instances, but on EKS those subnets hold the nodes, the control plane ENIs and the endpoint ENIs. Fixed offsets mean adding an AZ only adds subnets, which also made room for the bigger private tier without overlaps.
Trade-off: address space is reserved for AZs you may never use (cheap on a /16). The layout has room for 6 AZs.

**AZs excluded by ID, as an input.**
Why: EKS doesn't allow cluster subnets in some AZs (`use1-az3` in us-east-1, `usw1-az2` in us-west-1, `cac1-az3` in ca-central-1). AWS shuffles AZ names between accounts but not AZ IDs, so excluding by name could skip the wrong one. The default is an empty list, so the module stays region-neutral and the environment decides what to skip.
Trade-off: the AZ count is capped at 5, the most EKS-usable AZs any region has today (us-east-1 has 6, minus `use1-az3`). That's a global ceiling, so it doesn't stop someone asking for 5 in a 3-AZ region. A precondition comparing the count to the AZs actually available would catch that.

**Endpoints instead of NAT.**
Why: no egress path means no data exfiltration route and a smaller attack surface. The S3 gateway endpoint is free and carries ECR image layers, so pulls don't cost endpoint traffic.
Trade-off: each interface endpoint is billed per AZ, and anything not covered by an endpoint is unreachable.

**Security groups only for what the module owns.**
Why: the module owns the endpoints, so it creates their security group. Workloads (EKS, EC2, a database) belong to whoever deploys them, and their ports and rules differ, so they bring their own. The VPC originally shipped ALB, app and DB security groups from the EC2 design. Nothing on EKS used them, and unused permissions are a least-privilege risk if someone attaches them later, so they were removed.

**Zero egress is enforced by routing, not security groups.**
Why: the private route table has no internet route and there's no NAT. A security group that allows all outbound (like the EKS cluster's) still can't reach the internet, so bringing your own security group can't break zero egress. Only changing the network itself (adding a NAT or an internet route) could.

**The endpoints security group starts closed.**
Why: it has no rules of its own. Nothing can reach the endpoints until a consumer opens access for itself: the EKS module adds a rule for the cluster SG, and other workloads pass their SG in. Least privilege by default.

**The default security group is locked down.**
Why: every VPC gets an AWS default security group that allows all traffic between its members, and anything launched without a security group lands in it. The module takes it over with `aws_default_security_group` and no rules, so it denies everything.

**Client SGs passed as a map, not a list.**
Why: `for_each` needs its keys known at plan time. With static keys (`my_app = sg-...`), the SG can be created in the same apply, since only the value is unknown.

**The module doesn't add egress rules to SGs it doesn't own.**
Why: a module silently changing someone else's SG is surprising and hard to debug. It exports `endpoints_sg_id` and `s3_prefix_list_id` so callers write their own egress rules.

**A base endpoint list, plus extras.**
Why: the base (`interface_endpoints_services`) is the minimum for a private EKS cluster with the EKS module's defaults, including `eks-auth` for Pod Identity. Optional add-ons need more (`elasticloadbalancing` for the Load Balancer Controller, `autoscaling` for an autoscaler, `sqs` and `pricing` for Karpenter), and callers list those in `additional_interface_endpoints`. The two are merged, so adding one can never drop a base endpoint and break node bootstrap. A list input replaces its default, so one combined list would have made every caller copy all ten.
Trade-off: a caller can still override the base on purpose. Each extra endpoint costs about $0.03/hr across 3 AZs, so extras stay opt-in.

**Subnet tags are an input.**
Why: the Load Balancer Controller finds subnets by tag. Dev tags only the private subnets with `kubernetes.io/role/internal-elb`, so load balancers can only be internal. The public subnets stay untagged, so an internet-facing one finds no subnets and fails. The same input will carry Karpenter's discovery tags later.

**`endpoints_sg_id` waits for the endpoints.**
Why: anything that uses the endpoints SG needs the endpoints to exist (EKS nodes can't join without them). The output has a `depends_on` on the endpoints, so every consumer waits automatically, and callers don't need a module-level `depends_on`. That matters because a module-level `depends_on` delays every data source in the consuming module, which can make IAM role names unknown at plan and show them as replaced.

**Endpoint client rules use `aws_vpc_security_group_ingress_rule`.**
Why: the EKS module adds its own rule to the same SG with this resource type. The AWS provider warns against mixing it with the older `aws_security_group_rule` on one SG.

## Resources

| Area | What gets created |
|---|---|
| VPC | VPC with DNS support and DNS hostnames on (needed for endpoint private DNS) |
| Subnets | One public (/24), one private (/20) and one DB (/24) subnet per AZ. Private subnets also get `private_subnet_tags` |
| Public routing | Internet gateway, public route table with `0.0.0.0/0` → IGW. Reserved for load balancers |
| Private routing | Private route table with **no internet route**, only the S3 gateway route |
| DB | One route table per DB subnet (no routes), DB subnet group. No database or DB security group yet |
| Endpoints | Interface endpoints in every private subnet with private DNS, plus an S3 gateway endpoint |
| Security groups | `endpoints_sg` (closed by default), and the VPC's default security group locked to no rules |

Default interface endpoints: `ssm`, `ec2messages`, `ssmmessages`, `ec2`, `eks`, `eks-auth`, `ecr.api`, `ecr.dkr`, `sts`, `logs`. Anything in `additional_interface_endpoints` is added to these.

## Subnet layout

Each tier has a **fixed offset** sized for up to 6 AZs (`local.max_azs = 6`), so adding an AZ only adds subnets. Existing subnets never move or get replaced.

Private subnets are bigger, because every pod takes a VPC IP from them.

```hcl
public_cidr     = cidrsubnet(var.vpc_cidr, 8, idx)                 # /24, offsets 0-5
db_private_cidr = cidrsubnet(var.vpc_cidr, 8, idx + local.max_azs) # /24, offsets 6-11
private_cidr    = cidrsubnet(var.vpc_cidr, 4, idx + 1)             # /20, blocks 1-6
```

With `10.0.0.0/16`:

| Tier | Size | AZ a | AZ b | AZ c | Reserved for 6 AZs |
|---|---|---|---|---|---|
| Public | /24 (251 IPs) | `10.0.0.0/24` | `10.0.1.0/24` | `10.0.2.0/24` | `10.0.0.0` – `10.0.5.255` |
| DB | /24 (251 IPs) | `10.0.6.0/24` | `10.0.7.0/24` | `10.0.8.0/24` | `10.0.6.0` – `10.0.11.255` |
| Private | /20 (4,091 IPs) | `10.0.16.0/20` | `10.0.32.0/20` | `10.0.48.0/20` | `10.0.16.0` – `10.0.111.255` |

How it fits:

- Public and DB /24s share the first /20 block (`10.0.0.0` – `10.0.15.255`).
- Private starts at the second /20 block. The `+ 1` skips the first block, because a /20 can only start on a multiple of 16 in the third number.
- `10.0.112.0` onward is free for later (for example a secondary pod range).

Rules:

- **`vpc_cidr` must be a /16.** The offsets assume it. A smaller VPC would make the tiers overlap. Validated in `variables.tf`, so anything else fails at plan.
- **`availability_zone_count` must be 1 to 5.** The layout has room for 6 (a 7th would push public into the DB range), but no region currently has more than 5 AZs that EKS supports. Validated, so the mistake fails at plan.
- **Adding an AZ is safe.** Removing one still deletes that AZ's subnets and everything in them.

## Security groups

| SG | Ingress | Egress |
|---|---|---|
| `endpoints_sg` | 443 from each SG in `endpoint_client_security_group_ids` (in dev: the SSM access host), plus whatever consumers add themselves (the EKS module adds 443 from the cluster SG) | none (replies to allowed requests are stateful) |
| Default SG | none | none |

## Usage

```hcl
module "vpc" {
  source = "../../modules/vpc"

  project_name            = var.project_name
  availability_zone_count = 3
  excluded_az_ids         = ["use1-az3"]
  vpc_cidr                = "10.0.0.0/16"

  # Optional: extras on top of the base endpoints, and tags for internal load balancers
  additional_interface_endpoints = ["elasticloadbalancing"]
  private_subnet_tags = {
    "kubernetes.io/role/internal-elb" = "1"
  }
}
```

## Inputs

| Name | Type | Default | Description |
|---|---|---|---|
| `project_name` | string | required | Prefix for every resource name |
| `availability_zone_count` | number | required | Number of AZs to spread across (1–5) |
| `excluded_az_ids` | list(string) | `[]` | AZ IDs to skip, for example `["use1-az3"]` |
| `vpc_cidr` | string | required | VPC CIDR block (a /16) |
| `interface_endpoints_services` | list(string) | 10 services above | Base endpoints. Service names after `com.amazonaws.<region>.` |
| `additional_interface_endpoints` | list(string) | `[]` | Extra endpoints added to the base list |
| `private_subnet_tags` | map(string) | `{}` | Extra tags on every private subnet, e.g. `kubernetes.io/role/internal-elb` |
| `endpoint_client_security_group_ids` | map(string) | `{}` | Client name => SG ID allowed 443 to the endpoints |

## Outputs

| Name | Description |
|---|---|
| `vpc_id` | VPC ID |
| `public_subnet_ids` | Public subnet IDs |
| `private_subnet_ids` | Private subnet IDs |
| `db_private_subnet_ids` | DB subnet IDs |
| `db_subnet_group_name` | DB subnet group name |
| `endpoints_sg_id` | Endpoints security group ID. Waits for the endpoints, so consumers don't start before them |
| `s3_prefix_list_id` | S3 gateway prefix list ID, for client egress rules |

## Bring your own security group

```hcl
endpoint_client_security_group_ids = {
  my_app = aws_security_group.my_app.id
}
```

It's a map with static keys so it works with SGs created in the same apply. `modules/ssm_access` is a working example: dev passes its SG here, and the module writes the matching egress rules on its own SG.

This only opens the endpoints side. Terraform-created SGs have no egress, so your SG also needs 443 egress to `endpoints_sg_id` and to `s3_prefix_list_id`:

```hcl
resource "aws_vpc_security_group_egress_rule" "to_endpoints" {
  security_group_id            = aws_security_group.my_app.id
  referenced_security_group_id = module.vpc.endpoints_sg_id
  ip_protocol                  = "tcp"
  from_port                    = 443
  to_port                      = 443
}

resource "aws_vpc_security_group_egress_rule" "to_s3" {
  security_group_id = aws_security_group.my_app.id
  prefix_list_id    = module.vpc.s3_prefix_list_id
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
}
```

Don't pass the EKS cluster SG here. The EKS module adds its own rule, and passing it here too fails with a duplicate rule error.

## Testing

`tests/vpc.tftest.hcl` runs with a mocked AWS provider, so it needs no credentials, costs nothing and creates nothing. Each run gives the module known inputs and checks it builds the network the design describes.

| Test | Checks |
|---|---|
| `subnet_layout_matches_design` | 3 AZs on `10.0.0.0/16` give public `10.0.0.0/24`, DB `10.0.6.0/24` and private `10.0.16.0/20` |
| `adding_an_az_keeps_existing_subnets` | Going from 3 to 4 AZs leaves existing subnets where they were |
| `public_subnets_assign_no_public_ips` | Public subnets don't auto-assign public IPs |
| `internet_route_only_on_public_route_table` | Only the public route table has `0.0.0.0/0` |
| `rejects_more_than_five_azs` | 6 AZs fails validation |
| `rejects_vpc_cidr_that_is_not_a_16` | `10.0.0.0/20` fails validation |
| `default_endpoints_are_the_eks_base` | With no extras, exactly the 10 base endpoints |
| `additional_endpoints_add_to_base` | Extras add to the base, and a duplicate doesn't create a second endpoint |
| `private_subnet_tags_applied` | Every private subnet gets the tags and keeps `Name`, and public subnets stay untagged |

The expected CIDRs are worked out by hand from the subnet layout, not copied from the module's output, so a broken offset fails the test.

```
cd modules/vpc
terraform init -backend=false
terraform test
```

The first run caught a real bug: the AZ count validation was still at 6 after the design moved to 5.

The tests also run in the plan workflow on every PR, before the AWS login. A failure fails the required `terraform-plan` check, so the change can't be merged.

Next: a second run with a different CIDR (like `172.16.0.0/16`) to prove nothing is hardcoded, and asserting on outputs rather than internal resource names.

## Notes

- **No internet from private subnets.** Images have to come from ECR, and third-party APIs aren't reachable.
- **Cost scales with AZs.** Each interface endpoint has an ENI per AZ: 10 services × 3 AZs = 30 ENIs billed hourly (33 in dev, with `elasticloadbalancing`).
- **Some endpoints and instance types aren't available in every AZ.** If something fails with an AZ error, check the AZ first, and add it to `excluded_az_ids` if needed.
- `map_public_ip_on_launch = false` on public subnets.
- **No VPC flow logs yet.** Trivy flags it (AWS-0178, MEDIUM). It's planned as an option, on by default, sending to S3 (the cheapest destination).
- **AWS provider `>= 5.40, < 6.0`.** v6 renames `data.aws_region.current.name` to `.region` and may change other things. The cap keeps the tests and environments on the same major version until the module is tested on v6.
- **Adding a database later:** put it in the DB subnets with the DB subnet group, in its own module that creates its security group allowing the EKS cluster SG on the database port.