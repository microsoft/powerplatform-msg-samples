import os
import sys

from azure.identity import ClientSecretCredential, InteractiveBrowserCredential
from kiota_authentication_azure.azure_identity_authentication_provider import (
    AzureIdentityAuthenticationProvider,
)
from kiota_http.httpx_request_adapter import HttpxRequestAdapter
from mspp_management.service_client_base import ServiceClientBase

API_BASE_URL = "https://api.powerplatform.com"  # the only supported endpoint
API_VERSION = "2024-10-01"


def required(name: str) -> str:
    value = os.environ.get(name)
    if not value:
        sys.exit(f"Set the {name} environment variable. See the README.")
    return value


def create_client() -> ServiceClientBase:
    """Interactive sign-in by default; pass --service-principal to use a client secret."""
    client_id = required("PPAPI_CLIENT_ID")
    if "--service-principal" in sys.argv:
        credential = ClientSecretCredential(
            tenant_id=required("PPAPI_TENANT_ID"),
            client_id=client_id,
            client_secret=required("PPAPI_CLIENT_SECRET"),
        )
    else:
        credential = InteractiveBrowserCredential(client_id=client_id, tenant_id=os.environ.get("PPAPI_TENANT_ID"))

    auth_provider = AzureIdentityAuthenticationProvider(
        credential, scopes=["https://api.powerplatform.com/.default"]
    )
    adapter = HttpxRequestAdapter(auth_provider)
    adapter.base_url = API_BASE_URL
    return ServiceClientBase(adapter)

from kiota_abstractions.base_request_configuration import RequestConfiguration
from mspp_management.environmentmanagement.environments.item.operations.operations_request_builder import (
    OperationsRequestBuilder,
)


async def main() -> None:
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    if not args:
        sys.exit("Pass an environment ID: python 04-long-running-operations/main.py <environment ID>")
    environment_id = args[0]

    client = create_client()
    operations = client.environmentmanagement.environments.by_environment_id(environment_id).operations
    continuation_token = None
    while True:
        config = RequestConfiguration(
            query_parameters=OperationsRequestBuilder.OperationsRequestBuilderGetQueryParameters(
                api_version=API_VERSION, limit="10", continuation_token=continuation_token
            )
        )
        page = await operations.get(request_configuration=config)
        for operation in (page.collection if page else None) or []:
            started = operation.start_time.strftime("%Y-%m-%d %H:%M") if operation.start_time else ""
            ended = operation.end_time.strftime("%Y-%m-%d %H:%M") if operation.end_time else "(in progress)"
            print(f"{operation.name or '':14} {str(operation.status or ''):11} {started} → {ended}")
        continuation_token = page.continuation_token if page else None
        if not continuation_token:
            break


if __name__ == "__main__":
    import asyncio

    asyncio.run(main())
