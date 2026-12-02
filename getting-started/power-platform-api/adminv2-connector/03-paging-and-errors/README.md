# 03 · Turn on pagination, set retries, and catch errors

## Pagination

List actions return one page at a time. To get every result, open the action's **Settings**, turn on
**Pagination**, and set a **Threshold** (the maximum number of items to read).

## Retries and throttling

Under **Settings** > **Retry policy**, keep the default exponential policy. It retries throttled (429) and
transient failures and honors `Retry-After`. Avoid tight loops that call the connector many times in a row.

## Catching errors

Put the actions in a **Scope** named *Try*, then add a second **Scope** named *Catch* and set its
**Configure run after** to **has failed** and **has timed out**. In *Catch*, use `result('Try')` to read the
failed action's status code and message, then notify someone or log it.

**Next:** [04-long-running-operations](../04-long-running-operations/README.md)
