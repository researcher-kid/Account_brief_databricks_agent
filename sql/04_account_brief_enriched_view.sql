-- Account Brief view, built ENTIRELY from gold_mdsales_dev (schemas: feature, model, ds_intermediate).
-- Replaces bronze_mdsales_dev.salescoach.account_brief_test_view (same name, so ACCOUNT_VIEW and the
-- existing grants keep working; no env/config change). Mapping: Nuclear_PPA_Account_Brief_Column_Mapping.xlsx
--
-- Contract with agent_server/data_access.py (do not rename):
--   * search_accounts() needs: Id, Name, Type, Industry, BillingCity, BillingState, BillingCountry,
--     LastModifiedDate, Account_Owner
--   * get_account() runs SELECT * ... WHERE Id = :id LIMIT 1 -> the view MUST stay ONE ROW PER ACCOUNT.
--     One-to-many data is rolled up into JSON strings.
--   * Null/empty columns are dropped before the model sees the row.
--
-- Key decisions
--   * Id = CustomerConstellationID (the key shared by every gold table). The Salesforce Account Id, if the
--     bridge column holds it, is exposed as CRM_Account_Id (issue I-02: verify).
--   * Account universe = feature.crosssellcustomer (customers with a Constellation record, I-03).
--   * Type and LastModifiedDate have no approved gold source -> NULL (I-04). The agent tolerates NULL.
--   * Contacts, account team, cases, Salesforce contracts: no gold source (I-07) -> not in this view.
--   * Run as a user who can CREATE VIEW in bronze_mdsales_dev.salescoach and SELECT on
--     gold_mdsales_dev.{feature,model,ds_intermediate}. The app principal needs SELECT on the view only.
--   * Nuclear PPA filter is a case-insensitive match; confirm exact spelling with SELECT DISTINCT (I-06).
--   * Catalog name is hardcoded; change gold_mdsales_dev for test/prod (I-13).

