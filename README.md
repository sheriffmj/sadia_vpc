# sadia

A private Kubernetes platform on AWS, built from my own reusable Terraform modules.

Nothing in the private subnets can reach the internet. There's no NAT gateway and no internet route, and the nodes talk to AWS only through VPC endpoints. It's the kind of locked-down network a bank or other regulated company would run Kubernetes in.

**At a glance**

- **Network:** a 3-AZ VPC with zero egress, 9 interface endpoints and an S3 gateway endpoint
- **Cluster:** EKS with a private-only API, managed node groups on AL2023, and access granted explicitly through access entries
- **Access:** engineers sign in with SSO (IAM Identity Center, MFA, no access keys) and reach the API through an SSM tunnel. No public endpoint, no IP allowlist, no SSH
- **Code:** three reusable modules (`vpc`, `eks`, `ssm_access`), each with its own tests. Environments only hold values
- **CI/CD:** GitHub Actions with OIDC and no stored keys. Every PR runs the module tests, a plan and a Trivy scan, deploys wait for my approval, and `main` only changes through a PR with a passing plan
- **Status:** the infrastructure, access model and pipeline are done, and the plan is a reusable, versioned workflow (`ci-v1.0.0`). Next is the reusable apply workflow, getting images in through ECR, and then a sample app with monitoring

![Architecture](docs/architecture.svg)

## Layout

```
sadia/
├── .github/workflows/  # plan, deploy, destroy
├── docs/               # architecture diagram (SVG)
├── envs/dev/           # backend, provider, tfvars, module calls, SSO lookups
├── modules/
│   ├── vpc/            # network, endpoints, security groups (+ tests/)
│   ├── eks/            # cluster, node groups, IAM, access (+ tests/)
│   └── ssm_access/     # private SSM host for reaching the private API (+ tests/)
└── scripts/            # pipeline guardrails in Python (+ tests/)
```

## Reusable by design

Defaults live in modules, decisions live in the environment. Modules have no provider or backend config, and every setting (names, CIDRs, AZs, version, node groups, who gets access and how they reach the API) is a variable. The secure option is always the default: a module called with only its required inputs gives a private API that nobody can reach yet. Going from 2 × t3.medium to 9 × m5.xlarge, and later back down to 3, was a tfvars change only, and node groups are a map, so adding a group is a tfvars entry too. The region is set once, on the provider, and every module reads it from there.

A new environment is a copy of `envs/dev` with its own state key and tfvars. How engineers get in is one `access` block in tfvars: an SSM host, VPN ranges, public CIDRs, or a mix. The modules work the same with any of them.

## Design decisions

**No NAT gateway. AWS access only through VPC endpoints.**
Why: with no route to the internet there's no path for data to leave, and a compromised pod can't call out to an attacker. It also removes NAT's per-GB processing charge.
Trade-off: every image has to come from ECR, and each AWS service needs its own endpoint (billed per AZ per hour).

**Modules hold logic, environments hold values.**
Why: the same modules deploy dev, staging or prod. Changing an environment is a tfvars edit, not a code change, and module changes get reviewed once for every environment.
Trade-off: a setting has to be declared in the environment and passed through `main.tf` before tfvars can control it.

**Modules connect only through outputs and IDs.**
Why: no module knows about another. The VPC module doesn't know EKS exists, so it can host anything. EKS opens its own rule on the endpoints SG. The SSM host is plugged into the VPC and EKS modules through their SG inputs, and each module only writes rules on its own SG. Dependencies come from references, not module-level `depends_on`: the VPC's `endpoints_sg_id` output waits for the endpoints, so anything using it waits too.

