# 02 · Make your first call with the Power Platform CLI

| | |
| --- | --- |
| **API** | [List environments](https://learn.microsoft.com/rest/api/power-platform/environmentmanagement/environments/list-environments-for-user) |
| **Command** | `pac environment-management list-environments-for-user` |

```powershell
pac environment-management list-environments-for-user --top 10 --columns displayName,type,geo
```

Get the full response as JSON for scripting:

```powershell
$environments = pac environment-management list-environments-for-user --top 10 --json | ConvertFrom-Json
```

`--select`, `--filter`, and `--orderby` work like their OData query options. For example:

```powershell
pac environment-management list-environments-for-user --filter "type eq 'Sandbox'" --columns displayName,id
```

**Next:** [03-paging-and-errors](../03-paging-and-errors/README.md)
