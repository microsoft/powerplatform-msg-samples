# 02 · Build a flow that lists environments

1. Create an **Instant cloud flow** with the **Manually trigger a flow** trigger.
2. Add the **Power Platform for Admins V2** action **Retrieve a list of environments**.
3. Add **Apply to each** over the action's `value` output.
4. Inside the loop, add a **Compose** action with the environment's `displayName`.
5. Save and test the flow.

Each **Compose** run shows one environment name. Open the action's outputs to see every property the API returns.

**Next:** [03-paging-and-errors](../03-paging-and-errors/README.md)
