# 04 · Track long-running operations with the Power Platform CLI

Environment lifecycle actions such as copy, reset, and restore run in the background. Track them through the
environment's operations.

## List recent operations for an environment

```powershell
pac environment-management get-operations-for-environment --environment <environment ID> --limit 10
```

Responses are paged. Pass the continuation token from one response to get the next page:

```powershell
pac environment-management get-operations-for-environment --environment <environment ID> --limit 10 --continuation-token <token>
```

## Check one operation

```powershell
pac environment-management get-environment-operation-by-id --target-environment-id <environment ID> --operation-id <operation ID>
```

To wait for an operation, run that command every 30 to 60 seconds until its status is `Succeeded`, `Failed`,
or `Canceled`.
