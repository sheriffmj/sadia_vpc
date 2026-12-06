# modules/ssm_access

A small private host for reaching private services through SSM Session Manager port forwarding. It has no public IP, no SSH and no inbound rules, and needs no VPN.

Built so engineers can run `kubectl` from a laptop against a private-only EKS API, but it knows nothing about EKS: it forwards to whatever SG and port the caller allows.

## How it works

1. An engineer signs in with SSO and starts an SSM port-forwarding session to this host.
2. The SSM agent on the host is already connected out to the SSM VPC endpoints, so nothing has to connect in.
3. The host forwards the connection to the target (for example the EKS API on 443).
4. On the laptop, `kubectl` points at `localhost:<port>`.

Who can start a session is decided by IAM (the SSO role needs `ssm:StartSession`). What they can do in the cluster is decided by EKS access entries. The host only carries traffic.

## Reusable

- Generic: targets come in as a map of SG and port (`forward_targets`), so the same module can forward to an EKS API, a database or anything else in the VPC.
- Takes IDs (VPC, subnet, endpoints SG, S3 prefix list), not other modules.
- Only changes its own SG. The target side (for example the EKS API allowing this host in) belongs to the target's module.
- Optional by design: an environment that uses a VPN or zero-trust access just doesn't call it.
- Tested on its own with a mocked provider.

## Design decisions

**No inbound rules at all.**
Why: SSM works because the agent calls out to the SSM endpoints. Nothing ever needs to connect in, so there's no port to scan or attack.

**`forward_targets` instead of an EKS-specific input.**
Why: the module stays a general-purpose access host. Each target gets one egress rule on this host's SG, on exactly the port listed.
Trade-off: the target still has to allow this host in, through its own input (`api_access_security_group_ids` on the EKS module).

**Amazon Linux 2023 on Graviton (`t4g.micro`).**
Why: the SSM agent comes installed, so there's no setup script, and it costs about $0.01/hr. `owners = ["amazon"]` means only official AWS images match.

**IMDSv2 required.**
Why: IMDSv1 answers any simple request, so an SSRF bug on the box could steal the role's credentials. IMDSv2 needs a session token from a `PUT` request, which most SSRF bugs can't send.

**Encrypted root disk.**
Why: a copy or snapshot of the disk can't be read without the key. The default EBS key adds no cost.

**`ignore_changes = [ami]`.**
Why: the AMI lookup always finds the newest release. Without the ignore, every new Amazon Linux release would replace the host on the next apply.

**Only the SSM policy on the role.**
Why: the host needs to register with SSM and nothing else.

## Resources

| Area | What gets created |
|---|---|
| Instance | `<project_name>-ssm-access`, no public IP, IMDSv2 only, encrypted root disk |
| IAM | `<project_name>-<region>-ssm-access-role` with `AmazonSSMManagedInstanceCore`, plus an instance profile |
| Security group | `<project_name>-ssm-access-sg`: no ingress. Egress 443 to the endpoints SG and the S3 prefix list, plus one rule per `forward_targets` entry |

## Usage

```hcl
module "ssm_access" {
  source = "../../modules/ssm_access"

  project_name                = var.project_name
  vpc_id                      = module.vpc.vpc_id
  subnet_id                   = module.vpc.private_subnet_ids[0]
  endpoints_security_group_id = module.vpc.endpoints_sg_id
  s3_prefix_list_id           = module.vpc.s3_prefix_list_id

  forward_targets = {
    eks_api = {
      security_group_id = module.eks.api_access_security_group_id
      port              = 443
    }
  }
}
```

The other two sides have to allow the host in:

```hcl
# VPC module: let the host reach the SSM endpoints
endpoint_client_security_group_ids = { ssm_access = module.ssm_access.security_group_id }

# EKS module: let the host reach the private API
api_access_security_group_ids = { ssm_access = module.ssm_access.security_group_id }
```

Don't add `depends_on` to the module call. The host doesn't need the endpoints at boot (the agent retries until they're ready), and a module-level `depends_on` delays every data source inside the module.

## Connecting to EKS

Start the tunnel (leave this terminal open):

```
aws ssm start-session --target <instance_id> \
  --document-name AWS-StartPortForwardingSessionToRemoteHost \
  --parameters '{"host":["<cluster-endpoint-hostname>"],"portNumber":["443"],"localPortNumber":["8443"]}'
```

In another terminal, point kubeconfig at the tunnel:

```
aws eks update-kubeconfig --name <cluster> --alias admin --user-alias admin --profile <sso-profile>
kubectl config set-cluster <cluster-arn> --server=https://localhost:8443
kubectl config set clusters.<cluster-arn>.tls-server-name <cluster-endpoint-hostname>
kubectl --context admin get nodes
```

- `tls-server-name` is needed because the cluster's certificate is for its real hostname, not `localhost`.
- `--user-alias` keeps each role's kubeconfig user separate. Without it, a second `update-kubeconfig` overwrites the first.
- `update-kubeconfig` resets the cluster entry, so run the two `set` commands again after it.
- Needs the Session Manager plugin on the laptop.

## Inputs

| Name | Type | Default | Description |
|---|---|---|---|
| `project_name` | string | required | Prefix for resource names |
| `vpc_id` | string | required | VPC the host runs in |
| `subnet_id` | string | required | Private subnet for the host |
| `endpoints_security_group_id` | string | required | VPC endpoints SG, so the SSM agent can reach SSM |
| `s3_prefix_list_id` | string | required | S3 gateway endpoint prefix list ID |
| `instance_type` | string | `t4g.micro` | Must be arm64 (Graviton) to match the AMI |
| `forward_targets` | map(object) | `{}` | Name => `security_group_id` and `port` the host may forward to (1–65535) |

## Outputs

| Name | Description |
|---|---|
| `instance_id` | Target for `aws ssm start-session` |
| `security_group_id` | The host's SG, to allow it into the endpoints and targets |

## Testing

`tests/ssm_access.tftest.hcl` runs with a mocked AWS provider.

| Test | Checks |
|---|---|
| `locked_down_by_default` | No public IP, IMDSv2 required, no forward targets unless added |
| `forward_target_gets_egress` | A target gets an egress rule on its port |
| `rejects_bad_port` | A port outside 1–65535 fails |

```
cd modules/ssm_access
terraform init -backend=false
terraform test
```

## Notes

- **Needs the `ssm`, `ssmmessages` and `ec2messages` endpoints.** `modules/vpc` creates them by default.
- **Sessions close when idle** (about 20 minutes by default). Restart the tunnel when kubectl gets "connection refused" on `localhost:8443`.
- **One host in one AZ.** If that AZ is down, the tunnel is too. For more resilience, run one host per AZ or use a VPN.