CREATE OR REPLACE VIEW bronze_mdsales_dev.salescoach.account_brief_test_view AS
WITH
-- ---- feature.crosssellcustomer: one row per customer (deduped, I-22) ----------------------------------
xs AS (
  SELECT * FROM (
    SELECT c.*,
           row_number() OVER (PARTITION BY c.CustomerConstellationID
                              ORDER BY c.CustomerName) AS rn
    FROM gold_mdsales_dev.feature.crosssellcustomer c
    WHERE c.CustomerConstellationID IS NOT NULL
  ) WHERE rn = 1
),
-- Signals folded into JSON; only entries that have summary text are kept (flag alone is not evidence, I-09)
xs_json AS (
  SELECT CustomerConstellationID,
    to_json(filter(array(
      named_struct('signal','Company acquisitions',        'summary',CompanyAcquisitionsSummary,        'source',CompanyAcquisitionsSource),
      named_struct('signal','Facility changes',            'summary',FacilityChangesSummary,            'source',FacilityChangesSource),
      named_struct('signal','Federal policy/regulatory',   'summary',FederalPolicyRegulatoryChangesSummary,'source',FederalPolicyRegulatoryChangesSource),
      named_struct('signal','State policy/regulatory',     'summary',StatePolicyRegulatoryChangesSummary,'source',StatePolicyRegulatoryChangesSource),
      named_struct('signal','Local policy/regulatory',     'summary',LocalPolicyRegulatoryChangesSummary,'source',LocalPolicyRegulatoryChangesSource),
      named_struct('signal','Energy price changes',        'summary',EnergyPriceChangesSummary,         'source',EnergyPriceChangesSource),
      named_struct('signal','Executive leadership changes','summary',ChangesInExecutiveLeadershipSummary,'source',ChangesInExecutiveLeadershipSource),
      named_struct('signal','Sustainability changes',      'summary',SustainabilityChangesSummary,      'source',SustainabilityChangesSource),
      named_struct('signal','Sustainability priorities',   'summary',ChangesInSustainabilityPriotiesSummary,'source',ChangesInSustainabilityPriotiesSource),
      named_struct('signal','Permit filings',              'summary',PermitsFilingChangesSummary,       'source',PermitsFilingChangesSource),
      named_struct('signal','Efficiency/carbon projects',  'summary',EfficiencyCarbonReductionProjectsSummary,'source',EfficiencyCarbonReductionProjectsSource)
    ), x -> x.summary IS NOT NULL AND trim(x.summary) <> '')) AS Trigger_Signals_JSON,
    to_json(filter(array(
      named_struct('topic','Recent news',      'summary',RecentNewsSummary,     'source',RecentNewsSource),
      named_struct('topic','Press releases',   'summary',PressReleasesSummary,  'source',PressReleasesSource),
      named_struct('topic','Partnerships',     'summary',PartnershipsSummary,   'source',PartnershipsSource),
      named_struct('topic','Announced hires',  'summary',AnnouncedHiresSummary, 'source',AnnouncedHiresSource),
      named_struct('topic','New power license','summary',NewPowerLicenseSummary,'source',NewPowerLicenseSource),
      named_struct('topic','Supply chain',     'summary',SupplyChainInfoSummary,'source',SupplyChainInfoSource),
      named_struct('topic','Overview',         'summary',SummaryOverviewSummary,'source',SummaryOverviewSource)
    ), x -> x.summary IS NOT NULL AND trim(x.summary) <> '')) AS Recent_News_JSON,
    to_json(filter(array(
      named_struct('risk','Regulatory violations',  'summary',RegulatoryViolationsSummary,'source',RegulatoryViolationsSource),
      named_struct('risk','Company divestitures',   'summary',CompanyDivestituresSummary, 'source',CompanyDivestituresSource),
      named_struct('risk','Environmental disasters','summary',EnvironmentalDisastersSummary,'source',EnvironmentalDisastersSource),
      named_struct('risk','Competitor goals',       'summary',CompetitorGoalsSummary,     'source',CompetitorGoalsSource),
      named_struct('risk','Emissions regulations',  'summary',EmissionsRegulationsSummary,'source',EmissionsRegulationsSource),
      named_struct('risk','Ownership changes',      'summary',OwnershipChanagesSummary,   'source',OwnershipChanagesSource)
    ), x -> x.summary IS NOT NULL AND trim(x.summary) <> '')) AS Account_Risks_JSON,
    to_json(filter(array(
      named_struct('item','Hourly matching commitment','summary',HourlyMatchingCommitmentsSummary,'source',HourlyMatchingCommitmentsSource),
      named_struct('item','CSO agenda',                'summary',CSOAgendaSummary,                'source',CSOAgendaSource)
    ), x -> x.summary IS NOT NULL AND trim(x.summary) <> '')) AS Sustainability_Commitments_JSON
  FROM xs
),
-- ---- model.crosssellreporting: Nuclear PPA score + archetype, ONE row per customer (I-05) --------------
ppa AS (
  SELECT * FROM (
    SELECT r.*,
           row_number() OVER (PARTITION BY r.CustomerConstellationId
                              ORDER BY r.GlobalScore DESC NULLS LAST) AS rn
    FROM gold_mdsales_dev.model.crosssellreporting r
    WHERE lower(r.OpportunityName) LIKE '%nuclear%ppa%'
  ) WHERE rn = 1
),
-- ---- model.crosssellheuristicsreporting: why the account scored as it did -----------------------------
heur AS (
  SELECT * FROM (
    SELECT h.*,
           row_number() OVER (PARTITION BY h.CustomerConstellationID
                              ORDER BY h.HeuristicScore DESC NULLS LAST) AS rn
    FROM gold_mdsales_dev.model.crosssellheuristicsreporting h
    WHERE lower(h.ApplicableCrossSellSolution) LIKE '%nuclear%ppa%'
  ) WHERE rn = 1
),
-- ---- model.crosssellwhynow: up to 4 prioritised reasons ------------------------------------------------
whynow AS (
  SELECT CustomerConstellationID,
         to_json(slice(array_sort(collect_list(named_struct(
           'ord', ReasoningOrder, 'category', ReasoningCategory, 'highlight', ReasoningHighlight,
           'description', ReasoningDescription, 'sources', ReasoningSources, 'source_links', ReasoningSourceLinks)),
           (a, b) -> CASE WHEN a.ord < b.ord THEN -1 WHEN a.ord > b.ord THEN 1 ELSE 0 END), 1, 4))
           AS Why_Now_JSON
  FROM gold_mdsales_dev.model.crosssellwhynow
  WHERE lower(OpportunityName) LIKE '%nuclear%ppa%'
  GROUP BY CustomerConstellationID
),
-- ---- model.crosssellinsights: supporting insights -------------------------------------------------------
ins AS (
  SELECT CustomerConstellationID,
         to_json(slice(array_sort(collect_list(named_struct(
           'ord', `order`, 'tag', tag, 'highlight', highlight, 'description', description,
           'insight', insight, 'sources', sources, 'titles', titles)),
           (a, b) -> CASE WHEN a.ord < b.ord THEN -1 WHEN a.ord > b.ord THEN 1 ELSE 0 END), 1, 6))
           AS Insights_JSON
  FROM gold_mdsales_dev.model.crosssellinsights
  WHERE lower(SolutionName) LIKE '%nuclear%ppa%'
  GROUP BY CustomerConstellationID
),
-- ---- feature.crosssellcustomerproduct: products already held --------------------------------------------
prod AS (
  SELECT CustomerConstellationID,
         array_join(array_distinct(filter(collect_list(Product), x -> x IS NOT NULL)), '; ') AS Products_Held
  FROM gold_mdsales_dev.feature.crosssellcustomerproduct
  GROUP BY CustomerConstellationID
),
-- ---- ds_intermediate.renewal_crosssell_prep: contract timing (earliest estimated end) -------------------
ren AS (
  SELECT * FROM (
    SELECT p.*,
           row_number() OVER (PARTITION BY p.OpportunityCustomerConstellationID
                              ORDER BY p.EstimatedContractEndDate ASC NULLS LAST) AS rn
    FROM gold_mdsales_dev.ds_intermediate.renewal_crosssell_prep p
  ) WHERE rn = 1
)
SELECT
  -- ===== Required by search_accounts() / agent (do not rename) =====
  xs.CustomerConstellationID                 AS Id,
  xs.CustomerName                            AS Name,
  CAST(NULL AS STRING)                       AS Type,                 -- no approved gold source
  xs.Industry                                AS Industry,
  xs.HeadquartersCity                        AS BillingCity,
  xs.HeadquartersStateOrProvinceCode         AS BillingState,
  xs.HeadquartersCountryCode                 AS BillingCountry,
  CAST(NULL AS STRING)                       AS LastModifiedDate,     -- no record-date column (I-04)
  xs.PrimaryBDM                              AS Account_Owner,

  -- ===== Header / account snapshot =====
  xs.CustomerCRMID                           AS CRM_Account_Id,       -- Salesforce bridge, UNVERIFIED (I-02)
  xs.SICCode                                 AS SIC_Code,
  xs.SICDescription                          AS SIC_Description,
  concat_ws(', ', xs.HeadquartersStreetAddress, xs.HeadquartersCity, xs.HeadquartersStateOrProvinceCode,
            xs.HeadquartersPostalCode, xs.HeadquartersCountryCode) AS Headquarters,
  xs.LeadSegment                             AS Lead_Segment,
  xs.BDMID                                   AS BDM_Id,
  xs.ChannelPartner                          AS Channel_Partner,

  -- ===== Nuclear PPA fit: market (arrays flattened, I-16) =====
  nullif(array_join(xs.ISO_s, ', '), '')       AS ISOs,
  xs.ISO                                     AS ISO_Primary,
  nullif(array_join(xs.State_s, ', '), '')     AS States,
  nullif(array_join(xs.LDC_s, ', '), '')       AS LDCs,
  nullif(array_join(xs.LDCName_s, '; '), '') AS LDC_Names,
  nullif(array_join(xs.Region_s, ', '), '')   AS Regions,
  xs.TotalNumberOfStates                     AS Total_Number_Of_States,

  -- ===== Nuclear PPA fit: load (compare with >100,000 MWh/yr; units unconfirmed, I-12) =====
  xs.PowerAnnualVolume                       AS Power_Annual_Volume,
  xs.TotalLocations                          AS Total_Locations,
  xs.NumberOfServiceLocations                AS Service_Locations,
  xs.NumberOfActiveServiceLocations          AS Active_Service_Locations,
  xs.NumberOfInactiveServiceLocations        AS Inactive_Service_Locations,
  xs.TotalServices                           AS Total_Services,
  xs.TotalSquareFootage                      AS Total_Square_Footage,
  xs.AverageFacilityAge                      AS Average_Facility_Age,

  -- ===== Nuclear PPA fit: sustainability (flags cast to INT, type drift I-15) =====
  CAST(xs.hasEmissionsFreeEnergyCommitment AS INT) AS Has_Emissions_Free_Commitment,
  CAST(xs.hasRenewableEnergyCommitment AS INT)     AS Has_Renewable_Commitment,
  CAST(xs.IsMemberOfTheRE100 AS INT)               AS Is_RE100_Member,
  xs.RE100TargetYear                         AS RE100_Target_Year,
  xs.RE100InterimTargets                     AS RE100_Interim_Targets,
  CAST(xs.IsSBTIGoalPresent AS INT)          AS Is_SBTi_Goal_Present,
  xs.NearTermStatus                          AS SBTi_Near_Term_Status,
  xs.NearTermTargetClassification            AS SBTi_Near_Term_Classification,
  xs.FullTargetLanguage                      AS Full_Target_Language,
  CAST(xs.IsCDPAListMember AS INT)           AS Is_CDP_A_List,
  CAST(xs.IsCDPSupplyChainMember AS INT)     AS Is_CDP_Supply_Chain,
  CAST(xs.IsScope1Reported AS INT)           AS Is_Scope1_Reported,
  CAST(xs.IsScope2Reported AS INT)           AS Is_Scope2_Reported,
  CAST(xs.IsScope3Reported AS INT)           AS Is_Scope3_Reported,
  CAST(xs.IsCarbonReported AS INT)           AS Is_Carbon_Reported,
  xs.DECGHGDisclosure                        AS GHG_Disclosure,
  xs.ThirdPartyEmissionReporting             AS Third_Party_Emission_Reporting,
  xs.ADR2024Progress                         AS ADR_2024_Progress,
  CAST(xs.HasCarbonFreeSignatoriesData AS INT) AS Has_Carbon_Free_Signatories_Data,
  nullif(xs_json.Sustainability_Commitments_JSON, '[]') AS Sustainability_Commitments_JSON,

  -- ===== Nuclear PPA fit: credit indicator (model-derived, NOT an ICR, I-08) =====
  xs.CreditScore                             AS Credit_Indicator_Score,
  xs.CreditWorthiness                        AS Credit_Worthiness_Flag,
  xs.CreditWorthinessSummary                 AS Credit_Worthiness_Summary,
  xs.CreditWorthinessSource                  AS Credit_Worthiness_Source,
  xs.FinanancialConstraintsReported          AS Financial_Constraints_Flag,
  xs.FinanancialConstraintsReportedSummary   AS Financial_Constraints_Summary,
  xs.FinanancialConstraintsReportedSource    AS Financial_Constraints_Source,

  -- ===== Why now / recent news / risks / products =====
  nullif(xs_json.Trigger_Signals_JSON, '[]') AS Trigger_Signals_JSON,
  nullif(xs_json.Recent_News_JSON, '[]') AS Recent_News_JSON,
  nullif(xs_json.Account_Risks_JSON, '[]') AS Account_Risks_JSON,
  prod.Products_Held,

  -- ===== Opportunity score / rating + archetype (System-Inferred; scores shift per refresh, I-11) =====
  ppa.Score                                  AS PPA_Score,
  ppa.GlobalScore                            AS PPA_Global_Score,
  ppa.RankingInfo                            AS PPA_Ranking_Info,
  ppa.TGM                                    AS PPA_TGM,
  ppa.NuclearPPATerm                         AS PPA_Term,
  ppa.NuclearPPATermTGM                      AS PPA_Term_TGM,
  ppa.Archetype                              AS PPA_Archetype,
  ppa.ArchetypeReasoning                     AS PPA_Archetype_Reasoning,
  ppa.SFOpportunityId                        AS PPA_SF_Opportunity_Id,
  ppa.TypeId                                 AS PPA_Type_Id,
  ppa.OpportunityName                        AS PPA_Opportunity_Name,
  ppa.Commodity                              AS PPA_Commodity,
  ppa.ReasoningSummary                       AS PPA_Reasoning_Summary,
  ppa.ReasoningHighlight                     AS PPA_Reasoning_Highlight,
  ppa.Owner                                  AS PPA_Owner,
  ppa.OwnerId                                AS PPA_Owner_Id,
  heur.HeuristicScore                        AS PPA_Heuristic_Score,
  heur.ApplicabilityPercentage               AS PPA_Applicability_Pct,
  CAST(heur.SolutionApplicabilityScores AS STRING)       AS PPA_Solution_Applicability_Scores,
  heur.EnrichmentCriteriaMetCount            AS PPA_Criteria_Met_Count,
  heur.EnrichmentCriteriaTotalCount          AS PPA_Criteria_Total_Count,
  CAST(heur.EnrichmentCriteriaMetDescriptions AS STRING) AS PPA_Criteria_Met_Descriptions,
  CAST(heur.EnhancementCriteria AS STRING)   AS PPA_Enhancement_Criteria,
  heur.HeuristicsSummary                     AS PPA_Heuristics_Summary,
  heur.Usage                                 AS PPA_Sizing_Usage,
  heur.UsageField                            AS PPA_Sizing_Usage_Field,
  heur.Rate                                  AS PPA_Sizing_Rate,
  heur.OpportunityValue                      AS PPA_Opportunity_Value,
  heur.RegulatedState                        AS PPA_Regulated_State,
  heur.PowerUsageComed                       AS PPA_Power_Usage_ComEd,
  heur.PowerUsageAmeren                      AS PPA_Power_Usage_Ameren,
  array_join(heur.CurrentSolutionsPurchased, '; ') AS PPA_Current_Solutions_Purchased,
  heur.ExistingPowerOffering                 AS PPA_Existing_Power_Offering,
  whynow.Why_Now_JSON                        AS PPA_Why_Now_JSON,
  ins.Insights_JSON                          AS PPA_Insights_JSON,

  -- ===== Contract timing (renewal prep) =====
  ren.EstimatedContractEndDate               AS Renewal_Estimated_Contract_End,
  ren.OpportunityBDM                         AS Renewal_Opportunity_BDM,
  ren.AnnualMWH                              AS Renewal_Annual_MWh,
  ren.ForecastedAnnualConsumption            AS Renewal_Forecasted_Consumption,
  ren.LikelyToRenewElectricity               AS Renewal_Likely_To_Renew_Electricity,
  ren.LeadTimeToRenewal                      AS Renewal_Lead_Time

