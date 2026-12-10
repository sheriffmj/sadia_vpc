# sadia

A private Kubernetes platform on AWS, built from my own reusable Terraform modules.

Nothing in the private subnets can reach the internet. There's no NAT gateway and no internet route, and the nodes talk to AWS only through VPC endpoints. It's the kind of locked-down network a bank or other regulated company would run Kubernetes in.

**At a glance**

- **Network:** a 3-AZ VPC with zero egress, 11 interface endpoints and an S3 gateway endpoint
- **Cluster:** EKS with a private-only API, managed node groups on AL2023, managed add-ons (including Pod Identity and metrics-server), access granted explicitly through access entries, and Kubernetes secrets and control plane logs encrypted with KMS
- **Access:** engineers sign in with SSO (IAM Identity Center, MFA, no access keys) and reach the API through an SSM tunnel. No public endpoint, no IP allowlist, no SSH
- **Code:** three reusable modules (`vpc`, `eks`, `ssm_access`), each with its own tests. Environments only hold values
- **CI/CD:** GitHub Actions with OIDC and no stored keys. Every PR runs the module tests, a plan and a Trivy scan that blocks HIGH and CRITICAL findings, deploys wait for my approval, and `main` only changes through a PR with a passing plan
- **App delivery:** a reusable app build template (lint, tests, cached image build, Trivy image scan, push only after a passing scan), proven on a three-language sample app
- **Status:** the infrastructure, access model and pipeline are done. Plan and apply are reusable, versioned workflows (`ci-v2.0.0`), and the app build template is `ci-v2.1.0`. Next is pipeline metrics, then getting images in through ECR

![Architecture](docs/architecture.svg)

## Layout

