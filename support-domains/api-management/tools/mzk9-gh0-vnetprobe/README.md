# MZK9-GH0-VnetProbe

Version **0.1.0**, **candidate**, offline and mocked-reader acceptance only.
No live Azure comparison or customer rollout has been validated.

A read-only, customer-runnable PowerShell utility for the APIM network-isolation
conditions in the second MZK9-GH0 customer notification. It never decides that a
resource was compromised, historically exposed, or universally safe.

## What the tool establishes

The approved second notification requires all three conditions to have held
**before Microsoft closed the access path on 19 November 2026**:

1. Internal or external VNet injection.
2. Inbound 443 blocked, restricted to trusted IPs, or filtered by Layer 7
   admission of gateway hostnames only.
3. Inbound 3443 restricted to the `ApiManagement` service tag or limited trusted
   IPs.

Current configuration cannot verify that history. The utility reports:

- Current SKU family separately from platform version. Classic/v1 tier names
  are not the same thing as the `stv1` platform: Classic can run on `stv2`.
- Every returned region, its service-level VNet mode, regional subnet reference,
  public/private VIP observations and available NSG/route configuration.
- Recorded default management URL and Management-type custom hostnames,
  separately from Proxy/gateway hostnames. Missing names are not guessed.
- Ordered subnet NSG source-boundary checks for TCP 443 and 3443, using the
  existing checker's matcher. Customer-declared trusted IP ranges are required
  for the trusted-IP alternative; private addresses are not automatically trusted.
- Application Gateway listener/rule/path-map/backend-settings joins. Configured
  management-host forwarding and backend 3443 are identified separately from
  ordinary gateway traffic on 443.
- Optional reported client-IP associations with current NIC, public-IP,
  load-balancer and Application Gateway metadata. Gateway-subnet membership
  is only a candidate association, not ownership.
- Independent, default-unverified Service Health listing and permanently
  unknown historical-exposure/compromise outcomes.

Basic, Standard, Developer and Premium are the Classic families in the current
notice. Consumption and v2 tiers are excluded by the updated notice, not by the
earlier notification. The tool evaluates their **observed current SKU**, not a
historical SKU: a current exclusion never overrides an advisory listing or
proves which tier was used during the incident.

For Classic `virtualNetworkType=None`, the captured VNet clause is `NotMet`.
This is not a claim that an unauthorized request occurred. A Classic internal
VNet label, public platform VIP, or `publicNetworkAccess` value cannot decide
the advisory disposition.

## Why separate from vnet-check?

The [existing checker](../vnet-check/README.md) tests operational injection
requirements. Allowing required control-plane traffic is not the same question
as limiting all other sources. Its collector and NSG matcher are reused here;
no new credential transport or mutation executor was introduced.

The added value is repeatable subscription discovery, incident-specific
component checks, proxy binding evidence and conservative output boundaries.
Acceptance requires counterexamples for broad/overridden rules, mixed regions,
management forwarding, missing permissions, incomplete paging, drift and
redaction. Offline success is not proof of live diagnostic value.

## Run

