# 04 · Wait for a lifecycle operation to finish

Environment lifecycle actions such as copy, reset, and restore run in the background. To wait for one in a flow:

1. Start the action, or get the operation ID from **Gets the list of environment lifecycle operations for a
   specific environment**.
2. Add a **Do until** loop.
3. Inside the loop, add **Gets the status of a lifecycle operation scoped to a specific environment**, then a
   **Delay** of 1 minute.
4. Set the loop to end when the status is `Succeeded`, `Failed`, or `Canceled`, and set a sensible timeout
   (for example `PT2H`).

After the loop, branch on the final status to notify the requester.
