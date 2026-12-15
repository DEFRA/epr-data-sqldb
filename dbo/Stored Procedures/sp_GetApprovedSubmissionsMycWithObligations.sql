CREATE PROCEDURE [dbo].[sp_GetApprovedSubmissionsMycWithObligations]
    @PeriodYear [varchar](4),
    @IncludePackagingTypes [varchar](max),
    @IncludePackagingMaterials [varchar](max)
AS
BEGIN

  DECLARE @start_dt datetime;
  DECLARE @batch_id INT;
  DECLARE @cnt int;

  select @batch_id  = ISNULL(max(batch_id),0)+1 from [dbo].[batch_log]
  set @start_dt = getdate();

    BEGIN
        SET NOCOUNT ON;

        declare @DirectRegistrantType nvarchar(50) = 'DirectRegistrant';
        declare @ComplianceSchemeType nvarchar(50) = 'ComplianceScheme';

        declare @Delimiter char(1) = ',';

        declare @RelevantYear varchar(4) = cast(cast(@PeriodYear as int) + 1 as varchar);
        DECLARE @DaysInYear int = datediff(day, datefromparts(convert(int, @RelevantYear), 1, 1), datefromparts(convert(int, @RelevantYear) + 1, 1, 1));

        -- Synapse scopes temp tables to the session, so remove a prior result from a repeated call in that session.
        if object_id('tempdb..#LatestAcceptedPomEntriesWith2Period') is not null
          drop table #LatestAcceptedPomEntriesWith2Period;

        with
        P1P4Table as (
          select concat(@PeriodYear, '-P1') as period
          union
          select concat(@PeriodYear, '-P4') as period
        ),

        P2P4Table as (
          select concat(@PeriodYear, '-P2') as period
          union
          select concat(@PeriodYear, '-P4') as period
        ),
        P3P4Table as (
          select concat(@PeriodYear, '-P3') as period
          union
          select concat(@PeriodYear, '-P4') as period
        ),

        -- For 2025+
        H1H2Table as (
          select concat(@PeriodYear, '-H1') as period
          union
          select concat(@PeriodYear, '-H2') as period
        ),

        AllPeriodsTable as (
          select * from P1P4Table where @PeriodYear = '2024'
          union
          select * from P2P4Table where @PeriodYear = '2024'
          union
          select * from P3P4Table where @PeriodYear = '2024'
          union
          select * from H1H2Table where @PeriodYear > '2024'
        ),

        IncludePackagingMaterialsTable as (
          select value as PackagingMaterials from string_split(@IncludePackagingMaterials, @Delimiter)
        ),

        IncludePackagingTypesTable as (
          select value as PackagingType from string_split(@IncludePackagingTypes, @Delimiter)
        ),

        LatestAcceptedPomFiles as (
          select
            FileId
          , max(Created) as Created
          from (
            select
              FileId
            , Created
            , row_number() over (partition by SubmissionId order by Created desc) as rn
            from rpd.SubmissionEvents
            where Type     = 'RegulatorPoMDecision'
              and Decision = 'Accepted'
              and FileId   is not null
          ) a
          where a.rn = 1
          group by FileId
        ),

        PomEnriched as (
          select
            cfm.FileName
          , cfm.SubmissionPeriod as cfm_submission_period
          , latest.Created as created
          , p.organisation_id
          , nullif(trim(p.subsidiary_id), '') as subsidiary_id
          , coalesce(nullif(trim(p.subsidiary_id), ''), cast(p.organisation_id as nvarchar(50))) as producer_id
          , p.submission_period
          , coalesce(cfm.ComplianceSchemeId, o.ExternalId) as submitter_id
          , case
              when nullif(trim(cfm.ComplianceSchemeId), '') is null
              then @DirectRegistrantType
              else @ComplianceSchemeType
            end as submitter_type
          , case
              when p.packaging_material in (select PackagingMaterials from IncludePackagingMaterialsTable)
               and p.packaging_type in (select PackagingType from IncludePackagingTypesTable)
              then p.packaging_material
              else null
            end as packaging_material
          , case
              when p.submission_period = '2023-P2' then cast(p.packaging_material_weight * 1.50 as decimal(16,2))
              when p.submission_period = '2024-P2' then cast(p.packaging_material_weight * 2 as decimal(16,2))
              when p.submission_period = '2024-P3' then cast(p.packaging_material_weight * 182.0/61 as decimal(16,2))
              else p.packaging_material_weight
            end as adjusted_weight
          , p.transitional_packaging_units
          from rpd.Pom as p
          inner join rpd.cosmos_file_metadata as cfm
            on cfm.FileName = p.FileName
          inner join LatestAcceptedPomFiles as latest
            on latest.FileId = cfm.FileId
          inner join rpd.Organisations as o
            on  o.ReferenceNumber = p.organisation_id
            and o.IsDeleted = 0
          where p.submission_period in (select period from AllPeriodsTable)
            and p.organisation_size = 'L'
        ),

        PomByFileSubMaterial as (
          select
            pe.FileName
          , pe.cfm_submission_period
          , pe.created
          , pe.organisation_id
          , pe.subsidiary_id
          , pe.producer_id
          , pe.submission_period
          , pe.submitter_id
          , pe.submitter_type
          , pe.packaging_material
          , sum(case when pe.packaging_material is not null then pe.adjusted_weight else 0 end) as sum_weight
          , sum(case when pe.packaging_material is not null then coalesce(pe.transitional_packaging_units, 0) else 0 end) as sum_transitional_units
          from PomEnriched as pe
          group by
            pe.FileName
          , pe.cfm_submission_period
          , pe.created
          , pe.organisation_id
          , pe.subsidiary_id
          , pe.producer_id
          , pe.submission_period
          , pe.submitter_id
          , pe.submitter_type
          , pe.packaging_material
        ),

        LatestAcceptedPoms as (
          select * from (
            select
              pom.*
            , dense_rank() over (
                partition by pom.organisation_id, pom.subsidiary_id, pom.submission_period, pom.submitter_id
                order by pom.created desc, pom.FileName desc
              ) as rn
            from PomByFileSubMaterial as pom
          ) a
          where a.rn = 1
        ),

        LatestAcceptedPomsWithPeriodFlags as (
          select
            pom.*
          , max(case
              when (@PeriodYear = '2024' and pom.submission_period in (
                concat(@PeriodYear, '-P1'), concat(@PeriodYear, '-P2'), concat(@PeriodYear, '-P3')
              ))
                or (@PeriodYear > '2024' and pom.submission_period = concat(@PeriodYear, '-H1'))
              then 1 else 0
            end) over (partition by pom.producer_id, pom.submitter_id) as has_first_period
          , max(case
              when (@PeriodYear = '2024' and pom.submission_period = concat(@PeriodYear, '-P4'))
                or (@PeriodYear > '2024' and pom.submission_period = concat(@PeriodYear, '-H2'))
              then 1 else 0
            end) over (partition by pom.producer_id, pom.submitter_id) as has_second_period
          from LatestAcceptedPoms as pom
        ),

        LatestAcceptedPomsWith2Period as (
          select
            pom.*
          , right(dbo.udf_DQ_SubmissionPeriod(pom.cfm_submission_period), 4) as submission_period_year
          from LatestAcceptedPomsWithPeriodFlags as pom
          where pom.has_first_period = 1
            and pom.has_second_period = 1
        )

        select
          submission_period_year
        , submitter_type
        , submitter_id
        , organisation_id
        , subsidiary_id
        , producer_id
        , packaging_material
        , sum_weight
        , sum_transitional_units
        into #LatestAcceptedPomEntriesWith2Period
        from LatestAcceptedPomsWith2Period;


        with
        RegistrationsWithObligations as (
          select
            organisation_id
          , subsidiary_id
          , status_code as leaver_code
          , leaver_date
          , joiner_date
          , submitter_id
          , obligation_status
          , num_days_obligated
          from dbo.t_producer_obligation_determination
          where submission_period_year = @RelevantYear
        )

        select
          pom.submission_period_year                     as SubmissionPeriod
        , pom.submitter_type                             as SubmitterType
        , cast(pom.submitter_id as uniqueidentifier)     as SubmitterId
        , cast(prodOrg.ExternalId as uniqueidentifier)      as OrganisationId
        , packaging_material                             as PackagingMaterial
        , cast(round((sum(pom.sum_weight) - sum(pom.sum_transitional_units)) / 1000.0, 0) as int)
                                                         as PackagingMaterialWeight
        , obl.num_days_obligated                         as NumberOfDaysObligated
        -- SUB-410: the same net weight as PackagingMaterialWeight, in kilograms, without the divide by 1000.
        -- Rounding to whole tonnes per row throws away up to 500 kg each time. The obligations consumer pro-rates
        -- weight by days and adds rows together, so it needs the unrounded figure. bigint because kilograms can
        -- exceed the int limit of 2,147,483,647 (about 2.1 million tonnes).
        , cast(round(sum(pom.sum_weight) - sum(pom.sum_transitional_units), 0) as bigint)
                                                         as PackagingMaterialWeightKg
        , obl.obligation_status                           as ObligationStatus
        , obl.leaver_code                                 as LeaverCode
        , try_convert(date, obl.joiner_date, 103)          as JoinerDate
        , try_convert(date, obl.leaver_date, 103)          as LeaverDate
        from #LatestAcceptedPomEntriesWith2Period as pom
        inner join rpd.Organisations as prodOrg
          on prodOrg.ReferenceNumber = pom.producer_id
        left join RegistrationsWithObligations as obl
          on  pom.organisation_id             = obl.organisation_id
          and coalesce(pom.subsidiary_id, '') = coalesce(obl.subsidiary_id, '')
          and pom.submitter_id                = obl.submitter_id

        where pom.packaging_material is not null
        group by
          pom.submission_period_year
        , pom.submitter_id
        , pom.submitter_type
        , prodOrg.ExternalId
        , packaging_material
        , obl.num_days_obligated
        , obl.obligation_status
        , obl.leaver_code
        , obl.joiner_date
        , obl.leaver_date
        order by
          pom.submitter_id
        , prodOrg.ExternalId
        , packaging_material

        drop table #LatestAcceptedPomEntriesWith2Period;

    END

  INSERT INTO [dbo].[batch_log] ([ID],[ProcessName],[SubProcessName],[Count],[start_time_stamp],[end_time_stamp],[Comments],batch_id)
  select (select ISNULL(max(id),1)+1 from [dbo].[batch_log]),'dbo.sp_GetApprovedSubmissionsMycWithObligations','', NULL, @start_dt, getdate(), '',@batch_id
END