**No public API endpoint. Identity through SSO, network through SSM.**
Why: access is based on who you are, not where you are. Engineers sign in with IAM Identity Center (MFA, short-lived credentials, no access keys), and EKS access entries map the SSO roles: PlatformAdmin gets admin, ReadOnly gets view. To reach the private API, they open an SSM port-forwarding session through a small host inside the VPC, which has no public IP, no SSH and no inbound rules. A company with a VPN would pass its range instead, and the modules don't change.
Trade-off: connecting takes a tunnel and a kubeconfig tweak (`tls-server-name`), and the SSM host is one more thing to run (about $0.01/hr). A connect script is planned.

**Each module creates security groups only for what it owns.**
Why: the VPC module owns the endpoints, so it owns their security group. The EKS module opens its own access to them. Workloads bring their own security groups. Nothing ships unused permissions, and zero egress is enforced by routing, so a loose security group can't open a path to the internet.

**Explicit cluster access, bootstrap admin off.**
Why: access is the same whether `apply` runs from a laptop or from CI. Nobody gets a hidden admin entry just for running Terraform, and the CI role never needs Kubernetes access.
Trade-off: if no access entry is declared, nobody can get in. Dev declares the two SSO roles, found by name pattern so no ARN is hard-coded.

**S3 backend with native locking (`use_lockfile`).**
Why: Terraform 1.10 locks in S3 itself, so there's no DynamoDB table to create, pay for or manage.

**Plan on the PR, apply on merge, behind an approval.**
Why: the PR shows the plan and a Trivy scan before anything is merged. Merging starts the deploy, but it waits in the `dev` GitHub environment until I approve it, and only `main` can deploy there. Destroy goes through the same approval on top of typing `yes`. CI reaches AWS through OIDC, so there are no stored access keys.
Trade-off: you approve before the deploy's own plan runs, so you're trusting the plan you reviewed on the PR. Splitting plan and apply into two jobs would fix that, but it means passing the plan file as an artifact, and on a public repo anyone could download it with account details inside.

**Two CI roles, each trusting exactly one kind of job.**
Why: a PR plan only needs to read, so it gets a read-only role (plus the state lock file) that trusts only `pull_request` tokens. Deploy and destroy use the apply role, which trusts only jobs in the `dev` environment. That makes the approval gate something AWS enforces, not just a line in YAML: a job that skips the environment can't get credentials at all. Both trust policies match the full subject exactly, including GitHub's immutable owner and repo IDs, so a recycled or lookalike account name can't match.
Trade-off: the apply role still has broad permissions. Scoping it down to what Terraform actually touches is a later step.

**Account ID kept out of CI logs.**
Why: an account ID isn't a credential, but there's no reason to publish it. The role ARNs come from secrets, so the credentials step shows `role-to-assume: ***`, and a step right after login masks the account ID, so the SSO role ARNs in the plan show as `arn:aws:iam::***:...`. Older run logs that printed it were deleted.
Trade-off: the AWS credentials action prints the role's unique ID (`AROA...`), which can't be masked. It isn't a credential either.

**`main` is protected by a ruleset.**
Why: changes only reach `main` through a PR, the `terraform-plan` check has to pass first, and force pushes and deletions are blocked. The plan runs on every PR, docs included, so the required check always reports and a README-only PR can't get stuck waiting for it.
Trade-off: the ruleset doesn't require a reviewer's approval, because GitHub won't let me approve my own PRs. The approval gate on the deploy covers that for now.

**Every action pinned to a commit SHA, and a script enforces it.**
Why: in March 2026, attackers moved most of `trivy-action`'s version tags to malicious commits that stole CI secrets. A tag can be moved, but a SHA can't, so the code that runs is the code I checked. It matters for every action, not just Trivy: `id-token: write` covers the whole job, so any step could request an AWS token. `scripts/check_action_pins.py` runs on every PR and fails if any `uses:` line isn't a full 40-character SHA, so an unpinned action can't be merged.
Trade-off: pinned actions don't get updates on their own. Each upgrade is a deliberate PR that bumps the SHA (Dependabot can open those).