FROM xs
LEFT JOIN xs_json ON xs_json.CustomerConstellationID = xs.CustomerConstellationID
LEFT JOIN ppa     ON ppa.CustomerConstellationId     = xs.CustomerConstellationID
LEFT JOIN heur    ON heur.CustomerConstellationID    = xs.CustomerConstellationID
LEFT JOIN whynow  ON whynow.CustomerConstellationID  = xs.CustomerConstellationID
LEFT JOIN ins     ON ins.CustomerConstellationID     = xs.CustomerConstellationID
LEFT JOIN prod    ON prod.CustomerConstellationID    = xs.CustomerConstellationID
LEFT JOIN ren     ON ren.OpportunityCustomerConstellationID = xs.CustomerConstellationID;

-- Notes
-- 1. Smoke test: SELECT Id, Name, PPA_Score, PPA_Archetype FROM bronze_mdsales_dev.salescoach.account_brief_test_view LIMIT 20;
--    One-row-per-account check: SELECT Id, COUNT(*) FROM <view> GROUP BY Id HAVING COUNT(*) > 1;
-- 2. UNRESOLVED_COLUMN on a line means the table differs from the metadata export (e.g. the join key spelling
--    in crosssellinsights / crosssellwhynow): fix or delete that line.
-- 3. Unavailable from gold (no approved source): contacts/stakeholders (I-07), account team, cases, record
--    dates for citations (I-04), next meeting/activity history. The agent should say "Not available".
-- 4. Searching by name now hits feature.crosssellcustomer only: accounts with no Constellation customer
--    record will not be found (I-03).
