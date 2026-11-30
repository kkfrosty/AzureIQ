# MZK9-GH0 source and evidence contract

Reviewed 2026-11-26. Source review does not establish any customer's impact.

The incident-specific matrix is a concise paraphrase of the **customer-approved
boxed second-notification clarification**, verified in the source modified
2026-11-25T18:08:02Z. It specifies all three isolation conditions before
19 November 2026, updates Consumption/v2 exclusions and separates potentially
impacted resource listing from configuration.

Customers must verify the current MZK9-GH0 notification in their own Service
Health. Its Impacted Resources view is authoritative for listing, not proof of
actual access. This package does not publish internal source links or internal
TSG signatures, queries, patch/rotation telemetry or case data. It is not an
alternative incident bulletin.

| Customer-accessible source | Used for | Boundary |
| --- | --- | --- |
| [Service Health impacted resources](https://learn.microsoft.com/azure/service-health/impacted-resources-security) | Open the customer's security advisory and inspect the exact resource listing | Listing remains unverified unless an operator records the authorized check |
| [Credential rotation guide](https://techcommunity.microsoft.com/blog/integrationsonazureblog/rotating-credentials-in-azure-api-management/4575478) | Customer rotation navigation | No secret inventory, reads or rotation are performed here |
| [Classic VNet configuration](https://learn.microsoft.com/azure/api-management/virtual-network-reference) | NSG purpose and classic management TCP 3443 | Operational dependency permits are not isolation proofs |
| [Internal VNet deployment](https://learn.microsoft.com/azure/api-management/api-management-using-with-internal-vnet) | Internal endpoints, configured hostnames and public/private VIP observations | Internal mode/public VIP alone cannot determine exposure |
| [APIM with Application Gateway](https://learn.microsoft.com/azure/api-management/api-management-howto-integrate-internal-vnet-appgateway) | Listener/backend/host relationships, including intentionally published management endpoints | Presence of an Application Gateway does not establish gateway-only admission |
| [Listener configuration](https://learn.microsoft.com/azure/application-gateway/configuration-listeners) | Exact-host versus wildcard/basic listener evidence | Precedence/real selection is not fully evaluated |
| [Backend settings](https://learn.microsoft.com/azure/application-gateway/configuration-http-settings) | Backend port, host override/passthrough and HTTP versus TCP/TLS configuration | Rewrites, aliases and Layer 4 remain unknown |
| [NSGs](https://learn.microsoft.com/azure/virtual-network/network-security-groups-overview) | Ordered rules, defaults and stateful/new-flow scope | Existing flows and end-to-end routing are not established |
| [APIM service GET](https://learn.microsoft.com/rest/api/apimanagement/api-management-service/get?view=rest-apimanagement-2024-05-01) | SKU/platform, regional deployment, endpoint and public-network properties | Absent properties are unavailable evidence, not isolation |
| [Gateway log schema](https://learn.microsoft.com/azure/azure-monitor/reference/tables/apimanagementgatewaylogs) | Optional projected `CallerIpAddress` evidence | Gateway logs and client-IP matches are not management-plane access or identity proof |

The original Product Group TSG and indexed engineering discussions were reviewed
as internal context. The original specific Teams FAQ and a credible matching
Known Issues list entry were not retrieved as discrete sources. No additional
qualification rule was inferred from those gaps. Only the verified approved
customer clarification and documented configuration semantics drive this
candidate.

The [criteria file](criteria.json) versions the incident interpretation. The
entrypoint fingerprints its own code plus the reused collector/matcher and
checks package drift before publishing. Revalidate on advisory, schema, tier,
platform, collector or evaluator changes. A digest is provenance, not code
signing or a correctness certificate.
