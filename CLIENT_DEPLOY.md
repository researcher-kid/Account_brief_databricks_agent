# Account Brief Agent - Client Deployment Guide

Nuclear PPA Account Brief agent (OpenAI Agents SDK, Databricks App). Reads Salesforce Account
data and the Sales Coach Training Guide from Unity Catalog through one SQL warehouse; the LLM
is an Azure OpenAI / AI Foundry deployment that lives in a **different resource group** from
Azure Databricks.

## 0. Pre-filled for this environment

| Item | Value |
|---|---|
| Databricks workspace | `https://adb-7405618529661339.19.azuredatabricks.net` |
| App name | `agent-account-brief-app` (already exists in the workspace, so bind it, see section 4) |
| MLflow experiment ID | `1882932502270286` |
| Foundry project | `modernsales` (`cze-v-i-mdsales-d-aif-02-app`) |
| `FOUNDRY_BASE_URL` | `https://cze-v-i-mdsales-d-aif-02-app.services.ai.azure.com/openai/v1/` |
| `FOUNDRY_MODEL` | `nvidia--nvidia-nemotron-35-super-vl-120b-a12b-nvfp4` (GlobalManagedCompute) |
| `FOUNDRY_API_MODE` | `chat_completions` (this model has no Responses API; set `responses` for Azure OpenAI GPT deployments) |
| Authentication | Entra ID service principal. **API key authentication is disabled** on this project. |

SQL warehouse `e2b88ac184419e17` (Serverless Starter Warehouse); data in `retail_ingest_stage.bronze_salesforce`
(source table `account`). Run the scripts in `sql/` in order (view, guide table, grants).

Still to fill in `databricks.yml` / `app.yaml`: `<TENANT_ID>`, `<SP_APP_CLIENT_ID>`,
`<SECRET_SCOPE>` (holds `azure-client-secret`). Assign the service principal "Cognitive Services OpenAI User"
(or "Azure AI User") on the Foundry resource `cze-v-i-mdsales-d-aif-02-app`.

## 1. Cross-resource-group model access

The agent calls the model's endpoint URL directly, so the resource group is irrelevant to the
code. What matters:

| Need | Action |
|---|---|
| Endpoint URL | Foundry/Azure OpenAI resource > Keys and Endpoint. Use `https://<resource>.openai.azure.com/openai/v1/` (or `.services.ai.azure.com/openai/v1/`) as `FOUNDRY_BASE_URL`. |
| Deployment name | Set `FOUNDRY_MODEL` to the **deployment** name. Set `FOUNDRY_API_MODE` to `responses` (Azure OpenAI GPT) or `chat_completions` (managed-compute models). |
| Credential (choose one) | **A. API key:** store in a secret scope (below). **B. Entra ID** (if key auth is disabled): create a service principal and assign it **Cognitive Services OpenAI User** on the model resource (assign at that resource's scope in the other RG; needs Owner/User Access Administrator there). Set `AZURE_TENANT_ID`, `AZURE_CLIENT_ID`, `AZURE_CLIENT_SECRET` (secret from a scope). |
| Network | The workspace is VNet-injected with No Public IP, but Databricks Apps run on Databricks-managed compute, so the app's outbound call to Foundry does not use that VNet. Databricks Apps egress must reach the endpoint. If the model resource has public access disabled or a firewall, allow the Databricks Apps egress path (serverless NCC / private endpoint, or approved public IPs) with the client's network team. A `403`/timeout from the app with a valid key usually means this. |

```bash
databricks secrets create-scope <SECRET_SCOPE> --profile <profile>
databricks secrets put-secret <SECRET_SCOPE> azure-client-secret --profile <profile>   # paste the service principal secret when prompted
```

## 2. Data prerequisites (Unity Catalog)

Create or point to equivalents of:
- `ACCOUNT_VIEW` - Salesforce account view with columns `Id, Name, Type, Industry, BillingCity,
  BillingState, BillingCountry, LastModifiedDate` (plus any other fields to show).
- `GUIDE_TABLE` - training guide table with columns `id, title, section, version, status,
  updated_at, content` (id ends in `-<number>` for ordering).

The app's Databricks service principal is `app-650zia agent-account-brief-app` (shown on the app's
Overview page under App resources). It is a Databricks-managed identity: use it **only** for the
Unity Catalog grants below (and the warehouse `CAN USE`, which the bundle's `sql-warehouse` resource
sets). Unity Catalog grants take its **application ID** (a GUID), not the display name. Find it with:
`databricks service-principals list --profile client` (look up `app-650zia...`), or on the app's
Authorization page.

It **cannot** call Foundry: Azure RBAC needs an Entra ID app registration, which is a separate
identity (`AZURE_CLIENT_ID` in section 3). Do not use the Databricks app principal for that.

Grant the app's service principal:
```sql
GRANT USE CATALOG ON CATALOG retail_ingest_stage TO `<app-sp-application-id>`;
GRANT USE SCHEMA  ON SCHEMA  retail_ingest_stage.bronze_salesforce TO `<app-sp-application-id>`;
GRANT SELECT ON retail_ingest_stage.bronze_salesforce.v_account_brief TO `<app-sp-application-id>`;
GRANT SELECT ON retail_ingest_stage.bronze_salesforce.coach_corpus   TO `<app-sp-application-id>`;
```

## 3. Fill placeholders

Edit `databricks.yml` (search for `<`); see section 0 for what is pre-filled. The Entra block is already
enabled (option B); the API-key option is removed because key auth is disabled. `app.yaml` mirrors this for UI-based deploys.

## 4. Deploy

```bash
databricks auth login --host https://adb-<id>.<n>.azuredatabricks.net --profile client
databricks bundle validate --profile client
databricks bundle deploy   --profile client
databricks bundle run client_acc_brief_agent --profile client
databricks apps logs agent-account-brief-app --profile client --follow
```
If "An app with the same name already exists", bind it:
`databricks bundle deployment bind client_acc_brief_agent <app-name> --auto-approve`.

## 5. Local test (optional)
Copy `.env.example` to `.env`, fill it, then `uv run start-app`. Run `uv run pytest` for unit tests.

## Notes
- `e2e-chatbot-app-next/` (chat UI) is bundled so the client VM does not need GitHub access.
  `node_modules` is excluded; the app installs and builds it at start (needs npm registry access).
  If the VM has no registry access, request an internal mirror.
- Python deps resolve from `uv.lock`; the VM needs access to PyPI or an internal mirror.
- No secrets are included in this package.
