-- Replace <APP_SP_APPLICATION_ID> with the application ID (GUID) of the Databricks service
-- principal of the app "agent-account-brief-app" (app > Authorization, or
-- `databricks service-principals list`).
GRANT USE CATALOG ON CATALOG bronze_mdsales_dev TO `<APP_SP_APPLICATION_ID>`;
GRANT USE SCHEMA  ON SCHEMA  bronze_mdsales_dev.salescoach TO `<APP_SP_APPLICATION_ID>`;
GRANT SELECT ON TABLE bronze_mdsales_dev.salescoach.account_brief_test_view TO `<APP_SP_APPLICATION_ID>`;
-- The view runs with its owner's rights on the underlying table
-- (retail_ingest_v2_dev.bronze_salesforce.account), so the app principal does not need SELECT
-- on that table. The Training Guide is read from agent_server/training_guide.md, so no guide
-- table grant is needed.
