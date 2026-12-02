# 03 · Page through results and handle errors with the Power Platform CLI

## Paging

Use `--top` and `--skip` to read results a page at a time:

```powershell
$pageSize = 5
$skip = 0
do {
    $page = pac environment-management list-environments-for-user --top $pageSize --skip $skip --json | ConvertFrom-Json
    $page.value | ForEach-Object { $_.displayName }
    $skip += $pageSize
} while ($page.value.Count -eq $pageSize)
```

## Errors in scripts

The Power Platform CLI writes errors to the console and returns a non-zero exit code. Check it after each command:

```powershell
pac environment-management get-environment-by-id-for-user --environment-id 00000000-0000-0000-0000-000000000000
if ($LASTEXITCODE -ne 0) {
    Write-Warning "The command failed. Check the ID, your active auth profile (pac auth who), and your permissions."
}
```

If the service throttles you (HTTP 429), wait before you retry, and slow down loops that make many calls.

**Next:** [04-long-running-operations](../04-long-running-operations/README.md)
