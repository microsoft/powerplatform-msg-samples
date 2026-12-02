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
from mspp_management.environmentmanagement.environments.environments_request_builder import (
    EnvironmentsRequestBuilder,
)


async def main() -> None:
    client = create_client()
    config = RequestConfiguration(
        query_parameters=EnvironmentsRequestBuilder.EnvironmentsRequestBuilderGetQueryParameters(
            api_version=API_VERSION, top=10
        )
    )
    # GET https://api.powerplatform.com/environmentmanagement/environments
    environments = await client.environmentmanagement.environments.get(request_configuration=config)
    for environment in (environments.value if environments else None) or []:
        print(f"{environment.display_name or '':36} {environment.type or '':13} {environment.geo or ''}")


if __name__ == "__main__":
    import asyncio

    asyncio.run(main())