```
sadia/
├── .github/workflows/  # callers (plan, deploy, destroy) and reusable templates (reusable-*: Terraform plan and apply, app build)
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

**Secrets and control plane logs encrypted with KMS.**
Why: Kubernetes Secrets are stored in etcd, and the control plane logs include the audit log. With a customer managed key, I control rotation and access, and every use of the key is in CloudTrail. The EKS module creates a key with rotation on, or uses one passed in, which is how a company with a central security team would run it.
Trade-off: secrets encryption can't be turned off, and changing the key replaces the cluster. Dev uses a module-created key, so each deploy makes a new one and each destroy schedules it for deletion. That's fine for a stack that's often down, and costs cents. A long-lived key in its own stack is on the TODO list.

**Explicit cluster access, bootstrap admin off.**
Why: access is the same whether `apply` runs from a laptop or from CI. Nobody gets a hidden admin entry just for running Terraform, and the CI role never needs Kubernetes access.
Trade-off: if no access entry is declared, nobody can get in. Dev declares the two SSO roles, found by name pattern so no ARN is hard-coded.

**S3 backend with native locking (`use_lockfile`).**
Why: Terraform 1.10 locks in S3 itself, so there's no DynamoDB table to create, pay for or manage.

**Plan on the PR, apply on merge, behind an approval.**
Why: the PR shows the plan and a Trivy scan before anything is merged, and a HIGH or CRITICAL finding fails the required check, so it can't be merged. Merging starts the deploy, but it waits in the `dev` GitHub environment until I approve it, and only `main` can deploy there. Destroy goes through the same approval on top of typing `yes`. CI reaches AWS through OIDC, so there are no stored access keys.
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

**Reusable workflows: safety rules in the template, preferences in the caller.**
Why: plan and apply are reusable workflows that callers can't change the steps of. Anything that protects the account lives in the template: the apply runs in the GitHub environment the caller names (so the approval and the apply role's trust both apply), a concurrency group per environment means an apply and a destroy can never overlap, and Trivy blocks by default. Things that are only convenience, like cancelling an outdated PR plan, are set by the caller. Only one secret is passed in, explicitly, so a template sees nothing else.
Trade-off: the pinning checker isn't in the template yet, because the script lives in this repo. Packaging it as a composite action is on the TODO list.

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
- Ran a local Trivy baseline before the KMS work. A plain `trivy config .` showed five control plane logging findings (AWS-0038), but they were false: Trivy couldn't see dev's tfvars. With `--tf-vars`, the real list was three: secrets not encrypted (AWS-0039, HIGH), log group not encrypted (AWS-0017, LOW) and no VPC flow logs (AWS-0178, MEDIUM)
- Added KMS to the EKS module: Kubernetes secrets and the control plane log group use one key. The module creates it (rotation on, 7-day deletion window) or uses a passed `kms_key_arn`. The key policy lets CloudWatch Logs use it for this cluster's log group only, and the cluster role can only use the key, not grant it. Three new tests cover both key paths and the deletion window (14 in the module). Trivy's AWS-0039 and AWS-0017 are gone, so the plan scan has no HIGH or CRITICAL findings left
- Made Trivy blocking. It's now the template's default (`trivy_exit_code: "1"`), so a HIGH or CRITICAL finding fails the PR
- Built a reusable apply workflow (`reusable-terraform-apply.yml`): it plans to a file and applies that exact file, runs in the environment the caller names, has a per-environment concurrency group, and can do a destroy with log group cleanup. `deploy.yml` and `destroy.yml` are now short callers
- Renamed the plan template from `terraform-ci.yml` to `reusable-terraform-plan.yml`, so templates and callers are easy to tell apart (GitHub doesn't allow subfolders in `.github/workflows`). The rename breaks callers' `uses:` paths, so the release with both templates is `ci-v2.0.0`
- Deployed and destroyed through the new templates, and checked KMS on the live cluster: secrets encryption on, and the log group using the module's key. Released `ci-v2.0.0`
- Added managed EKS add-ons (vpc-cni, kube-proxy, Pod Identity agent, CoreDNS, metrics-server) and turned off EKS's own unmanaged copies, so every add-on and version is in code. Networking add-ons install before the nodes, the rest after. Raised the EKS module's provider floor to 5.57 for this
- Added the `eks-auth` endpoint to the VPC's base list, and an `additional_interface_endpoints` input that adds to the base instead of replacing it, so a team adding one endpoint can't drop the ones nodes need. Dev adds `elasticloadbalancing`
- Tagged the private subnets for internal load balancers only, ready for the Load Balancer Controller. Module tests are now 17 (EKS), 9 (VPC) and 3 (SSM access)
- Moved sadia out of the management account into the organization's `dev` account. The management account should only run the organization (billing, SSO, SCPs), and SCPs don't apply to it, so workloads there have no guardrails. Since the stack was destroyed, nothing had to migrate: I confirmed the old state was empty, created a versioned, encrypted, private state bucket in dev, and initialised fresh. Recreated the GitHub OIDC provider and both CI roles in dev with the same exact trust policies, pointed the lock policy at the new bucket, and updated the two role secrets
- The dev account's vCPU quota was 5, the default for a new account, against 14 for the normal 3 nodes plus the SSM host. Quotas are per account, so I requested an increase before deploying
- Renamed my SSO profiles by account and role (`mgmt-admin`, `dev-admin`, `dev-readonly`), so every command shows where it runs. Found that `aws configure sso` writes to whatever `AWS_PROFILE` is set to instead of asking for a name, which overwrote a profile twice; `--profile <name>` fixed it
- Deleted the old CI roles, OIDC provider and state objects from the management account, after dev had deployed
- Built a reusable app build template (`reusable-app-build.yml`): lint, unit tests, a BuildKit build with a registry cache, a Trivy image scan, and a push only after the scan passes, never from PRs. Teams pick GHCR, ECR (OIDC) or another registry
- Tested it on [a fork of Docker's voting app](https://github.com/sheriffmj/example-voting-app) (Python, Node and .NET). The scan gate blocked all 3 images on the first run. I fixed the causes: unpatched base images, end-of-life Node 18 and .NET 7, old dependencies, and npm and setuptools left in runtime images. All 3 then passed, and the app still worked end to end
- Measured the registry cache: the Build image step went from 32–38s cold to 10–15s fully cached, per image

## Run it

```
aws sso login --profile <your-admin-profile>
export AWS_PROFILE=<your-admin-profile>
cd envs/dev
terraform init && terraform plan && terraform apply
```

`<your-admin-profile>` is an AWS CLI profile for your SSO admin role in the account the stack runs in (for sadia, the `dev` account). Create one with `aws configure sso --profile <name>`.

To use kubectl, open an SSM tunnel to the private API and point kubeconfig at it. The steps are in `modules/ssm_access/README.md`.

Destroy when done. The stack is about $1.02/hr: 3 × m5.xlarge (about $0.58), 33 endpoint ENIs (about $0.33), the control plane ($0.10) and the SSM host (about $0.01). The KMS key adds about $1/month, billed hourly, so a few cents per test.

## CI/CD

| Workflow | Trigger | What it does |
|---|---|---|
| Plan | Every PR to `main` (required checks: `pin-check`, `terraform-plan / plan`) | Pinning checker and its tests, then the reusable plan template: VPC, EKS and SSM access module tests, fmt check, validate, plan and a Trivy scan that fails on HIGH or CRITICAL |
| Deploy | Merge to `main` (or manual), then approval in the `dev` environment | The reusable apply template: plan to a file, apply that file |
| Destroy | Manual, type `yes`, then approval in the `dev` environment | The reusable apply template with `destroy: true`: destroy plan, apply, then delete the EKS log group if EKS recreated it |

All three use OIDC, so there are no AWS keys in GitHub. Plan assumes a read-only role (`AWS_PLAN_ROLE`) that only PR runs can use. Deploy and destroy assume the apply role (`AWS_IAM_ROLE`), which only jobs in the approved `dev` environment can use. Both role ARNs are secrets, and the account ID is masked in the logs. The only repo variable is `REGION`.

## Reusable CI (golden path)

Three reusable workflows (`on: workflow_call`). Any repo or environment can run the same pipeline by calling them, instead of copying the steps. The two Terraform templates were released as `ci-v2.0.0`, and the app build template as `ci-v2.1.0`.

| Template | What it runs |
|---|---|
| `reusable-terraform-plan.yml` | Module tests, OIDC login, account ID mask, `fmt -check`, `validate`, `plan` and a Trivy scan of the plan |
| `reusable-terraform-apply.yml` | OIDC login, account ID mask, `fmt -check`, `validate`, `plan` (or a destroy plan) to a file, then `apply` of that exact file. After a destroy, it can delete log groups that AWS recreated |
| `reusable-app-build.yml` | Optional lint and unit tests, a BuildKit image build with a registry cache, a Trivy image scan, then a push only if the scan passes and it isn't a PR |

A caller can't skip any step. The `reusable-` prefix marks the templates, since GitHub doesn't allow subfolders in `.github/workflows`. `plan.yml`, `deploy.yml` and `destroy.yml` are this repo's callers, and a working example of how to use the templates.

**Use them from another repo:**

```yaml
# plan.yml
on:
  pull_request:
    branches: [main]

