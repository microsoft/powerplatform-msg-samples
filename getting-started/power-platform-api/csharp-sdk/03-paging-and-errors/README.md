# 03 · Page through results and handle errors with the C# SDK

Read every environment, a few at a time, and handle errors the API returns.

## What you'll learn

- Follow `OdataNextlink` with `WithUrl(...)` until there are no more pages
- Catch `ApiException` and read `ResponseStatusCode`
- How throttling works: the SDK's built-in retry handler retries `429`, `503`, and `504` responses and honors
  the `Retry-After` header, so you only see a throttling error after its retries run out

## Run

```powershell
cd getting-started/power-platform-api/csharp-sdk/03-paging-and-errors
dotnet run
```

Expected output:

```text
Page 1: 5 environment(s)
Page 2: 3 environment(s)
Read 8 environment(s) in 2 page(s).
Looking up an environment that doesn't exist...
The API returned 404. Check the ID and your permissions.
```

**Next:** [04-long-running-operations](../04-long-running-operations/README.md)
