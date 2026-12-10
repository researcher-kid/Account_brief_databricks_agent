-- Enriched account view for the Account Brief agent.
-- Replaces bronze_mdsales_dev.salescoach.account_brief_test_view (same name, so ACCOUNT_VIEW and the
-- existing grants keep working; no agent code change needed).
--
-- Contract with agent_server/data_access.py:
--   * search_accounts() needs: Id, Name, Type, Industry, BillingCity, BillingState, BillingCountry, LastModifiedDate
--   * get_account() runs SELECT * ... WHERE Id = :id LIMIT 1, so the view MUST stay ONE ROW PER ACCOUNT.
--     One-to-many data (team, contacts, opportunities, contracts, service locations, cases) is therefore
--     rolled up into counts/sums plus a JSON string of the top N rows.
--   * Null/empty columns are dropped before the model sees the row, so sparse columns cost nothing.
--
-- Run as a user who can CREATE VIEW in bronze_mdsales_dev.salescoach and SELECT on every source table
-- below (the view runs with its owner's rights; the app principal needs SELECT on the view only).
-- Source tables are in retail_ingest_v2_dev.bronze_salesforce (see salesforceMetaFrom_... .xlsx).
--
-- NOT in this catalog (cannot be fixed by the view): Task/Event (activity history, next meeting),
-- external news, and Nuclear PPA archetype / sustainability commitments. See notes at the bottom.

CREATE OR REPLACE VIEW bronze_mdsales_dev.salescoach.account_brief_test_view AS
WITH
-- ---- Account team: who owns / supports the account -------------------------------------------------
team AS (
  SELECT tm.AccountId,
         to_json(slice(collect_list(named_struct(
           'name', u.Name, 'role', tm.TeamMemberRole, 'title', u.Title,
           'region', tm.Region__c, 'sales_group', tm.Sales_Group__c,
           'primary_power', tm.Primary_Power__c, 'primary_gas', tm.Primary_Gas__c,
           'relationship_manager', tm.Relationship_Manager__c)), 1, 10)) AS Account_Team_JSON
  FROM retail_ingest_v2_dev.bronze_salesforce.accountteammember tm
  LEFT JOIN retail_ingest_v2_dev.bronze_salesforce.user u ON u.Id = tm.UserId
  WHERE coalesce(tm.IsDeleted, false) = false
  GROUP BY tm.AccountId
),
-- ---- Key contacts (direct contacts + role from AccountContactRelation) ------------------------------
contacts_ranked AS (
  SELECT c.AccountId, c.Name, c.Title, c.Department, c.Email, c.Phone, c.LastActivityDate,
         r.Roles, r.Primary__c AS IsPrimary,
         row_number() OVER (PARTITION BY c.AccountId
                            ORDER BY coalesce(r.Primary__c, false) DESC, c.LastModifiedDate DESC) AS rn
  FROM retail_ingest_v2_dev.bronze_salesforce.contact c
  LEFT JOIN retail_ingest_v2_dev.bronze_salesforce.accountcontactrelation r
         ON r.ContactId = c.Id AND r.AccountId = c.AccountId AND coalesce(r.IsDeleted, false) = false
  WHERE coalesce(c.IsDeleted, false) = false
),
contacts AS (
  SELECT AccountId,
         count(*) AS Contact_Count,
         to_json(collect_list(named_struct(
           'name', Name, 'title', Title, 'department', Department, 'email', Email,
           'phone', Phone, 'roles', Roles, 'primary', IsPrimary,
           'last_activity', LastActivityDate)) FILTER (WHERE rn <= 10)) AS Key_Contacts_JSON
  FROM contacts_ranked
  GROUP BY AccountId
),
-- ---- Opportunities: pipeline, anchoring opportunity, other BDMs -------------------------------------
opp AS (
  SELECT o.*,
         row_number() OVER (PARTITION BY o.AccountId
                            ORDER BY coalesce(o.IsClosed, false) ASC, o.Amount DESC NULLS LAST,
                                     o.LastModifiedDate DESC) AS rn_anchor,
         row_number() OVER (PARTITION BY o.AccountId ORDER BY o.LastModifiedDate DESC) AS rn_recent
  FROM retail_ingest_v2_dev.bronze_salesforce.opportunity o
  WHERE coalesce(o.IsDeleted, false) = false
),
opps AS (
  SELECT AccountId,
         count(*)                                              AS Opportunity_Count,
         count_if(coalesce(IsClosed, false) = false)           AS Open_Opportunity_Count,
         count_if(coalesce(IsWon, false))                      AS Won_Opportunity_Count,
         sum(CASE WHEN coalesce(IsClosed, false) = false THEN Amount END) AS Open_Pipeline_Amount,
         max(LastActivityDate)                                 AS Last_Opportunity_Activity_Date,
         array_join(array_distinct(filter(collect_list(coalesce(Owner_Name__c, DealBDM__c)), x -> x IS NOT NULL)), '; ')
                                                               AS Opportunity_BDMs,
         array_join(array_distinct(filter(collect_list(X2nd_BDM_Name__c), x -> x IS NOT NULL)), '; ')
                                                               AS Opportunity_2nd_BDMs,
         to_json(collect_list(named_struct(
           'name', Name, 'stage', StageName, 'type', Opportunity_Type__c, 'commodity', Commodity__c,
           'product', coalesce(ProductName__c, Product__c), 'amount', Amount,
           'annual_volume_mwh', coalesce(Annualized_Usage__c, BDM_Est_Annual_Volume__c),
           'term', coalesce(Projected_Term__c, Term__c), 'close_date', CloseDate,
           'is_closed', IsClosed, 'is_won', IsWon, 'next_step', NextStep,
           'competitors', Competitors__c, 'reason', Reason__c, 'green_energy', Green_Energy__c,
           'bdm', coalesce(Owner_Name__c, DealBDM__c), 'second_bdm', X2nd_BDM_Name__c,
           'last_activity', LastActivityDate, 'last_modified', LastModifiedDate))
           FILTER (WHERE rn_recent <= 10))                     AS Recent_Opportunities_JSON,
         to_json(first(named_struct(
           'name', Name, 'stage', StageName, 'commodity', Commodity__c, 'amount', Amount,
           'term', coalesce(Projected_Term__c, Term__c), 'close_date', CloseDate,
           'next_step', NextStep, 'bdm', coalesce(Owner_Name__c, DealBDM__c),
           'description', Description)) FILTER (WHERE rn_anchor = 1)) AS Anchoring_Opportunity_JSON
  FROM opp
  GROUP BY AccountId
),
-- ---- Service locations: load, geography, ISO/utility (market presence) -----------------------------
sl AS (
  SELECT s.Account__c AS AccountId,
         count(*)                                                    AS Service_Location_Count,
         sum(try_cast(s.Annual_Usage__c AS DOUBLE))                  AS SL_Annual_Usage_Sum,
         sum(try_cast(s.Peak_Demand__c AS DOUBLE))                   AS SL_Peak_Demand_Sum,
         array_join(array_distinct(filter(collect_list(s.State_SLA__c), x -> x IS NOT NULL)), ', ')
                                                                     AS SL_States,
         array_join(array_distinct(filter(collect_list(ut.ISO__c), x -> x IS NOT NULL)), ', ')
                                                                     AS SL_ISOs,
         array_join(array_distinct(filter(collect_list(ut.Utility_Name__c), x -> x IS NOT NULL)), '; ')
                                                                     AS SL_Utilities,
         max(s.Genesis_Power_Flow_End__c)                            AS SL_Latest_Power_Flow_End
  FROM retail_ingest_v2_dev.bronze_salesforce.service_location__c s
  LEFT JOIN retail_ingest_v2_dev.bronze_salesforce.utility__c ut ON ut.Id = s.Utility__c
  WHERE coalesce(s.IsDeleted, false) = false
  GROUP BY s.Account__c
),
-- ---- Contracts: existing relationship / renewal timing ----------------------------------------------
ctr AS (
  SELECT c.AccountId,
         count(*)                                          AS Contract_Count,
         count_if(c.StatusCode = 'Activated')              AS Active_Contract_Count,
         max(c.EndDate)                                    AS Latest_Contract_End_Date,
         array_join(array_distinct(filter(collect_list(c.Commodity__c), x -> x IS NOT NULL)), ', ')
                                                           AS Contract_Commodities,
         to_json(slice(array_sort(collect_list(named_struct(
           'end_date', c.EndDate, 'status', c.Status, 'commodity', c.Commodity__c, 'product', c.Product__c,
           'iso', c.ISO__c, 'legal_entity', c.Legal_Entity__c, 'start', c.StartDate,
           'evergreen', c.Evergreen__c)), (a, b) -> CASE WHEN a.end_date > b.end_date THEN -1 WHEN a.end_date < b.end_date THEN 1 ELSE 0 END), 1, 5))
                                                           AS Contracts_JSON
  FROM retail_ingest_v2_dev.bronze_salesforce.contract c
  WHERE coalesce(c.IsDeleted, false) = false
  GROUP BY c.AccountId
),
-- ---- Cases: technical-sales / support signals -------------------------------------------------------
cs AS (
  SELECT k.AccountId,
         count(*)                                           AS Case_Count,
         count_if(coalesce(k.IsClosed, false) = false)      AS Open_Case_Count,
         max(k.CreatedDate)                                 AS Latest_Case_Date,
         to_json(slice(array_sort(collect_list(named_struct(
           'created_at', k.CreatedDate, 'type', k.Type, 'subject', k.Subject, 'status', k.Status,
           'category', k.Case_Category__c)), (a, b) -> CASE WHEN a.created_at > b.created_at THEN -1 WHEN a.created_at < b.created_at THEN 1 ELSE 0 END), 1, 5))
                                                            AS Recent_Cases_JSON
  FROM retail_ingest_v2_dev.bronze_salesforce.`case` k
  WHERE coalesce(k.IsDeleted, false) = false
  GROUP BY k.AccountId
)
SELECT
  -- ===== Required by search_accounts() (do not rename) =====
  a.Id                      AS Id,
  a.Name                    AS Name,
  a.Type                    AS Type,
  a.Industry                AS Industry,
  a.BillingCity             AS BillingCity,
  a.BillingState            AS BillingState,
  a.BillingCountry          AS BillingCountry,
  a.LastModifiedDate        AS LastModifiedDate,

  -- ===== Identity / corporate structure =====
  a.Account_Business_Name__c            AS Company_Name,
  a.Parent_Company_Business_Name__c     AS Parent_Company,
  a.Domestic_Ultimate_Business_Name__c  AS Domestic_Parent,
  a.Global_Ultimate_Business_Name__c    AS Global_Parent,
  a.Contract_Legal_Name__c              AS Contract_Legal_Name,
  a.DBA_Name__c                         AS DBA_Name,
  a.TradeStyle__c                       AS TradeStyle,
  a.DUNS_Number__c                      AS DUNS_Number,
  a.ParentId                            AS ParentId,
  a.Hierarchy_Level__c                  AS Hierarchy_Level,
  a.RecordTypeName__c                   AS Record_Type,
  a.National_Account__c                 AS National_Account,
  a.isGovAgg__c                         AS Is_Gov_Agg,
  a.Website                             AS Website,
  a.TickerSymbol                        AS Ticker_Symbol,
  a.Ownership                           AS Ownership,
  a.Description                         AS Description,

  -- ===== Status / relationship =====
  a.Account_Status__c                   AS Account_Status,
  a.Status__c                           AS Status,
  a.Sales_Status__c                     AS Sales_Status,
  a.Customer_Disposition__c             AS Customer_Disposition,
  a.Operating_Status_Description__c     AS Operating_Status,
  a.Relationship_Quality__c             AS Relationship_Quality,
  a.Service_Level__c                    AS Service_Level,
  a.Genesis_Customer__c                 AS Genesis_Customer,
  a.Primary_Channel_Partner__c          AS Primary_Channel_Partner,
  a.Channel_Partner_Type__c             AS Channel_Partner_Type,
  a.Program__c                          AS Program,
  a.Commodity__c                        AS Commodity,
  a.LastActivityDate                    AS Last_Activity_Date,

  -- ===== Segment / industry / size =====
  a.Sales_Segment__c                    AS Sales_Segment,
  a.Account_Type__c                     AS Account_Type_Detail,
  a.Tier__c                             AS Tier,
  a.Naics_Code__c                       AS NAICS_Code,
  a.Naics_Desc__c                       AS NAICS_Description,
  a.Sic                                 AS SIC_Code,
  a.SicDesc                             AS SIC_Description,
  a.NumberOfEmployees                   AS Employees,
  a.AnnualRevenue                       AS Annual_Revenue,
  a.Year_Started__c                     AS Year_Started,
  a.Years_in_Business__c                AS Years_in_Business,
  a.Business_Focus__c                   AS Business_Focus,
  a.Initiatives__c                      AS Initiatives,
  a.Key_Account_Plan_URL__c             AS Key_Account_Plan_URL,

  -- ===== Market / geography =====
  a.Region__c                           AS Region,
  a.Service_State__c                    AS Service_State,
  a.Contract_City__c                    AS Contract_City,
  a.Contract_State__c                   AS Contract_State,
  a.Contract_Country__c                 AS Contract_Country,

  -- ===== Load / usage (Nuclear PPA threshold: >100,000 MWh/yr or ~10 MW ATC) =====
  a.Annual_Usage_Power__c               AS Annual_Usage_Power,
  a.Annual_Usage_All_MWH__c             AS Annual_Usage_All_MWh,
  a.Total_Annual_Volume_MWH__c          AS Total_Annual_Volume_MWh,
  a.Annual_On_Peak_Usage__c             AS Annual_On_Peak_Usage,
  a.Annual_Off_Peak_Usage__c            AS Annual_Off_Peak_Usage,
  a.Peak_Demand__c                      AS Peak_Demand,
  a.Of_Service_Locations__c             AS Service_Locations_On_Account,
  a.yoy_growth_Annual_load__c           AS YoY_Annual_Load_Growth,

  -- ===== Credit / commercial readiness =====
  a.ICR__c                              AS ICR,
  a.last_updated_icr_c                  AS ICR_Last_Updated,
  a.Credit_Limit__c                     AS Credit_Limit,
  a.Credit_Used__c                      AS Credit_Used,
  a.Credit_Available__c                 AS Credit_Available,
  a.Approved_Exposure__c                AS Approved_Exposure,
  a.Decision__c                         AS Credit_Decision,
  a.Decision_Date__c                    AS Credit_Decision_Date,
  a.Decision_Reason__c                  AS Credit_Decision_Reason,
  a.Next_Credit_Review_Date__c          AS Next_Credit_Review_Date,
  a.Credit_Risk_Status__c               AS Credit_Risk_Status,
  a.RiskStatus__c                       AS Risk_Status,
  a.Past_Due_Status__c                  AS Past_Due_Status,
  a.Payment_Terms__c                    AS Payment_Terms,
  a.Payment_Method__c                   AS Payment_Method,
  a.Billing_Type__c                     AS Billing_Type,
  a.Hedging__c                          AS Hedging,
  a.Hedging_Percent__c                  AS Hedging_Percent,
  a.Hedging_End_Date__c                 AS Hedging_End_Date,

  -- ===== Engagement / health signals =====
  a.Engagement_score__c                 AS Engagement_Score,
  a.Engagement_Health_Indicator_Color__c AS Engagement_Health,
  a.Churn_score__c                      AS Churn_Score,
  a.Churn_Risk_Indicator_Color__c       AS Churn_Risk,
  a.Account_Alert_Status__c             AS Account_Alert_Status,
  a.qualtrics__Net_Promoter_Score__c    AS NPS,
  a.Customer_CSAT__c                    AS CSAT,
  a.Last_Survey_Date__c                 AS Last_Survey_Date,

  -- ===== Account owner (OwnerId -> User) =====
  uo.Name                               AS Account_Owner,
  uo.Title                              AS Account_Owner_Title,
  a.Reporting_Manager__c                AS Reporting_Manager,
  a.Designated_Owner__c                 AS Designated_Owner,

  -- ===== D&B Connect company profile (public/private, size, revenue, activities) =====
  dnb.DNBConnect__PrimName__c               AS DNB_Primary_Name,
  dnb.activities_Descr__c                   AS DNB_Business_Activities,
  dnb.controlOwnershipType_Descr__c         AS DNB_Ownership_Type,
  dnb.bizEntityType_Descr__c                AS DNB_Entity_Type,
  dnb.dunsCntrStat_opeRtngStatus_Descr__c   AS DNB_Operating_Status,
  dnb.DU_numOfEmpl_value__c                 AS DNB_Domestic_Ultimate_Employees,
  dnb.GU_numOfEmpl_value__c                 AS DNB_Global_Ultimate_Employees,
  dnb.Fins_yearlyRevenue_value__c           AS DNB_Revenue,
  dnb.Fins_yearlyRevenue_curr__c            AS DNB_Revenue_Currency,
  dnb.GU_Fins_yearlyRevenue_value__c        AS DNB_Global_Ultimate_Revenue,
  dnb.IndustCodes_Descr_NAICS_priority1__c  AS DNB_NAICS_Description,
  dnb.incorporatedDt__c                     AS DNB_Incorporated_Date,
  dnb.fiscal_year_end__c                    AS DNB_Fiscal_Year_End,

  -- ===== Related-object roll-ups (counts / sums / top-N JSON) =====
  team.Account_Team_JSON,
  contacts.Contact_Count,
  contacts.Key_Contacts_JSON,
  opps.Opportunity_Count,
  opps.Open_Opportunity_Count,
  opps.Won_Opportunity_Count,
  opps.Open_Pipeline_Amount,
  opps.Last_Opportunity_Activity_Date,
  opps.Opportunity_BDMs,
  opps.Opportunity_2nd_BDMs,
  opps.Anchoring_Opportunity_JSON,
  opps.Recent_Opportunities_JSON,
  sl.Service_Location_Count,
  sl.SL_Annual_Usage_Sum,
  sl.SL_Peak_Demand_Sum,
  sl.SL_States,
  sl.SL_ISOs,
  sl.SL_Utilities,
  sl.SL_Latest_Power_Flow_End,
  ctr.Contract_Count,
  ctr.Active_Contract_Count,
  ctr.Latest_Contract_End_Date,
  ctr.Contract_Commodities,
  ctr.Contracts_JSON,
  cs.Case_Count,
  cs.Open_Case_Count,
  cs.Latest_Case_Date,
  cs.Recent_Cases_JSON

FROM retail_ingest_v2_dev.bronze_salesforce.account a
LEFT JOIN retail_ingest_v2_dev.bronze_salesforce.user uo ON uo.Id = a.OwnerId
LEFT JOIN retail_ingest_v2_dev.bronze_salesforce.dnbconnect__d_b_connect_company_profile__c dnb
       ON dnb.Id = a.DNBConnect__D_B_Connect_Company_Profile__c
LEFT JOIN team     ON team.AccountId     = a.Id
LEFT JOIN contacts ON contacts.AccountId = a.Id
LEFT JOIN opps     ON opps.AccountId     = a.Id
LEFT JOIN sl       ON sl.AccountId       = a.Id
LEFT JOIN ctr      ON ctr.AccountId      = a.Id
LEFT JOIN cs       ON cs.AccountId       = a.Id
WHERE coalesce(a.IsDeleted, false) = false
  AND a.Account_Business_Name__c IS NOT NULL;   -- kept from the original view; drop to search all accounts

-- Notes
-- 1. Run time: the roll-ups scan opportunity (324 cols), contact, case, contract. If SELECT * ... WHERE Id
--    is slow (agent timeout ~30s+), materialise this as a table/MV refreshed nightly instead of a view,
--    or filter each CTE by Id via the agent. Test: SELECT * FROM <view> WHERE Id = '<an id>';
-- 2. If a column errors with UNRESOLVED_COLUMN, the source differs from the metadata export; delete that
--    line. vw_account / vw_opportunity (curated views in the same schema) may expose the same fields
--    under cleaner names; the export lists them too.
-- 3. Still unavailable after this view (no source in the catalog):
--      next meeting / recent activities (no Task or Event table), external news and signals,
--      sustainability commitment (only Green_Energy__c on opportunities), strategic archetype.
--    Handle these with a web-search tool, a new ingest of Task/Event, or by leaving them "Not available".
