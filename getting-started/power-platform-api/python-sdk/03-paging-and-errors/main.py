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

from kiota_abstractions.api_error import APIError
from mspp_management.environmentmanagement.environments.item.environment_item_request_builder import (
    EnvironmentItemRequestBuilder,
)


async def main() -> None:
    client = create_client()
    environments = client.environmentmanagement.environments

    # 1. Paging: ask for small pages and follow the next link until it's empty.
    config = RequestConfiguration(
        query_parameters=EnvironmentsRequestBuilder.EnvironmentsRequestBuilderGetQueryParameters(
            api_version=API_VERSION, top=5
        )
    )
    page = await environments.get(request_configuration=config)
    page_number, total = 0, 0
    while page:
        page_number += 1
        count = len(page.value or [])
        total += count
        print(f"Page {page_number}: {count} environment(s)")
        if not page.odata_nextlink:
            break
        # The next link is a full URL on https://api.powerplatform.com that already includes the query.
        page = await environments.with_url(page.odata_nextlink).get()
    print(f"Read {total} environment(s) in {page_number} page(s).")

    # 2. Errors: the SDK raises APIError (or a typed subclass) for 4xx and 5xx responses.
    print("Looking up an environment that doesn't exist...")
    item_config = RequestConfiguration(
        query_parameters=EnvironmentItemRequestBuilder.EnvironmentItemRequestBuilderGetQueryParameters(
            api_version=API_VERSION
        )
    )
    try:
        await environments.by_environment_id("00000000-0000-0000-0000-000000000000").get(
            request_configuration=item_config
        )
    except APIError as error:
        print(f"The API returned {error.response_status_code}. Check the ID and your permissions.")


if __name__ == "__main__":
    import asyncio

    asyncio.run(main())
