# 02 · Make your first call with the Python SDK

List the environments you can see, with their type and region.

| | |
| --- | --- |
| **API** | [List environments](https://learn.microsoft.com/rest/api/power-platform/environmentmanagement/environments/list-environments-for-user) · `GET /environmentmanagement/environments` |
| **Permission** | `EnvironmentManagement.Read` (delegated) or an RBAC Reader role |

## Run

```powershell
python 02-first-call/main.py
```

Expected output (your environments will differ):

```text
Contoso (default)                    Default       unitedstates
Contoso Dev                          Sandbox       unitedstates
```

## How it works

Request builders mirror the URL: `client.environmentmanagement.environments` is
`/environmentmanagement/environments`. Query parameters go in a `RequestConfiguration`.

**Next:** [03-paging-and-errors](../03-paging-and-errors/README.md)
