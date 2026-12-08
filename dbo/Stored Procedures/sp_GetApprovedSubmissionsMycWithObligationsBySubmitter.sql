CREATE PROCEDURE [dbo].[sp_GetApprovedSubmissionsMycWithObligationsBySubmitter]
    @PeriodYear [varchar](4),
    @SubmitterId [varchar](max)
AS
BEGIN

  DECLARE @start_dt datetime;
  DECLARE @batch_id INT;

  select @batch_id = ISNULL(max(batch_id),0)+1 from [dbo].[batch_log];
  set @start_dt = getdate();

    BEGIN
        SET NOCOUNT ON;

        declare @RequestedSubmitterId uniqueidentifier = try_convert(uniqueidentifier, trim(@SubmitterId));
        declare @SubmitterIdStr nvarchar(50) = cast(@RequestedSubmitterId as nvarchar(50));

        declare @DirectRegistrantType nvarchar(50) = 'DirectRegistrant';
        declare @ComplianceSchemeType nvarchar(50) = 'ComplianceScheme';

        declare @RelevantYear varchar(4) = cast(cast(@PeriodYear as int) + 1 as varchar);

        -- Check if @SubmitterIdStr is an active Organisation and NOT a ComplianceSchemeId
        declare @DirectOrgId int = (
            select top 1 try_convert(int, ReferenceNumber)
            from rpd.Organisations
            where IsDeleted = 0
              and ExternalId = @SubmitterIdStr
              and try_convert(int, ReferenceNumber) is not null
        );

        IF @DirectOrgId IS NOT NULL
           AND NOT EXISTS (SELECT 1 FROM rpd.cosmos_file_metadata WHERE ComplianceSchemeId = @SubmitterIdStr)
        BEGIN
            -- FAST PATH 1: Direct Registrant
            ;with
            LatestAcceptedPomFiles as (
              select FileId, Created
              from (
                select FileId, Created,
                       row_number() over (partition by SubmissionId order by Created desc) as rn
                from rpd.SubmissionEvents
                where Type = 'RegulatorPoMDecision' and Decision = 'Accepted' and FileId is not null
              ) a
              where a.rn = 1
            ),
            -- Pre-aggregate rpd.Pom for this single INT organisation_id
            PomByFileSubMaterial as (
              select
                cfm.FileName
              , cfm.SubmissionPeriod as cfm_submission_period
              , latest.Created as created
              , p.organisation_id
              , nullif(trim(p.subsidiary_id), '') as subsidiary_id
              , coalesce(nullif(trim(p.subsidiary_id), ''), cast(p.organisation_id as nvarchar(50))) as producer_id
              , p.submission_period
              , case
                  when p.packaging_material IN ('AL', 'FC', 'GL', 'PC', 'PL', 'ST', 'WD')
                   and p.packaging_type     IN ('HH', 'NH', 'PB', 'HDC', 'NDC')
                  then p.packaging_material
                  else null
                end as packaging_material
              , sum(
                  case
                    when p.packaging_material IN ('AL', 'FC', 'GL', 'PC', 'PL', 'ST', 'WD')
                     and p.packaging_type     IN ('HH', 'NH', 'PB', 'HDC', 'NDC')
                    then
                      case
                        when p.submission_period = '2023-P2' then cast(p.packaging_material_weight * 1.50     as decimal(16,2))
                        when p.submission_period = '2024-P2' then cast(p.packaging_material_weight * 2        as decimal(16,2))
                        when p.submission_period = '2024-P3' then cast(p.packaging_material_weight * 182.0/61 as decimal(16,2))
                        else p.packaging_material_weight
                      end
                    else 0
                  end
                ) as sum_weight
              , sum(
                  case
                    when p.packaging_material IN ('AL', 'FC', 'GL', 'PC', 'PL', 'ST', 'WD')
                     and p.packaging_type     IN ('HH', 'NH', 'PB', 'HDC', 'NDC')
                    then coalesce(p.transitional_packaging_units, 0)
                    else 0
                  end
                ) as sum_transitional_units
              from rpd.Pom as p
              inner join rpd.cosmos_file_metadata as cfm
                on  cfm.FileName = p.FileName
                and cfm.ComplianceSchemeId is null
              inner join LatestAcceptedPomFiles as latest
                on  latest.FileId = cfm.FileId
              where p.organisation_id   = @DirectOrgId
                and p.organisation_size = 'L'
                and (
                     (@PeriodYear = '2024' and p.submission_period in ('2024-P1', '2024-P2', '2024-P3', '2024-P4'))
                  or (@PeriodYear > '2024' and p.submission_period in (concat(@PeriodYear, '-H1'), concat(@PeriodYear, '-H2')))
                )
              group by
                cfm.FileName
              , cfm.SubmissionPeriod
              , latest.Created
              , p.organisation_id
              , nullif(trim(p.subsidiary_id), '')
              , p.submission_period
              , case
                  when p.packaging_material IN ('AL', 'FC', 'GL', 'PC', 'PL', 'ST', 'WD')
                   and p.packaging_type     IN ('HH', 'NH', 'PB', 'HDC', 'NDC')
                  then p.packaging_material
                  else null
                end
            ),
            RankedFiles as (
              select
                agg.*
              , dense_rank() over (
                  partition by agg.organisation_id, agg.subsidiary_id, agg.submission_period
                  order by agg.created desc, agg.FileName desc
                ) as file_rn
              from PomByFileSubMaterial as agg
            ),
            QualifiedEntries as (
              select
                rf.*
              , right(dbo.udf_DQ_SubmissionPeriod(rf.cfm_submission_period), 4) as submission_period_year
              , max(case
                  when (@PeriodYear = '2024' and rf.submission_period in ('2024-P1', '2024-P2', '2024-P3'))
                    or (@PeriodYear > '2024' and rf.submission_period = concat(@PeriodYear, '-H1'))
                  then 1 else 0
                end) over (partition by rf.producer_id) as has_first_period
              , max(case
                  when (@PeriodYear = '2024' and rf.submission_period = '2024-P4')
                    or (@PeriodYear > '2024' and rf.submission_period = concat(@PeriodYear, '-H2'))
                  then 1 else 0
                end) over (partition by rf.producer_id) as has_second_period
              from RankedFiles as rf
              where rf.file_rn = 1
            ),
            RegistrationsWithObligations as (
              select
                organisation_id, subsidiary_id, status_code as leaver_code,
                leaver_date, joiner_date, obligation_status, num_days_obligated
              from dbo.t_producer_obligation_determination
              where submission_period_year = @RelevantYear
                and organisation_id        = @DirectOrgId
                and submitter_id           = @SubmitterIdStr
            )
            select
              qe.submission_period_year                    as SubmissionPeriod
            , @DirectRegistrantType                        as SubmitterType
            , @RequestedSubmitterId                        as SubmitterId
            , cast(prodOrg.ExternalId as uniqueidentifier) as OrganisationId
            , qe.packaging_material                        as PackagingMaterial
            , cast(round((sum(qe.sum_weight) - sum(qe.sum_transitional_units)) / 1000.0, 0) as int) as PackagingMaterialWeight
            , obl.num_days_obligated                       as NumberOfDaysObligated
            , cast(round(sum(qe.sum_weight) - sum(qe.sum_transitional_units), 0) as bigint)         as PackagingMaterialWeightKg
            , obl.obligation_status                        as ObligationStatus
            , obl.leaver_code                              as LeaverCode
            , try_convert(date, obl.joiner_date, 103)      as JoinerDate
            , try_convert(date, obl.leaver_date, 103)      as LeaverDate
            from QualifiedEntries as qe
            inner join rpd.Organisations as prodOrg
              on prodOrg.ReferenceNumber = qe.producer_id
            left join RegistrationsWithObligations as obl
              on  qe.organisation_id             = obl.organisation_id
              and coalesce(qe.subsidiary_id, '') = coalesce(obl.subsidiary_id, '')
            where qe.has_first_period  = 1
              and qe.has_second_period = 1
              and qe.packaging_material is not null
            group by
              qe.submission_period_year
            , prodOrg.ExternalId
            , qe.packaging_material
            , obl.num_days_obligated
            , obl.obligation_status
            , obl.leaver_code
            , obl.joiner_date
            , obl.leaver_date
            order by
              prodOrg.ExternalId
            , qe.packaging_material;
        END
        ELSE
        BEGIN
            -- FAST PATH 2: Compliance Scheme
            ;with
            LatestAcceptedPomFiles as (
              select FileId, Created
              from (
                select FileId, Created,
                       row_number() over (partition by SubmissionId order by Created desc) as rn
                from rpd.SubmissionEvents
                where Type = 'RegulatorPoMDecision' and Decision = 'Accepted' and FileId is not null
              ) a
              where a.rn = 1
            ),
            PomByFileSubMaterial as (
              select
                cfm.FileName
              , cfm.SubmissionPeriod as cfm_submission_period
              , cfm.ComplianceSchemeId as submitter_id
              , latest.Created as created
              , p.organisation_id
              , nullif(trim(p.subsidiary_id), '') as subsidiary_id
              , coalesce(nullif(trim(p.subsidiary_id), ''), cast(p.organisation_id as nvarchar(50))) as producer_id
              , p.submission_period
              , case
                  when p.packaging_material IN ('AL', 'FC', 'GL', 'PC', 'PL', 'ST', 'WD')
                   and p.packaging_type     IN ('HH', 'NH', 'PB', 'HDC', 'NDC')
                  then p.packaging_material
                  else null
                end as packaging_material
              , sum(
                  case
                    when p.packaging_material IN ('AL', 'FC', 'GL', 'PC', 'PL', 'ST', 'WD')
                     and p.packaging_type     IN ('HH', 'NH', 'PB', 'HDC', 'NDC')
                    then
                      case
                        when p.submission_period = '2023-P2' then cast(p.packaging_material_weight * 1.50     as decimal(16,2))
                        when p.submission_period = '2024-P2' then cast(p.packaging_material_weight * 2        as decimal(16,2))
                        when p.submission_period = '2024-P3' then cast(p.packaging_material_weight * 182.0/61 as decimal(16,2))
                        else p.packaging_material_weight
                      end
                    else 0
                  end
                ) as sum_weight
              , sum(
                  case
                    when p.packaging_material IN ('AL', 'FC', 'GL', 'PC', 'PL', 'ST', 'WD')
                     and p.packaging_type     IN ('HH', 'NH', 'PB', 'HDC', 'NDC')
                    then coalesce(p.transitional_packaging_units, 0)
                    else 0
                  end
                ) as sum_transitional_units
              from rpd.cosmos_file_metadata as cfm
              inner join LatestAcceptedPomFiles as latest
                on  latest.FileId = cfm.FileId
              inner join rpd.Pom as p
                on  p.FileName = cfm.FileName
              inner join rpd.Organisations as o
                on  o.ReferenceNumber = p.organisation_id
                and o.IsDeleted       = 0
              where cfm.ComplianceSchemeId = @SubmitterIdStr
                and p.organisation_size    = 'L'
                and (
                     (@PeriodYear = '2024' and p.submission_period in ('2024-P1', '2024-P2', '2024-P3', '2024-P4'))
                  or (@PeriodYear > '2024' and p.submission_period in (concat(@PeriodYear, '-H1'), concat(@PeriodYear, '-H2')))
                )
              group by
                cfm.FileName
              , cfm.SubmissionPeriod
              , cfm.ComplianceSchemeId
              , latest.Created
              , p.organisation_id
              , nullif(trim(p.subsidiary_id), '')
              , p.submission_period
              , case
                  when p.packaging_material IN ('AL', 'FC', 'GL', 'PC', 'PL', 'ST', 'WD')
                   and p.packaging_type     IN ('HH', 'NH', 'PB', 'HDC', 'NDC')
                  then p.packaging_material
                  else null
                end
            ),
            RankedFiles as (
              select
                agg.*
              , dense_rank() over (
                  partition by agg.organisation_id, agg.subsidiary_id, agg.submission_period, agg.submitter_id
                  order by agg.created desc, agg.FileName desc
                ) as file_rn
              from PomByFileSubMaterial as agg
            ),
            QualifiedEntries as (
              select
                rf.*
              , right(dbo.udf_DQ_SubmissionPeriod(rf.cfm_submission_period), 4) as submission_period_year
              , max(case
                  when (@PeriodYear = '2024' and rf.submission_period in ('2024-P1', '2024-P2', '2024-P3'))
                    or (@PeriodYear > '2024' and rf.submission_period = concat(@PeriodYear, '-H1'))
                  then 1 else 0
                end) over (partition by rf.producer_id, rf.submitter_id) as has_first_period
              , max(case
                  when (@PeriodYear = '2024' and rf.submission_period = '2024-P4')
                    or (@PeriodYear > '2024' and rf.submission_period = concat(@PeriodYear, '-H2'))
                  then 1 else 0
                end) over (partition by rf.producer_id, rf.submitter_id) as has_second_period
              from RankedFiles as rf
              where rf.file_rn = 1
            ),
            RegistrationsWithObligations as (
              select
                organisation_id, subsidiary_id, submitter_id, status_code as leaver_code,
                leaver_date, joiner_date, obligation_status, num_days_obligated
              from dbo.t_producer_obligation_determination
              where submission_period_year = @RelevantYear
                and submitter_id           = @SubmitterIdStr
            )
            select
              qe.submission_period_year                    as SubmissionPeriod
            , @ComplianceSchemeType                        as SubmitterType
            , @RequestedSubmitterId                        as SubmitterId
            , cast(prodOrg.ExternalId as uniqueidentifier) as OrganisationId
            , qe.packaging_material                        as PackagingMaterial
            , cast(round((sum(qe.sum_weight) - sum(qe.sum_transitional_units)) / 1000.0, 0) as int) as PackagingMaterialWeight
            , obl.num_days_obligated                       as NumberOfDaysObligated
            , cast(round(sum(qe.sum_weight) - sum(qe.sum_transitional_units), 0) as bigint)         as PackagingMaterialWeightKg
            , obl.obligation_status                        as ObligationStatus
            , obl.leaver_code                              as LeaverCode
            , try_convert(date, obl.joiner_date, 103)      as JoinerDate
            , try_convert(date, obl.leaver_date, 103)      as LeaverDate
            from QualifiedEntries as qe
            inner join rpd.Organisations as prodOrg
              on prodOrg.ReferenceNumber = qe.producer_id
            left join RegistrationsWithObligations as obl
              on  qe.organisation_id             = obl.organisation_id
              and coalesce(qe.subsidiary_id, '') = coalesce(obl.subsidiary_id, '')
              and qe.submitter_id                = obl.submitter_id
            where qe.has_first_period  = 1
              and qe.has_second_period = 1
              and qe.packaging_material is not null
            group by
              qe.submission_period_year
            , qe.submitter_id
            , prodOrg.ExternalId
            , qe.packaging_material
            , obl.num_days_obligated
            , obl.obligation_status
            , obl.leaver_code
            , obl.joiner_date
            , obl.leaver_date
            order by
              qe.submitter_id
            , prodOrg.ExternalId
            , qe.packaging_material;
        END

    END

  INSERT INTO [dbo].[batch_log] ([ID],[ProcessName],[SubProcessName],[Count],[start_time_stamp],[end_time_stamp],[Comments],batch_id)
  select (select ISNULL(max(id),1)+1 from [dbo].[batch_log]),'dbo.sp_GetApprovedSubmissionsMycWithObligationsBySubmitter','', NULL, @start_dt, getdate(), '',@batch_id;
END