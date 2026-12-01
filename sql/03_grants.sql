-- Replace <APP_SP_APPLICATION_ID> with the application ID (GUID) of the Databricks service
-- principal "app-650zia agent-account-brief-app" (app > Authorization, or
-- `databricks service-principals list`).
GRANT USE CATALOG ON CATALOG retail_ingest_stage TO `<APP_SP_APPLICATION_ID>`;
GRANT USE SCHEMA  ON SCHEMA  retail_ingest_stage.bronze_salesforce TO `<APP_SP_APPLICATION_ID>`;
GRANT SELECT ON TABLE retail_ingest_stage.bronze_salesforce.v_account_brief TO `<APP_SP_APPLICATION_ID>`;
GRANT SELECT ON TABLE retail_ingest_stage.bronze_salesforce.coach_corpus    TO `<APP_SP_APPLICATION_ID>`;
-- The view runs with its owner's rights on the underlying account table, so the app principal
-- does not need SELECT on retail_ingest_stage.bronze_salesforce.account.