permissions:
  id-token: write
  contents: read

concurrency:
  group: ${{ github.workflow }}-${{ github.ref }}
  cancel-in-progress: true

jobs:
  terraform-plan:
    uses: sheriffmj/sadia_vpc/.github/workflows/reusable-terraform-plan.yml@<commit-sha> # ci-v2.0.0
    with:
      working_directory: envs/prod
      aws_region: us-east-1
      test_directories: modules/network modules/app
    secrets:
      aws_role_arn: ${{ secrets.AWS_PLAN_ROLE }}
```

```yaml
# deploy.yml
on:
  push:
    branches: [main]

permissions:
  id-token: write
  contents: read

jobs:
  deploy:
    uses: sheriffmj/sadia_vpc/.github/workflows/reusable-terraform-apply.yml@<commit-sha> # ci-v2.0.0
    with:
      working_directory: envs/prod
      aws_region: us-east-1
      environment: prod
    secrets:
      aws_role_arn: ${{ secrets.AWS_APPLY_ROLE }}
```

The full pinned `uses:` lines are in the `ci-v2.0.0` GitHub Release.

**Plan inputs:**

| Input | Default | What it does |
|---|---|---|
| `working_directory` | required | Root module to plan |
| `aws_region` | required | Region for the provider and the AWS CLI |
| `terraform_version` | `1.10.0` | Terraform version to install |
| `test_directories` | `""` | Space-separated module folders to run `terraform test` in |
| `trivy_severity` | `HIGH,CRITICAL` | Severities Trivy checks |
| `trivy_exit_code` | `"1"` | `1` = fail on findings, `0` = report only |

**Apply inputs:**

| Input | Default | What it does |
|---|---|---|
| `working_directory` | required | Root module to apply |
| `aws_region` | required | Region for the provider and the AWS CLI |
| `environment` | required | GitHub environment the job runs in. Its approval rules and the role's OIDC trust apply |
| `terraform_version` | `1.10.0` | Terraform version to install |
| `destroy` | `false` | `true` = plan and apply a destroy |
| `cleanup_log_groups` | `""` | Space-separated log groups to delete after a destroy, if AWS recreated them |

Each Terraform template takes one secret, `aws_role_arn`, passed explicitly (no `secrets: inherit`), so it sees nothing else. The caller must grant `id-token: write`, or the OIDC login fails. Inputs reach scripts through `env`, not `${{ }}` inside `run`, so an input can't inject shell commands.

**App build template, from another repo** ([working example](https://github.com/sheriffmj/example-voting-app/blob/main/.github/workflows/build.yml)):

```yaml
# build.yml
on:
  push:
    branches: [main]
  pull_request:
    branches: [main]

