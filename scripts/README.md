# scripts

Small Python checks that run in the pipeline as guardrails. Each one is read-only, exits non-zero when it finds a problem, and keeps its logic in small functions that pytest can test without touching real files or AWS.

## check_action_pins.py

Fails if any `uses:` line in `.github/workflows` isn't pinned to a full 40-character commit SHA.

Why: a tag like `@v4` can be moved to different code at any time, which is how the March 2026 `trivy-action` compromise worked. A SHA can't be moved. Because `id-token: write` applies to the whole job, any unpinned action could request an AWS token, so every action needs pinning, not just the security tools.

| Exit code | Meaning |
|---|---|
| 0 | Every action is pinned |
| 1 | One or more actions aren't pinned. Each is listed as `file:line action@ref` |
| 2 | `.github/workflows` wasn't found. Run it from the repo root |

It fails closed: an action with no ref, or anything it can't confirm is a full SHA, is flagged. Local actions (`./path`) and `docker://` images are skipped.

```
python3 scripts/check_action_pins.py
```

Sample output:

```
FAIL: 1 action(s) not pinned to a full commit SHA:
  .github/workflows/plan.yml:28  actions/checkout@v4
```

To fix a finding, replace the tag with the commit SHA for that release, and keep the version in a comment:

```yaml
uses: actions/checkout@<40-character SHA> # v4.x.x
```

## Tests

```
python3 -m venv .venv && source .venv/bin/activate
pip install pytest
pytest scripts/tests -v
```

The tests cover the SHA rule (tags, short SHAs and empty refs fail), parsing `uses:` lines (comments dropped, local actions and other lines skipped), and a full scan of a temporary workflow folder. In CI they run with `pipx run pytest`, so no extra setup action is needed.

## Planned

- Connect script (`kube-connect.sh`): one command to reach the private cluster. SSO login only if the session expired, cluster endpoint and SSM host looked up from AWS, kubeconfig for both roles pointed at the tunnel, and the tunnel closed on Ctrl+C
- OIDC trust policy auditor: flags wildcards or missing subject conditions on roles that trust GitHub
- Capacity check: worst-case vCPU use against the quota, warning past 75%
- Orphan finder: nightly, report-only sweep for unattached volumes, ENIs, old snapshots and stale log groups
- Post-deploy health check: nodes Ready and system pods healthy after an apply
- Image check: every image points to ECR and exists there, once the pull-through cache is in