Use PowerShell 7.4+, an installed Azure CLI and an already authenticated
AzureCloud account. For live reads, configure exactly one authorized tenant,
subscription and expected CLI principal in ignored `config/local.azureiq.json`,
following [the existing reader setup](../vnet-check/README.md#requirements).
Reader permissions are sufficient for network configuration; native APIM
network-status read has its own permission and may be unavailable.

The tool never logs in, switches accounts/subscriptions, grants permissions,
installs extensions, reads policies/secret APIs, rotates credentials, changes
networks, resolves endpoint DNS or sends endpoint traffic.

From the AzureIQ root:

```powershell
pwsh -NoProfile -File .\support-domains\api-management\tools\mzk9-gh0-vnetprobe\MZK9-GH0-VnetProbe.ps1 -Describe
pwsh -NoProfile -File .\support-domains\api-management\tools\mzk9-gh0-vnetprobe\MZK9-GH0-VnetProbe.ps1 -Preflight

# Only after authorizing this subscription's read-only inventory.
pwsh -NoProfile -File .\support-domains\api-management\tools\mzk9-gh0-vnetprobe\MZK9-GH0-VnetProbe.ps1 -Discover

# Or use exact APIM IDs in that same authorized subscription.
pwsh -NoProfile -File .\support-domains\api-management\tools\mzk9-gh0-vnetprobe\MZK9-GH0-VnetProbe.ps1 `
    -ResourceId '<full APIM ARM ID>'

# Synthetic or privately retained inputs: no Azure calls.
pwsh -NoProfile -File .\support-domains\api-management\tools\mzk9-gh0-vnetprobe\MZK9-GH0-VnetProbe.ps1 `
    -SnapshotPath '<snapshot.json>' -SupplementPath '<optional projected evidence.json>'
```

Subscription discovery uses paged, scope-validated ARM collection GETs, not
tenant-wide discovery or guessed Resource Graph queries. Every resource read
rechecks the unchanged private profile and selected CLI account. Cross-scope
targets/references are rejected, never followed. Pages with access failures,
invalid continuations or duplicate items are explicitly incomplete.

Limits: 60 seconds per CLI process, 20 pages/1000 items per collection, 100 APIM
assessments, 10 locations per APIM and 100 Application Gateway rechecks. Reports
disclose incomplete discovery/assessment and unavailable rechecks; limits do not
turn into negative findings. Only Classic injected services trigger the extra
network inventory.

## Supplemental evidence

Keep operational inputs in ignored private storage, not Git or chat. Use only
synthetic fixtures in source control. The [acceptance fixtures](tests/Test-Mzk9.Tests.ps1)
show the offline snapshot shape: a subscription envelope containing `inventory`,
`services` (each with `resourceId` and a VNet-check-shaped `snapshot`), `network`
inventories and optional closing configuration reads.

An optional supplement has this shape; replace placeholders privately:

```json
{
  "schemaVersion": 1,
  "services": [{
    "resourceId": "<exact APIM ARM ID>",
    "trustedIpRanges": ["<explicitly trusted limited IP or CIDR>"],
    "advisoryListing": {
      "trackingId": "MZK9-GH0",
      "source": "CustomerServiceHealthImpactedResources",
      "status": "Listed",
      "observedAt": "<UTC or offset-qualified timestamp>",
      "completeScopedView": false
    },
    "sourceObservations": [{
      "source": "ApiManagementGatewayLogs",
      "observedAt": "<UTC or offset-qualified timestamp>",
      "clientIp": "<reported IP only>"
    }]
  }]
}
```

`NotListed` requires a boolean `completeScopedView=true` and an exact
operator-recorded advisory check. The output identifies this as supplied
attestation, **not independently retrieved by the tool**. No negative listing
is inferred from permissions, absent rows or notification delivery.

Source observations accept `ApiManagementGatewayLogs`,
`ApplicationGatewayAccessLogs` or customer-approved `ApprovedProjectedProxyLogs`.
Use existing, authorized logs and project only the reported IP and UTC time.
APIM gateway logging uses `CallerIpAddress`; normalize that into `clientIp`.
Do not supply request/response bodies, headers, credentials or raw log records.
This version does not query/enable logging or discover logging workspaces.
APIM gateway records are not direct-management audit evidence. A forwarded or
reported IP can be spoofed or translated; a current address match cannot
establish historical ownership, trusted-source status or compromise.

## Output and accuracy

Open the reusable [HTML viewer](report.html) (`ReportViewer`) in a browser.
Select `operator-report.json` at the command's `OperatorReport` path for APIM
names, hostnames and endpoint URLs, regional IPs, VNet/subnet, and all captured
NSG rules. The hostname table puts management endpoints first.
Select `report.json` at the `Report` path for the redacted check summaries.
Each APIM's configuration summary separates the subnet NSG checks from
management reachability. An inbound allow on an internal VNet does not by
itself publish APIM. Review customer proxies, firewalls, and other edge paths
for forwarding to the management endpoints on TCP 443 or 3443. An empty scoped
Application Gateway inventory does not rule out other paths.

Under each APIM, open **Virtual network and subnet** and **All NSG rules**
to see inbound and outbound rules, ordered by direction and priority. Source
and destination ports and the TCP 443/3443 verdicts appear next to each rule
name. Expand an inbound verdict for its explanation, or scroll right for
the remaining columns. Outbound rules are listed for
reference only. Redacted reports show port summaries instead of rule rows. **Review**
means the check could not decide; **N/A** identifies rules outside the check
or superseded by an earlier deny. Older reports still open, but only display
per-rule decisions and IP roles where the data was recorded. Application Gateway
listener details are shown only for candidates matched to supplied traffic records.
An IP or subnet match is a lead, not proof of traffic ownership.

The viewer has collapsible Microsoft guidance and copyable PowerShell commands.
The standalone file never runs the probe. It reads the selected JSON locally
without uploads, external assets, or telemetry. No new HTML is generated per run.
Search by port, region, rule, or hostname and use **Previous** and **Next**
(or **Shift+Enter** and **Enter**) to navigate the results.

### Optional Python launcher (no VS Code required)

With Python 3.10+ and `pwsh` 7.4+ on `PATH`, start the launcher from any terminal
in the AzureIQ root. No Python packages are needed:

```powershell
python .\support-domains\api-management\tools\mzk9-gh0-vnetprobe\serve_report.py
```

Open the full private URL printed in your terminal. The browser then offers
**Run read-only probe** to check reader context, assess one exact APIM ARM ID,
or explicitly discover APIMs in the configured subscription. Successful runs
load the private report in the browser. The probe still enforces the existing
Azure CLI identity and exact private scope. The launcher binds to `127.0.0.1`,
accepts one run at a time, and times out preflight after 30 seconds or a probe
after five minutes. It does not expose a shell or serve saved reports by URL.
Keep the launch URL private, reopen it to re-enable running after a reload,
and press Ctrl+C in the terminal when done. Do not expose it through a proxy
or port forward.

### Optional Named Values metadata

Select **Include Named Values metadata** in the viewer or pass
`-IncludeNamedValues` with `-ResourceId` or `-Discover`. It lists APIM
service-level [Named Values](https://learn.microsoft.com/en-us/azure/api-management/api-management-howto-properties#value-types)
only for services in the probe scope. Names and types are in the private
operator report, never the redacted report. For a Key Vault reference, the
viewer shows [APIM's last reported access time and sync status](https://learn.microsoft.com/en-us/rest/api/apimanagement/named-value/list-by-service?view=rest-apimanagement-2024-05-01#keyvaultlastaccessstatuscontractproperties)
when available. That is not a rotation date or proof of a successful refresh.
Plain and Secret values do not have Key Vault timestamps. Incomplete reads are
marked as such. The collector projects metadata only; it never calls
`listSecrets`, reads the vault, runs refresh, or stores values or vault references.

The sanitized `report.json` and a schema-conforming execution record are in
ignored `.azureiq/runs/RUN-.../`.
The projected operator report is in Git-ignored
`.azureiq/private-reports/api-management/mzk9-gh0-vnetprobe/RUN-.../`.
Private reports contain reviewed endpoint/network identifiers and addresses,
not raw ARM responses, policies, credentials or authentication actor identifiers.
They inherit filesystem permissions and are not encrypted; do not publish,
force-add, attach or copy them into chat. Ignore rules do not prevent backups.

`Met`/`NotMet`/`Unknown`/`NotApplicable` belong to the named **component and scope**:
an NSG new-flow boundary or one configured proxy binding. `NotMet` on a proxy
binding is not proof the listener was selected, reachable or historically used.
Listener precedence, WAF decisions, DNS aliases, host rewrites, Layer 4,
Front Door, NVAs/NAT, other subscriptions and transit paths are not exhaustively
verified. Clean component checks therefore do not produce an end-to-end
`Met` or safe-resource result.

APIM and Application Gateway configuration rechecks detect observed drift.
Sequential reads are not atomic; subnet/NSG drift and changes outside the
observation interval remain unverified. Original UTC intervals are retained.
Unavailable per-NSG times are labeled as reported snapshot time, not fabricated
read times. A snapshot more than 30 minutes old cannot support a current
complete-criterion disposition.

| Exit | Meaning |
| --- | --- |
| 0 | Describe or context-ready preflight only; no health/incident verdict |
| 1 | Aborted; fixed safe error category, no success disposition |
| 2 | Completed with scoped configuration findings, not proven exposure |
| 3 | Completed without such findings; isolation/history still unverified |

The report's **Official Microsoft guidance and updates** section links to
[Service Health security-advisory instructions](https://learn.microsoft.com/azure/service-health/impacted-resources-security)
and the approved public
[credential rotation guide](https://techcommunity.microsoft.com/blog/integrationsonazureblog/rotating-credentials-in-azure-api-management/4575478).
It also links to [APIM release notes](https://github.com/Azure/API-Management/releases)
and the [Azure Integration Services Blog](https://techcommunity.microsoft.com/category/azure/blog/integrationsonazureblog)
as public product news, not incident bulletins.
The current incident bulletin and Impacted Resources must be checked in the
customer's advisory. The internal talking-points URL, Teams discussions and
Product Group investigation criteria are not distributed in the package.
Credential review/rotation and raw policy export are separate activities.

## Validation

```powershell
pwsh -NoProfile -File .\support-domains\api-management\tools\mzk9-gh0-vnetprobe\tests\Test-Mzk9.Tests.ps1
pwsh -NoProfile -File .\support-domains\api-management\tools\mzk9-gh0-vnetprobe\tests\Test-Mzk9.Collector.Tests.ps1
```

Both use synthetic data or intercepted reader calls: **zero live Azure calls**.
Run the existing VNet evaluator/collector fixtures after changing shared helpers.
Before customer rollout, independently compare authorized known-good and
known-faulty configurations, expected missing-permission cases and proxy paths.
No live trial is implied by this candidate's offline acceptance.