permissions:
  contents: read
  packages: write

jobs:
  build:
    strategy:
      fail-fast: false
      matrix:
        service: [vote, result, worker]
    uses: sheriffmj/sadia_vpc/.github/workflows/reusable-app-build.yml@<commit-sha> # ci-v2.1.0
    with:
      image_name: voting-app-${{ matrix.service }}
      context: ${{ matrix.service }}
      dockerfile: ${{ matrix.service }}/Dockerfile
```

The template has no permissions of its own, so the caller grants what its registry needs: `packages: write` for GHCR, or `id-token: write` for ECR.

**App build inputs:**

| Input | Default | What it does |
|---|---|---|
| `registry` | `ghcr` | `ghcr` (GITHUB_TOKEN), `ecr` (OIDC role) or `other` (username and token) |
| `registry_host` | `""` | Registry host, for `other` only (for example `docker.io`) |
| `aws_region` | `""` | AWS region, for `ecr` |
| `image_name` | `""` (the repo name) | Image name. ghcr: under `ghcr.io/<owner>/`. ecr: the repository name. other: the path under the host |
| `context` | `.` | Build context folder |
| `dockerfile` | `Dockerfile` | Path to the Dockerfile |
| `lint_command` | `""` | Lint command. Empty = skipped |
| `test_command` | `""` | Unit test command. Empty = skipped |
| `push` | `true` | Push after a passing scan. Never on PRs |
| `cache` | `true` | Read the registry cache, and write it when pushing |
| `cache_ref` | `""` | Cache location. Default `<image>:buildcache` |
| `trivy_severity` | `HIGH,CRITICAL` | Severities Trivy checks |
| `trivy_exit_code` | `"1"` | `1` = fail on findings, `0` = report only |

Secrets, all optional: `aws_role_arn` for ECR, and `registry_username` and `registry_password` for other registries. Output: `image`, the full image reference with its commit SHA tag.

PRs read the cache but never write it, so a PR, including one from a fork, can't change what main builds from. The cache lives in the registry, so ephemeral runners get it too.

**Built in, not up to the caller:**

- The apply job runs in the named GitHub environment, so required approvals and the apply role's trust policy both apply.
- Applies are grouped per environment (`terraform-<environment>`) and never cancelled, so an apply and a destroy can't overlap, and a second deploy waits for the first.
- The apply uses the plan file it just made, so what's applied is exactly what was planned in that run.
- Trivy blocks on HIGH and CRITICAL unless a caller sets `trivy_exit_code: "0"`.
- The app build template scans the image before any push, so an image that fails the scan never reaches the registry.

**Versioning:**

- Releases are tags named `ci-vMAJOR.MINOR.PATCH`. A new feature is a minor version, and a change that breaks callers is a major version.
- `ci-v1.0.0`: the plan template, as `terraform-ci.yml`.
- `ci-v2.0.0`: adds the apply template. Breaking: the plan template is renamed to `reusable-terraform-plan.yml`, and Trivy now blocks by default. To upgrade, change the path in `uses:` and fix or accept any HIGH or CRITICAL findings.
- `ci-v2.1.0`: adds the app build template. Nothing changes for existing callers.
- Pin by commit SHA, with the tag in a comment, the same rule as every other action. A tag ruleset blocks moving or deleting `ci-v*` tags, so a release always means the same code.
- Upgrades are a deliberate PR that bumps the SHA (Dependabot can open those).
- This repo calls the Terraform templates by local path (`./.github/workflows/reusable-terraform-*.yml`), so a PR that changes them is tested with its own changes before it's released. The app build template has no caller here, so it's tested from the voting app fork, pinned to the commit under test.

## TODO

The infrastructure is up. Next is making the cluster something you'd actually run workloads on. With no internet egress, most items also need a VPC endpoint and their images in ECR.

**Image supply**
- ECR pull-through cache rules for Docker Hub, `ghcr.io`, `registry.k8s.io` and Quay. ECR fetches upstream, so the nodes still only talk to ECR
- ECR image scanning on push

**Observability**
- ~~metrics-server (needed by HPA and `kubectl top`)~~ done, as a managed add-on
- Prometheus + Grafana, or Amazon Managed Prometheus / Grafana
- Fluent Bit or Container Insights to CloudWatch
- Endpoints: `monitoring`, and `aps-workspaces` if using AMP

**Autoscaling**
- HPA per service
- Karpenter (or Cluster Autoscaler) for nodes, keeping a small managed group for system pods
- Endpoints: `autoscaling`, plus `sqs` and `pricing` for Karpenter

**Load balancing**
- AWS Load Balancer Controller for ALB/NLB from Ingress and Service
- ~~Endpoint `elasticloadbalancing` and internal subnet tags~~ done
- The controller creates and manages its own security groups for each load balancer

**Securing CI/CD**
- ~~Plan on PR with fmt, validate and a Trivy scan~~ done
- ~~Apply on merge behind a GitHub environment with required approval~~ done
- ~~Mask admin IPs in CI logs~~ done, and later removed: there's no IP to mask anymore
- ~~Private API with SSO and SSM access, no public endpoint~~ done
- ~~Keep the account ID out of CI logs (role ARNs as secrets, account ID masked)~~ done
- Deactivate, then delete, the old IAM user's access key
- ~~Move sadia out of the management account into the `dev` account~~ done
- ~~Delete the old CI roles, OIDC provider and state key from the management account, once dev has deployed~~ done
- A lifecycle rule on the state bucket, to expire old state versions after a set time
- A path filter on `deploy.yml`, so README-only changes don't start a deploy
- Bump `actions/checkout` off its Node 20 version, pinned to the new SHA
- ~~Reusable app build template, tested on a sample app~~ done (`ci-v2.1.0`). Next: auto-detect lint and test commands, fail when no tests are found unless a team opts out, a `runs_on` input, and dependency caching for pip, npm and NuGet
- Base images: scheduled rebuilds without the cache, or digest pinning with Dependabot, so cached `apt-get upgrade` layers don't go stale
- Trivy exceptions: report-only for a finding only through an approved exception with an expiry date
- Pipeline metrics: build duration, failure rate, queue time and cache hit rate in Prometheus and Grafana
- ~~Separate plan and apply roles, OIDC trust scoped to exact subjects~~ done
- ~~Concurrency guard on deploy and destroy~~ done
- Scope the apply role's permissions down from admin
- ~~Branch protection on `main` (PR and passing plan required)~~ done
- ~~Terraform tests for the VPC, EKS and SSM access modules, run in the plan workflow~~ done
- ~~Pin every action to a commit SHA, enforced by a script on every PR~~ done
- More scripts: a one-command connect script (SSO login, tunnel, kubeconfig), an OIDC trust policy auditor, a vCPU capacity check, a nightly orphan finder, a post-deploy health check, and an image check once the pull-through cache is in
- Upgrade the AWS provider to v6: switch `data.aws_region.current.name` to `.region`, test all three modules, then lift the `< 6.0` cap
- ~~Switch Trivy to blocking~~ done. Next: add the same scan to the apply template as a last check before apply
- ~~Reusable plan and apply workflows, released as `ci-v2.0.0`~~ done. Next: the pinning checker as a composite action, so other repos get it too
- GitOps (Argo CD or Flux) for app deploys, so CI never holds cluster credentials

**Cluster hardening**
- ~~KMS encryption for secrets and the log group~~ done
- A long-lived KMS key in its own stack, passed to dev with `kms_key_arn` and looked up by alias, so destroying dev never touches the key
- VPC flow logs in the VPC module, optional and on by default (Trivy AWS-0178)
- ~~EKS Pod Identity for workload AWS access~~ agent and `eks-auth` endpoint done. Next: a role per workload, starting with the Load Balancer Controller
- A separate `additional_addons` input for the EKS module, like the VPC's endpoints, so adding one add-on doesn't mean listing all of them
- Network policies, Pod Security Standards, PDBs and topology spread constraints