**Lock file committed. One tfvars file, nothing sensitive in it.**
Why: the lock file pins the exact provider build, so every machine and CI run gets the same one. `terraform.tfvars` holds every value and is committed, so local and CI read one copy and can't drift. My IP and admin ARN used to live in a gitignored `secrets.auto.tfvars` and in GitHub secrets. With SSO and a private API, neither is needed, so the file and the secrets are gone.

## What I did

- Split a flat project into `modules/vpc`, `modules/eks` and `envs/dev`
- Moved EKS outputs out of the VPC module, and moved the EC2 IAM role and AMI lookup out of it too
- Switched endpoint client SGs to a map so `for_each` works with SGs created in the same apply
- EKS module opens its own 443 rule on the endpoints SG (required, no `count`)
- Renamed `ssm_services` → `interface_endpoints_services`
- Fixed subnet offsets (sized for 6 AZs) so adding an AZ never replaces subnets, and private subnets moved from /24 to /20 for pod IPs
- Raised the provider floor to `>= 5.40` (access entries)
- Bootstrap admin off, admin granted explicitly through `admin_principal_arn`
- Kept SSM on nodes, the only way in when a node won't join
- Lock file committed, `terraform.tfvars` committed with non-sensitive values only, IP and ARN in a gitignored `secrets.auto.tfvars` (GitHub secrets in CI)
- Ran tfsec (later replaced by Trivy in CI), first apply locally, then scaled dev to 9 × m5.xlarge (min 9, max 12)
- Node groups turned into a map (`node_groups`), so callers can define any number of groups in tfvars
- IAM role names include the region, so the same project can deploy to a second region without name collisions
- Both modules read the region from the provider instead of taking an `aws_region` input
- Removed the leftover EC2-tier security groups (ALB, app, DB) from the VPC module. It now creates only the endpoints security group, locks down the VPC's default security group, and leaves workload security groups to the workloads
- Added a plan workflow on PRs: fmt check, validate, plan, and a Trivy scan of the plan JSON (report only until the KMS findings are fixed)
- Fixed the destroy workflow (`TF_INPUT` typo, action versions)
- Work happens on a `dev` branch. `main` only changes through a PR
- Found my IP printed in public CI logs (plan and Trivy output). Deleted the logs and added a step that masks the admin IPs in every workflow
- Deploy runs on merge to `main` but waits for approval in a `dev` GitHub environment (restricted to `main`). Destroy needs the same approval
- First CI deploy hit two real issues: an EKS log group left behind by an earlier destroy (EKS recreated it while shutting down), and the account's 32 vCPU limit (9 × m5.xlarge needs 36). Deleted the orphaned log group and raised the quota to 48
- Audited the OIDC trust policy and found `repo:sheriffmj*/sadia_vpc*`. The wildcard after the owner meant any GitHub account whose name started with `sheriffmj` could assume the admin role. Checked CloudTrail (only my repo had used it) and fixed it
- Found the repo uses GitHub's newer immutable subject format (`owner@id/repo@id`), so trust policies now match the IDs, not just the names
- Split CI into two roles: a read-only plan role trusted only by PR runs, and the apply role trusted only by the `dev` environment. Tested both with real runs
- Small fixes from the first deploys: the destroy workflow deletes the EKS log group if EKS recreated it, node groups fail after 25 minutes instead of 60, the unused `inbound_web_cidr` input (left from the old ALB security group) is gone, and the VPC module rejects AZ counts outside 1–6 and CIDRs that aren't a /16
- EKS doesn't allow cluster subnets in `use1-az3`. The VPC module now takes an `excluded_az_ids` input, and dev excludes that AZ by ID (AZ names map to different AZs in different accounts). That leaves 5 usable AZs in us-east-1, so the AZ count is now capped at 5
- Sized dev for actual load: the node group went from min 9 to min 3 and desired 3, with max 12 kept for an autoscaler later. That cut the running cost by more than half
- Protected `main` with a ruleset: PR-only merges, a required `terraform-plan` check, and no force pushes or deletions. Removed `paths-ignore` from the plan workflow so docs PRs still get the check. Tested it with a direct push to `main`, which GitHub rejected
- Added Terraform tests to the VPC module with a mocked provider: subnet layout, stable subnets when adding an AZ, no public IPs, routing, and input validation. The first run caught a real bug: the AZ count validation was still at 6
- Run the VPC tests in the plan workflow, before the AWS login. They need no credentials, so a failing test stops the job before any role is assumed, and the required check blocks the merge
- Found the tests ran on AWS provider v6 while dev runs on v5.100.0, because the modules only set a minimum version. Capped both modules at `< 6.0` so tests and environments use the same major version
- Wrote `scripts/check_action_pins.py`, a Python check that fails on any GitHub Action not pinned to a full commit SHA, with 10 pytest unit tests. It fails closed: anything it can't confirm is pinned gets flagged. Its first run found 9 unpinned actions across the three workflows (checkout, configure-aws-credentials and setup-terraform in each). I pushed it before pinning so the PR went red, then pinned them and it went green
- Replaced IP-based access with the way a company would do it. Set up IAM Identity Center (single-Region, MFA on every sign-in) with `PlatformAdmin` and `ReadOnly` permission sets, and SSO profiles on my laptop, so no access keys are needed
- EKS module: `admin_principal_arn` replaced by an `access_entries` map (admin, edit or view, cluster or namespace scope). Dev looks up the SSO roles by exact name pattern, so no ARN is hard-coded or stored as a secret
- EKS module: a module-owned SG on the control plane ENIs controls private API access, through `api_access_security_group_ids` and `api_access_cidrs`. `admin_cidrs` became `public_access_cidrs`, and `0.0.0.0/0` is rejected in both
- New `modules/ssm_access`: a private host (no public IP, no ingress, IMDSv2, encrypted disk) that forwards to targets passed in as a map, so it isn't tied to EKS
- Dev's access is one `access` block in tfvars (SSM host, private CIDRs, public CIDRs), all off by default, with a `check` that warns when nothing is on
- Removed the module-level `depends_on` on EKS. It delayed every data source in the module, so IAM role names could show as replaced. The VPC's `endpoints_sg_id` output now waits for the endpoints instead
- Switched the VPC's endpoint client rules to `aws_vpc_security_group_ingress_rule`, to match the rule type EKS uses on the same SG
- Added tests to the EKS module (11) and the SSM access module (3). All three suites run in CI before the AWS login. CI caught one I'd missed locally: the SSM test file was never updated when `vpc_id` became required
- Deployed and tested it: kubectl through the SSM tunnel as `PlatformAdmin` (3 nodes Ready) and as `ReadOnly` (can read pods, can't list nodes or create anything). Then turned the public endpoint off with an in-place update, confirmed the direct address times out from outside, and that kubectl still works through SSM
- Removed my IP everywhere: `secrets.auto.tfvars`, the variable, the IP mask steps and the `ADMIN_CIDRS` secret. Trivy's public endpoint findings (AWS-0040, AWS-0041) are gone
- Found the account ID in CI logs: the SSO role ARNs in the plan, and `role-to-assume` in the credentials step. Moved the role ARNs to secrets, added a step that masks the account ID, and deleted the old logs
- Cleaned up GitHub: deleted leftover long-lived AWS access key secrets from before OIDC, the `ADMIN_PRINCIPAL_ARN` variable and the old role variables
- CloudTrail showed a local plan had quietly used my old IAM user's access key from a terminal without `AWS_PROFILE`. Made SSO the default in every terminal, and the key is on track to be deactivated
- Turned the plan into a reusable workflow (`terraform-ci.yml`, `workflow_call`): inputs for the folder, region, Terraform version, test folders and Trivy settings, one explicitly passed secret, and inputs passed into scripts through `env` to avoid script injection. `plan.yml` is now two short jobs, the pinning checker and a call to the template. Updated the ruleset's required checks to the new names
- Released it as `ci-v1.0.0` (an annotated tag, plus a GitHub Release with the pinned `uses:` line). Protected `ci-v*` tags with a tag ruleset. The first delete test went through because the pattern was `ci.*`. Fixed it, and the second test was rejected
- Added a concurrency guard to deploy and destroy (`deploy-dev`, no cancelling), so an apply and a destroy can never overlap, and a second deploy waits instead of cutting the first one off
- Set this repo's Git email to GitHub's noreply address after the tag showed my personal email, and turned on GitHub's block for pushes that expose it

## Run it

```
aws sso login --profile sadia-admin
export AWS_PROFILE=sadia-admin
cd envs/dev
terraform init && terraform plan && terraform apply
```

To use kubectl, open an SSM tunnel to the private API and point kubeconfig at it. The steps are in `modules/ssm_access/README.md`.

Destroy when done. The stack is about $0.96/hr: 3 × m5.xlarge (about $0.58), 27 endpoint ENIs (about $0.27), the control plane ($0.10) and the SSM host (about $0.01).

## CI/CD

| Workflow | Trigger | What it does |
|---|---|---|
| Plan | Every PR to `main` (required checks: `pin-check`, `terraform-plan / plan`) | Pinning checker and its tests, then the reusable CI workflow: VPC, EKS and SSM access module tests, fmt check, validate, plan and a Trivy scan |
| Deploy | Merge to `main` (or manual), then approval in the `dev` environment | plan and apply |
| Destroy | Manual, type `yes`, then approval in the `dev` environment | destroy plan and apply |

All three use OIDC, so there are no AWS keys in GitHub. Plan assumes a read-only role (`AWS_PLAN_ROLE`) that only PR runs can use. Deploy and destroy assume the apply role (`AWS_IAM_ROLE`), which only jobs in the approved `dev` environment can use. Both role ARNs are secrets, and the account ID is masked in the logs. The only repo variable is `REGION`.

## Reusable CI (golden path)

`.github/workflows/terraform-ci.yml` is a reusable workflow (`on: workflow_call`). Any repo or environment can run the same checks by calling it, instead of copying the steps. Released as `ci-v1.0.0`.

It runs, in order: module tests, OIDC login, account ID mask, `fmt -check`, `validate`, `plan` and a Trivy scan of the plan. A caller can't skip any of them.

**Scope:** this release covers the **plan** only. `deploy.yml` and `destroy.yml` still have their own steps. A reusable apply workflow is next (`ci-v1.1.0`). It will be released once it's been tested on a real deploy, since an apply can only really be proven by running one.

**Use it from another repo:**

```yaml
permissions:
  id-token: write
  contents: read

jobs:
  terraform-plan:
    uses: sheriffmj/sadia_vpc/.github/workflows/terraform-ci.yml@457861b7b0646c617fd631895f580c80f8e65983 # ci-v1.0.0
    with:
      working_directory: envs/prod
      aws_region: us-east-1
      test_directories: modules/network modules/app
    secrets:
      aws_role_arn: ${{ secrets.AWS_PLAN_ROLE }}
```

| Input | Default | What it does |
|---|---|---|
| `working_directory` | required | Root module to plan |
| `aws_region` | required | Region for the provider and the AWS CLI |
| `terraform_version` | `1.10.0` | Terraform version to install |
| `test_directories` | `""` | Space-separated module folders to run `terraform test` in |
| `trivy_severity` | `HIGH,CRITICAL` | Severities Trivy reports |
| `trivy_exit_code` | `"0"` | `0` = report only, `1` = fail on findings |

The only secret is `aws_role_arn`, passed explicitly (no `secrets: inherit`), so the workflow sees nothing else. The caller must grant `id-token: write`, or the OIDC login fails.

**Versioning:**

- Releases are tags named `ci-vMAJOR.MINOR.PATCH`. A new feature is a minor version, and a change that breaks callers (like renaming an input) is a major version.
- Pin by commit SHA, with the tag in a comment, the same rule as every other action. A tag ruleset blocks moving or deleting `ci-v*` tags, so a release always means the same code.
- Upgrades are a deliberate PR that bumps the SHA (Dependabot can open those).
- This repo calls the template by local path (`./.github/workflows/terraform-ci.yml`), so a PR that changes it is tested with its own changes before it's released.


## TODO

The infrastructure is up. Next is making the cluster something you'd actually run workloads on. With no internet egress, most items also need a VPC endpoint and their images in ECR.

**Image supply**
- ECR pull-through cache rules for Docker Hub, `ghcr.io`, `registry.k8s.io` and Quay. ECR fetches upstream, so the nodes still only talk to ECR
- ECR image scanning on push

**Observability**
- metrics-server (needed by HPA and `kubectl top`)
- Prometheus + Grafana, or Amazon Managed Prometheus / Grafana
- Fluent Bit or Container Insights to CloudWatch
- Endpoints: `monitoring`, and `aps-workspaces` if using AMP

**Autoscaling**
- HPA per service
- Karpenter (or Cluster Autoscaler) for nodes, keeping a small managed group for system pods
- Endpoints: `autoscaling`, plus `sqs` and `pricing` for Karpenter

**Load balancing**
- AWS Load Balancer Controller for ALB/NLB from Ingress and Service
- Subnet tags `kubernetes.io/role/elb` and `kubernetes.io/role/internal-elb`
- Endpoint: `elasticloadbalancing`
- The controller creates and manages its own security groups for each load balancer

**Securing CI/CD**
- ~~Plan on PR with fmt, validate and a Trivy scan~~ done
- ~~Apply on merge behind a GitHub environment with required approval~~ done
- ~~Mask admin IPs in CI logs~~ done, and later removed: there's no IP to mask anymore
- ~~Private API with SSO and SSM access, no public endpoint~~ done
- ~~Keep the account ID out of CI logs (role ARNs as secrets, account ID masked)~~ done
- Deactivate, then delete, the old IAM user's access key
- Move sadia out of the management account into the `dev` account (the organization already has dev, prod, log archive, security tooling and shared services accounts)
- ~~Separate plan and apply roles, OIDC trust scoped to exact subjects~~ done
- ~~Concurrency guard on deploy and destroy~~ done
- Scope the apply role's permissions down from admin
- ~~Branch protection on `main` (PR and passing plan required)~~ done
- ~~Terraform tests for the VPC, EKS and SSM access modules, run in the plan workflow~~ done
- ~~Pin every action to a commit SHA, enforced by a script on every PR~~ done
- More scripts: a one-command connect script (SSO login, tunnel, kubeconfig), an OIDC trust policy auditor, a vCPU capacity check, a nightly orphan finder, a post-deploy health check, and an image check once the pull-through cache is in
- Upgrade the AWS provider to v6: switch `data.aws_region.current.name` to `.region`, test all three modules, then lift the `< 6.0` cap
- Switch Trivy to blocking (`exit-code: 1`) once KMS is in (the public endpoint findings are already gone), and add the same scan to deploy as a last check
- ~~Reusable plan workflow, released as `ci-v1.0.0`~~ done. Next: a reusable apply workflow (`ci-v1.1.0`), tested on a real deploy, so `deploy.yml` and `destroy.yml` become short callers too
- GitOps (Argo CD or Flux) for app deploys, so CI never holds cluster credentials

**Cluster hardening**
- KMS encryption for secrets (Trivy AWS-0039) and the log group, plus VPC flow logs
- EKS Pod Identity or IRSA for workload AWS access (Pod Identity needs the `eks-auth` endpoint)
- Network policies, Pod Security Standards, PDBs and topology spread constraints