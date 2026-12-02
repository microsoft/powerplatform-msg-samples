# 02 · Make your first call with the C# SDK

List the environments you can see, with their type and region.

| | |
| --- | --- |
| **API** | [List environments](https://learn.microsoft.com/rest/api/power-platform/environmentmanagement/environments/list-environments-for-user) · `GET /environmentmanagement/environments` |
| **Permission** | `EnvironmentManagement.Read` (delegated) or an RBAC Reader role |

## Run

```powershell
cd getting-started/power-platform-api/csharp-sdk/02-first-call
dotnet run
```

Expected output (your environments will differ):

```text
Contoso (default)                    Default       unitedstates
Contoso Dev                          Sandbox       unitedstates
```

## How it works

Request builders mirror the URL: `client.Environmentmanagement.Environments` is
`/environmentmanagement/environments`. `QueryParameters` sets `api-version`, `$top`, `$select`, and `$filter`.
The response is an `EnvironmentList` whose `Value` holds the environments.

**Next:** [03-paging-and-errors](../03-paging-and-errors/README.md)
