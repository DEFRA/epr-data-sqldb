CREATE PROCEDURE [dbo].[sp_GetApprovedSubmissionsMycWithObligationsBySubmitter]
    @PeriodYear [varchar](4),
    @SubmitterId [varchar](max)
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @start_dt datetime = GETDATE();

    DECLARE @RequestedSubmitterId uniqueidentifier = TRY_CONVERT(uniqueidentifier, TRIM(@SubmitterId));
    DECLARE @SubmitterIdStr nvarchar(50)           = CAST(@RequestedSubmitterId AS nvarchar(50));
    DECLARE @RelevantYear varchar(4)               = CAST(CAST(@PeriodYear AS int) + 1 AS varchar);

    DECLARE @DirectRegistrantType nvarchar(50) = 'DirectRegistrant';
    DECLARE @ComplianceSchemeType nvarchar(50) = 'ComplianceScheme';

    -- decide upfront whether @SubmitterId is a Direct Registrant or a Compliance Scheme
    DECLARE @DirectOrgId int = (
        SELECT TOP 1 TRY_CONVERT(int, ReferenceNumber)
        FROM rpd.Organisations
        WHERE IsDeleted = 0
          AND ExternalId = @SubmitterIdStr
          AND TRY_CONVERT(int, ReferenceNumber) IS NOT NULL
    );

    IF @DirectOrgId IS NOT NULL
       AND NOT EXISTS (SELECT 1 FROM rpd.cosmos_file_metadata WHERE ComplianceSchemeId = @SubmitterIdStr)
    BEGIN
        -- BRANCH 1: Direct Registrant
        ;WITH LatestAcceptedPomFiles AS (
            SELECT FileId, Created
            FROM (
                SELECT
                    FileId,
                    Created,
                    ROW_NUMBER() OVER (PARTITION BY SubmissionId ORDER BY Created DESC) AS rn
                FROM rpd.SubmissionEvents
                WHERE Type     = 'RegulatorPoMDecision'
                  AND Decision = 'Accepted'
                  AND FileId IS NOT NULL
            ) AS a
            WHERE a.rn = 1
        ),
        PomEnriched AS (
            SELECT
                cfm.FileName,
                cfm.SubmissionPeriod AS cfm_submission_period,
                latest.Created       AS created,
                p.organisation_id,
                NULLIF(TRIM(p.subsidiary_id), '') AS subsidiary_id,
                p.submission_period,
                p.transitional_packaging_units,
                CASE
                    WHEN p.packaging_material IN ('AL', 'FC', 'GL', 'PC', 'PL', 'ST', 'WD')
                     AND p.packaging_type     IN ('HH', 'NH', 'PB', 'HDC', 'NDC')
                    THEN p.packaging_material
                    ELSE NULL
                END AS included_material,
                CASE
                    WHEN p.submission_period = '2023-P2' THEN CAST(p.packaging_material_weight * 1.50       AS decimal(16, 2))
                    WHEN p.submission_period = '2024-P2' THEN CAST(p.packaging_material_weight * 2          AS decimal(16, 2))
                    WHEN p.submission_period = '2024-P3' THEN CAST(p.packaging_material_weight * 182.0 / 61 AS decimal(16, 2))
                    ELSE p.packaging_material_weight
                END AS adjusted_weight
            FROM rpd.Pom AS p
            INNER JOIN rpd.cosmos_file_metadata AS cfm
                ON  cfm.FileName = p.FileName
                AND cfm.ComplianceSchemeId IS NULL
            INNER JOIN LatestAcceptedPomFiles AS latest
                ON  latest.FileId = cfm.FileId
            WHERE p.organisation_id   = @DirectOrgId
              AND p.organisation_size = 'L'
              AND (
                   (@PeriodYear = '2024' AND p.submission_period IN ('2024-P1', '2024-P2', '2024-P3', '2024-P4'))
                OR (@PeriodYear > '2024' AND p.submission_period IN (CONCAT(@PeriodYear, '-H1'), CONCAT(@PeriodYear, '-H2')))
              )
        ),
        -- Pre-aggregate rpd.Pom
        PomByFileSubMaterial AS (
            SELECT
                pe.FileName,
                pe.cfm_submission_period,
                pe.created,
                pe.organisation_id,
                pe.subsidiary_id,
                COALESCE(pe.subsidiary_id, CAST(pe.organisation_id AS nvarchar(50))) AS producer_id,
                pe.submission_period,
                pe.included_material AS packaging_material,
                SUM(CASE WHEN pe.included_material IS NOT NULL THEN pe.adjusted_weight ELSE 0 END)               AS sum_weight,
                SUM(CASE WHEN pe.included_material IS NOT NULL THEN COALESCE(pe.transitional_packaging_units, 0) ELSE 0 END) AS sum_transitional_units
            FROM PomEnriched AS pe
            GROUP BY
                pe.FileName,
                pe.cfm_submission_period,
                pe.created,
                pe.organisation_id,
                pe.subsidiary_id,
                pe.submission_period,
                pe.included_material
        ),
        RankedFiles AS (
            SELECT
                agg.*,
                DENSE_RANK() OVER (
                    PARTITION BY agg.organisation_id, agg.subsidiary_id, agg.submission_period
                    ORDER BY agg.created DESC, agg.FileName DESC
                ) AS file_rn
            FROM PomByFileSubMaterial AS agg
        ),
        QualifiedEntries AS (
            SELECT
                rf.*,
                RIGHT(dbo.udf_DQ_SubmissionPeriod(rf.cfm_submission_period), 4) AS submission_period_year,
                MAX(CASE
                    WHEN (@PeriodYear = '2024' AND rf.submission_period IN ('2024-P1', '2024-P2', '2024-P3'))
                      OR (@PeriodYear > '2024' AND rf.submission_period = CONCAT(@PeriodYear, '-H1'))
                    THEN 1 ELSE 0
                END) OVER (PARTITION BY rf.producer_id) AS has_first_period,
                MAX(CASE
                    WHEN (@PeriodYear = '2024' AND rf.submission_period = '2024-P4')
                      OR (@PeriodYear > '2024' AND rf.submission_period = CONCAT(@PeriodYear, '-H2'))
                    THEN 1 ELSE 0
                END) OVER (PARTITION BY rf.producer_id) AS has_second_period
            FROM RankedFiles AS rf
            WHERE rf.file_rn = 1
        ),
        RegistrationsWithObligations AS (
            SELECT
                organisation_id,
                subsidiary_id,
                status_code AS leaver_code,
                leaver_date,
                joiner_date,
                obligation_status,
                num_days_obligated
            FROM dbo.t_producer_obligation_determination
            WHERE submission_period_year = @RelevantYear
              AND organisation_id        = @DirectOrgId
              AND submitter_id           = @SubmitterIdStr
        )
        SELECT
            qe.submission_period_year                                                                AS SubmissionPeriod,
            @DirectRegistrantType                                                                    AS SubmitterType,
            @RequestedSubmitterId                                                                    AS SubmitterId,
            CAST(prodOrg.ExternalId AS uniqueidentifier)                                             AS OrganisationId,
            qe.packaging_material                                                                    AS PackagingMaterial,
            CAST(ROUND((SUM(qe.sum_weight) - SUM(qe.sum_transitional_units)) / 1000.0, 0) AS int)    AS PackagingMaterialWeight,
            obl.num_days_obligated                                                                   AS NumberOfDaysObligated,
            CAST(ROUND(SUM(qe.sum_weight) - SUM(qe.sum_transitional_units), 0) AS bigint)            AS PackagingMaterialWeightKg,
            obl.obligation_status                                                                    AS ObligationStatus,
            obl.leaver_code                                                                          AS LeaverCode,
            TRY_CONVERT(date, obl.joiner_date, 103)                                                  AS JoinerDate,
            TRY_CONVERT(date, obl.leaver_date, 103)                                                  AS LeaverDate
        FROM QualifiedEntries AS qe
        INNER JOIN rpd.Organisations AS prodOrg
            ON prodOrg.ReferenceNumber = qe.producer_id
        LEFT JOIN RegistrationsWithObligations AS obl
            ON  qe.organisation_id             = obl.organisation_id
            AND COALESCE(qe.subsidiary_id, '') = COALESCE(obl.subsidiary_id, '')
        WHERE qe.has_first_period  = 1
          AND qe.has_second_period = 1
          AND qe.packaging_material IS NOT NULL
        GROUP BY
            qe.submission_period_year,
            prodOrg.ExternalId,
            qe.packaging_material,
            obl.num_days_obligated,
            obl.obligation_status,
            obl.leaver_code,
            obl.joiner_date,
            obl.leaver_date
        ORDER BY
            prodOrg.ExternalId,
            qe.packaging_material;
    END
    ELSE
    BEGIN
        -- BRANCH 2: Compliance Scheme
        ;WITH LatestAcceptedPomFiles AS (
            SELECT FileId, Created
            FROM (
                SELECT
                    FileId,
                    Created,
                    ROW_NUMBER() OVER (PARTITION BY SubmissionId ORDER BY Created DESC) AS rn
                FROM rpd.SubmissionEvents
                WHERE Type     = 'RegulatorPoMDecision'
                  AND Decision = 'Accepted'
                  AND FileId IS NOT NULL
            ) AS a
            WHERE a.rn = 1
        ),
        PomEnriched AS (
            SELECT
                cfm.FileName,
                cfm.SubmissionPeriod   AS cfm_submission_period,
                cfm.ComplianceSchemeId AS submitter_id,
                latest.Created         AS created,
                p.organisation_id,
                NULLIF(TRIM(p.subsidiary_id), '') AS subsidiary_id,
                p.submission_period,
                p.transitional_packaging_units,
                CASE
                    WHEN p.packaging_material IN ('AL', 'FC', 'GL', 'PC', 'PL', 'ST', 'WD')
                     AND p.packaging_type     IN ('HH', 'NH', 'PB', 'HDC', 'NDC')
                    THEN p.packaging_material
                    ELSE NULL
                END AS included_material,
                CASE
                    WHEN p.submission_period = '2023-P2' THEN CAST(p.packaging_material_weight * 1.50       AS decimal(16, 2))
                    WHEN p.submission_period = '2024-P2' THEN CAST(p.packaging_material_weight * 2          AS decimal(16, 2))
                    WHEN p.submission_period = '2024-P3' THEN CAST(p.packaging_material_weight * 182.0 / 61 AS decimal(16, 2))
                    ELSE p.packaging_material_weight
                END AS adjusted_weight
            FROM rpd.cosmos_file_metadata AS cfm
            INNER JOIN LatestAcceptedPomFiles AS latest
                ON  latest.FileId = cfm.FileId
            INNER JOIN rpd.Pom AS p
                ON  p.FileName = cfm.FileName
            INNER JOIN rpd.Organisations AS o
                ON  o.ReferenceNumber = p.organisation_id
                AND o.IsDeleted       = 0
            WHERE cfm.ComplianceSchemeId = @SubmitterIdStr
              AND p.organisation_size    = 'L'
              AND (
                   (@PeriodYear = '2024' AND p.submission_period IN ('2024-P1', '2024-P2', '2024-P3', '2024-P4'))
                OR (@PeriodYear > '2024' AND p.submission_period IN (CONCAT(@PeriodYear, '-H1'), CONCAT(@PeriodYear, '-H2')))
              )
        ),
        PomByFileSubMaterial AS (
            SELECT
                pe.FileName,
                pe.cfm_submission_period,
                pe.submitter_id,
                pe.created,
                pe.organisation_id,
                pe.subsidiary_id,
                COALESCE(pe.subsidiary_id, CAST(pe.organisation_id AS nvarchar(50))) AS producer_id,
                pe.submission_period,
                pe.included_material AS packaging_material,
                SUM(CASE WHEN pe.included_material IS NOT NULL THEN pe.adjusted_weight ELSE 0 END)               AS sum_weight,
                SUM(CASE WHEN pe.included_material IS NOT NULL THEN COALESCE(pe.transitional_packaging_units, 0) ELSE 0 END) AS sum_transitional_units
            FROM PomEnriched AS pe
            GROUP BY
                pe.FileName,
                pe.cfm_submission_period,
                pe.submitter_id,
                pe.created,
                pe.organisation_id,
                pe.subsidiary_id,
                pe.submission_period,
                pe.included_material
        ),
        RankedFiles AS (
            SELECT
                agg.*,
                DENSE_RANK() OVER (
                    PARTITION BY agg.organisation_id, agg.subsidiary_id, agg.submission_period, agg.submitter_id
                    ORDER BY agg.created DESC, agg.FileName DESC
                ) AS file_rn
            FROM PomByFileSubMaterial AS agg
        ),
        QualifiedEntries AS (
            SELECT
                rf.*,
                RIGHT(dbo.udf_DQ_SubmissionPeriod(rf.cfm_submission_period), 4) AS submission_period_year,
                MAX(CASE
                    WHEN (@PeriodYear = '2024' AND rf.submission_period IN ('2024-P1', '2024-P2', '2024-P3'))
                      OR (@PeriodYear > '2024' AND rf.submission_period = CONCAT(@PeriodYear, '-H1'))
                    THEN 1 ELSE 0
                END) OVER (PARTITION BY rf.producer_id, rf.submitter_id) AS has_first_period,
                MAX(CASE
                    WHEN (@PeriodYear = '2024' AND rf.submission_period = '2024-P4')
                      OR (@PeriodYear > '2024' AND rf.submission_period = CONCAT(@PeriodYear, '-H2'))
                    THEN 1 ELSE 0
                END) OVER (PARTITION BY rf.producer_id, rf.submitter_id) AS has_second_period
            FROM RankedFiles AS rf
            WHERE rf.file_rn = 1
        ),
        RegistrationsWithObligations AS (
            SELECT
                organisation_id,
                subsidiary_id,
                submitter_id,
                status_code AS leaver_code,
                leaver_date,
                joiner_date,
                obligation_status,
                num_days_obligated
            FROM dbo.t_producer_obligation_determination
            WHERE submission_period_year = @RelevantYear
              AND submitter_id           = @SubmitterIdStr
        )
        SELECT
            qe.submission_period_year                                                                AS SubmissionPeriod,
            @ComplianceSchemeType                                                                    AS SubmitterType,
            @RequestedSubmitterId                                                                    AS SubmitterId,
            CAST(prodOrg.ExternalId AS uniqueidentifier)                                             AS OrganisationId,
            qe.packaging_material                                                                    AS PackagingMaterial,
            CAST(ROUND((SUM(qe.sum_weight) - SUM(qe.sum_transitional_units)) / 1000.0, 0) AS int)    AS PackagingMaterialWeight,
            obl.num_days_obligated                                                                   AS NumberOfDaysObligated,
            CAST(ROUND(SUM(qe.sum_weight) - SUM(qe.sum_transitional_units), 0) AS bigint)            AS PackagingMaterialWeightKg,
            obl.obligation_status                                                                    AS ObligationStatus,
            obl.leaver_code                                                                          AS LeaverCode,
            TRY_CONVERT(date, obl.joiner_date, 103)                                                  AS JoinerDate,
            TRY_CONVERT(date, obl.leaver_date, 103)                                                  AS LeaverDate
        FROM QualifiedEntries AS qe
        INNER JOIN rpd.Organisations AS prodOrg
            ON prodOrg.ReferenceNumber = qe.producer_id
        LEFT JOIN RegistrationsWithObligations AS obl
            ON  qe.organisation_id             = obl.organisation_id
            AND COALESCE(qe.subsidiary_id, '') = COALESCE(obl.subsidiary_id, '')
            AND qe.submitter_id                = obl.submitter_id
        WHERE qe.has_first_period  = 1
          AND qe.has_second_period = 1
          AND qe.packaging_material IS NOT NULL
        GROUP BY
            qe.submission_period_year,
            qe.submitter_id,
            prodOrg.ExternalId,
            qe.packaging_material,
            obl.num_days_obligated,
            obl.obligation_status,
            obl.leaver_code,
            obl.joiner_date,
            obl.leaver_date
        ORDER BY
            qe.submitter_id,
            prodOrg.ExternalId,
            qe.packaging_material;
    END

    INSERT INTO [dbo].[batch_log] (
        [ID],
        [ProcessName],
        [SubProcessName],
        [Count],
        [start_time_stamp],
        [end_time_stamp],
        [Comments],
        [batch_id]
    )
    SELECT
        (SELECT ISNULL(MAX([ID]), 0) + 1 FROM [dbo].[batch_log]),
        'dbo.sp_GetApprovedSubmissionsMycWithObligationsBySubmitter',
        '',
        NULL,
        @start_dt,
        GETDATE(),
        '',
        (SELECT ISNULL(MAX([batch_id]), 0) + 1 FROM [dbo].[batch_log]);
END