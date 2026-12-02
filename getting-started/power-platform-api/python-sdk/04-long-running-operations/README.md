# 04 · Track long-running operations with the Python SDK

Environment lifecycle actions such as copy, reset, and restore run in the background. You track them through
the environment's **operations**. This step lists recent operations for an environment. It only reads data.

| | |
| --- | --- |
| **API** | `GET /environmentmanagement/environments/{environmentId}/operations` |
| **Permission** | `EnvironmentManagement.Read` (delegated) or an RBAC Reader role |

## Run

```powershell
python 04-long-running-operations/main.py <environment ID>
```

Expected output:

```text
Reset          Succeeded   2026-11-30 17:02 → 2026-11-30 17:21
Copy           Running     2026-12-01 09:15 → (in progress)
```

## How it works

- Results come back in pages. Pass `continuation_token` from one response into the next request.
- To wait for an operation you started, poll its status every 30 to 60 seconds until it reaches a final state
  (`Succeeded`, `Failed`, or `Canceled`).
