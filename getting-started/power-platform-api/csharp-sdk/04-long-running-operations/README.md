# 04 · Track long-running operations with the C# SDK

Environment lifecycle actions such as copy, reset, and restore run in the background. Starting one returns
quickly, and you track progress through the environment's **operations**. This step lists recent operations
for an environment and shows each one's status. It only reads data.

| | |
| --- | --- |
| **API** | `GET /environmentmanagement/environments/{environmentId}/operations` |
| **Permission** | `EnvironmentManagement.Read` (delegated) or an RBAC Reader role |

## Run

```powershell
cd getting-started/power-platform-api/csharp-sdk/04-long-running-operations
dotnet run -- <environment ID>
```

Expected output:

```text
Reset          Succeeded   2026-11-30 17:02 → 2026-11-30 17:21
Copy           Running     2026-12-01 09:15 → (in progress)
```

## How it works

- Results come back in pages. Pass `ContinuationToken` from one response into the next request until it's empty.
- To wait for an operation you started, poll its status every 30 to 60 seconds until it reaches a final state
  (`Succeeded`, `Failed`, or `Canceled`). Don't poll faster: it doesn't finish sooner, and you may be throttled.
