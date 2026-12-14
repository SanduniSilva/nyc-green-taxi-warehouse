-- MGMT 6570 | NYC Green Taxi Trips | January-March 2025
-- Run after 01_staging.sql. From Final project:
-- sqlcmd -S . -E -C -d NYCGreenTaxiDW -b -W -i "sql scripts\02_data_quality.sql"
-- Profile all staged records, then report the ODS scope using the actual NYC pickup date and borough.
-- Quality flags can overlap. The ODS scope excludes pickups by date or pickup zone.

USE [NYCGreenTaxiDW];
GO

SET NOCOUNT ON;
SET XACT_ABORT ON;

IF DB_NAME() <> N'NYCGreenTaxiDW'
    THROW 51013, 'Connect to NYCGreenTaxiDW before profiling staging.', 1;

IF OBJECT_ID(N'dbo.StgGreenTrip', N'U') IS NULL
   OR OBJECT_ID(N'dbo.StgTaxiZone', N'U') IS NULL
    THROW 51010, 'Run 01_staging.sql before profiling the data.', 1;

DROP TABLE IF EXISTS #TripProfile, #ZoneProfile;

DECLARE @StartDate date = '20250101';
DECLARE @EndDateExclusive date = '20250401';
DECLARE @CBDStartDate date = '20250105';

BEGIN TRY
    BEGIN TRANSACTION;

    -- Take a consistent copy of both staging tables before a possible reload.
    DECLARE @LockResult int;
    EXEC @LockResult = sys.sp_getapplock
        @Resource = N'NYCGreenTaxiDW.StagingLoad',
        @LockMode = N'Shared',
        @LockOwner = N'Transaction',
        @LockTimeout = 10000;
    IF @LockResult < 0
        THROW 51011, 'Could not acquire the staging profile lock.', 1;

    SELECT TRY_CONVERT(int, NULLIF(TRIM(LocationID), '')) AS ZoneID,
           Borough, Zone, service_zone
    INTO #ZoneProfile
    FROM dbo.StgTaxiZone;

    WITH ZoneKeys AS
    (
        SELECT ZoneID,
               MAX(CASE WHEN Borough IN ('Bronx', 'Brooklyn', 'Manhattan', 'Queens', 'Staten Island')
                        THEN 1 ELSE 0 END) AS IsNYC
        FROM #ZoneProfile
        WHERE ZoneID IS NOT NULL
        GROUP BY ZoneID
    )
    SELECT staging.*,
           TRY_CONVERT(date, SUBSTRING(staging.source_file, LEN('green_tripdata_') + 1, 7) + '-01', 23) AS SourceMonth,
           parsed.PickupAt, parsed.DropoffAt, parsed.PickupID, parsed.DropoffID,
           parsed.BaseFare, parsed.TripMiles,
           TRY_CONVERT(int, NULLIF(TRIM(staging.passenger_count), '')) AS Passengers,
           TRY_CONVERT(int, NULLIF(TRIM(staging.RatecodeID), '')) AS RateCode,
           TRY_CONVERT(int, NULLIF(TRIM(staging.payment_type), '')) AS PaymentCode,
           TRY_CONVERT(int, NULLIF(TRIM(staging.trip_type), '')) AS TripTypeCode,
           TRY_CONVERT(int, NULLIF(TRIM(staging.VendorID), '')) AS VendorCode,
           TRY_CONVERT(decimal(12, 2), NULLIF(TRIM(staging.cbd_congestion_fee), '')) AS CBDFee,
           CASE WHEN parsed.PickupAt >= @StartDate AND parsed.PickupAt < @EndDateExclusive
                THEN 1 ELSE 0 END AS InStudyPeriod,
           DATEDIFF_BIG(microsecond, parsed.PickupAt, parsed.DropoffAt) / 60000000.0 AS DurationMinutes,
           pickup.ZoneID AS MatchedPickupID, dropoff.ZoneID AS MatchedDropoffID,
           pickup.IsNYC AS NYC_Pickup, dropoff.IsNYC AS NYC_Dropoff
    INTO #TripProfile
    FROM dbo.StgGreenTrip AS staging
    CROSS APPLY (VALUES (
        TRY_CONVERT(datetime2(6), NULLIF(TRIM(staging.lpep_pickup_datetime), ''), 121),
        TRY_CONVERT(datetime2(6), NULLIF(TRIM(staging.lpep_dropoff_datetime), ''), 121),
        TRY_CONVERT(int, NULLIF(TRIM(staging.PULocationID), '')),
        TRY_CONVERT(int, NULLIF(TRIM(staging.DOLocationID), '')),
        TRY_CONVERT(decimal(12, 2), NULLIF(TRIM(staging.fare_amount), '')),
        TRY_CONVERT(decimal(12, 2), NULLIF(TRIM(staging.trip_distance), ''))
    )) AS parsed (PickupAt, DropoffAt, PickupID, DropoffID, BaseFare, TripMiles)
    LEFT JOIN ZoneKeys AS pickup ON pickup.ZoneID = parsed.PickupID
    LEFT JOIN ZoneKeys AS dropoff ON dropoff.ZoneID = parsed.DropoffID;

    COMMIT TRANSACTION;
END TRY
BEGIN CATCH
    IF XACT_STATE() <> 0
        ROLLBACK TRANSACTION;
    THROW;
END CATCH;

DECLARE @TripRows bigint = (SELECT COUNT_BIG(*) FROM #TripProfile);
DECLARE @ZoneRows bigint = (SELECT COUNT_BIG(*) FROM #ZoneProfile);
IF @TripRows = 0 OR @ZoneRows = 0
    THROW 51012, 'The trip or zone staging table is empty.', 1;

PRINT '1. Load coverage and pickup dates by source file';
SELECT source_file, COUNT_BIG(*) AS trip_rows,
       COUNT(DISTINCT CASE WHEN InStudyPeriod = 1 THEN CONVERT(date, PickupAt) END) AS in_period_dates,
       MIN(PickupAt) AS first_pickup, MAX(PickupAt) AS last_pickup,
       SUM(CASE WHEN PickupAt IS NOT NULL AND InStudyPeriod = 0 THEN 1 ELSE 0 END) AS outside_study_period,
       SUM(CASE WHEN InStudyPeriod = 1 AND
                    (PickupAt < SourceMonth OR PickupAt >= DATEADD(month, 1, SourceMonth))
                THEN 1 ELSE 0 END) AS in_period_outside_source_month
FROM #TripProfile
GROUP BY source_file
ORDER BY source_file;

PRINT '2. Zone lookup quality';
SELECT @ZoneRows AS lookup_rows, COUNT(DISTINCT ZoneID) AS distinct_numeric_zone_ids,
       SUM(CASE WHEN ZoneID IS NULL THEN 1 ELSE 0 END) AS missing_or_unparseable_ids,
       COUNT(ZoneID) - COUNT(DISTINCT ZoneID) AS duplicate_id_rows_after_first,
       SUM(CASE WHEN NULLIF(TRIM(Borough), '') IS NULL OR NULLIF(TRIM(Zone), '') IS NULL
                     OR NULLIF(TRIM(service_zone), '') IS NULL THEN 1 ELSE 0 END) AS rows_with_blank_labels
FROM #ZoneProfile;

PRINT '3. Missing and unparseable trip fields';
SELECT field.column_name,
       SUM(CASE WHEN normalized.value IS NULL THEN 1 ELSE 0 END) AS missing_rows,
       SUM(CASE
           WHEN normalized.value IS NULL THEN 0
           WHEN field.expected_type = 'datetime' AND TRY_CONVERT(datetime2(6), normalized.value, 121) IS NULL THEN 1
           WHEN field.expected_type = 'integer' AND TRY_CONVERT(int, normalized.value) IS NULL THEN 1
           WHEN field.expected_type = 'number' AND TRY_CONVERT(decimal(12, 2), normalized.value) IS NULL THEN 1
           ELSE 0 END) AS unparseable_nonblank_rows
FROM #TripProfile AS trip
CROSS APPLY (VALUES
    ( 1, 'VendorID',              'integer',  trip.VendorID),
    ( 2, 'lpep_pickup_datetime',  'datetime', trip.lpep_pickup_datetime),
    ( 3, 'lpep_dropoff_datetime', 'datetime', trip.lpep_dropoff_datetime),
    ( 4, 'store_and_fwd_flag',    'text',     trip.store_and_fwd_flag),
    ( 5, 'RatecodeID',            'integer',  trip.RatecodeID),
    ( 6, 'PULocationID',          'integer',  trip.PULocationID),
    ( 7, 'DOLocationID',          'integer',  trip.DOLocationID),
    ( 8, 'passenger_count',       'integer',  trip.passenger_count),
    ( 9, 'trip_distance',         'number',   trip.trip_distance),
    (10, 'fare_amount',           'number',   trip.fare_amount),
    (11, 'extra',                 'number',   trip.extra),
    (12, 'mta_tax',               'number',   trip.mta_tax),
    (13, 'tip_amount',            'number',   trip.tip_amount),
    (14, 'tolls_amount',          'number',   trip.tolls_amount),
    (15, 'ehail_fee',             'number',   trip.ehail_fee),
    (16, 'improvement_surcharge', 'number',   trip.improvement_surcharge),
    (17, 'total_amount',          'number',   trip.total_amount),
    (18, 'payment_type',          'integer',  trip.payment_type),
    (19, 'trip_type',             'integer',  trip.trip_type),
    (20, 'congestion_surcharge',  'number',   trip.congestion_surcharge),
    (21, 'cbd_congestion_fee',    'number',   trip.cbd_congestion_fee)
) AS field (field_order, column_name, expected_type, raw_value)
CROSS APPLY (VALUES (NULLIF(TRIM(field.raw_value), ''))) AS normalized (value)
GROUP BY field.field_order, field.column_name
ORDER BY field.field_order;

PRINT '4. Trip-level checks (each percentage uses total staged trip rows)';
SELECT metric.check_name, SUM(metric.is_flagged) AS flagged_rows,
       CAST(100.0 * SUM(metric.is_flagged) / @TripRows AS decimal(7, 4)) AS percent_of_trips
FROM #TripProfile AS trip
CROSS APPLY (VALUES
    ( 1, 'Missing or unparseable pickup time',          CASE WHEN PickupAt IS NULL THEN 1 ELSE 0 END),
    ( 2, 'Pickup outside study period',                 CASE WHEN PickupAt IS NOT NULL AND InStudyPeriod = 0 THEN 1 ELSE 0 END),
    ( 3, 'In-period pickup outside source file month',  CASE WHEN InStudyPeriod = 1 AND
                                                                  (PickupAt < SourceMonth OR PickupAt >= DATEADD(month, 1, SourceMonth))
                                                             THEN 1 ELSE 0 END),
    ( 4, 'Pickup ID absent from lookup',                CASE WHEN PickupID IS NOT NULL AND MatchedPickupID IS NULL THEN 1 ELSE 0 END),
    ( 5, 'Drop-off ID absent from lookup',              CASE WHEN DropoffID IS NOT NULL AND MatchedDropoffID IS NULL THEN 1 ELSE 0 END),
    ( 6, 'Unknown pickup zone (264)',                   CASE WHEN PickupID = 264 THEN 1 ELSE 0 END),
    ( 7, 'Outside of NYC pickup code (265)',            CASE WHEN PickupID = 265 THEN 1 ELSE 0 END),
    ( 8, 'Newark Airport pickup zone (1)',              CASE WHEN PickupID = 1 THEN 1 ELSE 0 END),
    ( 9, 'Pickup matched but outside the 5 NYC boroughs', CASE WHEN NYC_Pickup = 0 THEN 1 ELSE 0 END),
    (10, 'Drop-off matched but outside the 5 NYC boroughs', CASE WHEN NYC_Dropoff = 0 THEN 1 ELSE 0 END),
    (11, 'Missing or unparseable payment, rate or trip type', CASE WHEN PaymentCode IS NULL OR RateCode IS NULL OR TripTypeCode IS NULL
                                                                   THEN 1 ELSE 0 END),
    (12, 'Unknown rate code (99)',                      CASE WHEN RateCode = 99 THEN 1 ELSE 0 END),
    (13, 'Unknown payment code (5)',                    CASE WHEN PaymentCode = 5 THEN 1 ELSE 0 END),
    (14, 'Vendor code outside TLC dictionary',          CASE WHEN VendorCode NOT IN (1, 2, 6) THEN 1 ELSE 0 END),
    (15, 'Rate code outside TLC dictionary',            CASE WHEN RateCode NOT IN (1, 2, 3, 4, 5, 6, 99) THEN 1 ELSE 0 END),
    (16, 'Payment code outside TLC dictionary',         CASE WHEN PaymentCode NOT IN (0, 1, 2, 3, 4, 5, 6) THEN 1 ELSE 0 END),
    (17, 'Trip type outside TLC dictionary',            CASE WHEN TripTypeCode NOT IN (1, 2) THEN 1 ELSE 0 END),
    (18, 'Store-and-forward flag other than Y or N',    CASE WHEN NULLIF(TRIM(store_and_fwd_flag), '') COLLATE Latin1_General_100_BIN2
                                                                  NOT IN ('Y', 'N') THEN 1 ELSE 0 END),
    (19, 'Negative base fare',                         CASE WHEN BaseFare < 0 THEN 1 ELSE 0 END),
    (20, 'Zero base fare',                             CASE WHEN BaseFare = 0 THEN 1 ELSE 0 END),
    (21, 'Negative trip distance',                     CASE WHEN TripMiles < 0 THEN 1 ELSE 0 END),
    (22, 'Zero trip distance',                         CASE WHEN TripMiles = 0 THEN 1 ELSE 0 END),
    (23, 'Trip distance above 100 miles (review)',      CASE WHEN TripMiles > 100 THEN 1 ELSE 0 END),
    (24, 'Drop-off before pickup',                     CASE WHEN DurationMinutes < 0 THEN 1 ELSE 0 END),
    (25, 'Drop-off equal to pickup',                   CASE WHEN DurationMinutes = 0 THEN 1 ELSE 0 END),
    (26, 'Duration above 180 minutes (review)',         CASE WHEN DurationMinutes > 180 THEN 1 ELSE 0 END),
    (27, 'Negative passenger count',                   CASE WHEN Passengers < 0 THEN 1 ELSE 0 END),
    (28, 'Zero passenger count',                       CASE WHEN Passengers = 0 THEN 1 ELSE 0 END)
) AS metric (check_order, check_name, is_flagged)
GROUP BY metric.check_order, metric.check_name
ORDER BY metric.check_order;

PRINT '5. Exact duplicates across all source trip fields, excluding file and row identifiers';
SELECT COUNT_BIG(*) AS duplicate_groups,
       COALESCE(SUM(duplicate_group.copies - 1), 0) AS duplicate_rows_after_first
FROM
(
    SELECT COUNT_BIG(*) AS copies
    FROM #TripProfile
    GROUP BY VendorID, lpep_pickup_datetime, lpep_dropoff_datetime,
             store_and_fwd_flag COLLATE Latin1_General_100_BIN2, DATALENGTH(store_and_fwd_flag),
             RatecodeID, PULocationID, DOLocationID, passenger_count, trip_distance,
             fare_amount, extra, mta_tax, tip_amount, tolls_amount, ehail_fee,
             improvement_surcharge, total_amount, payment_type, trip_type,
             congestion_surcharge, cbd_congestion_fee
    HAVING COUNT_BIG(*) > 1
) AS duplicate_group;

PRINT '6. CBD congestion fee completeness around the January 5 launch date';
SELECT CASE WHEN PickupAt < @CBDStartDate THEN 'Jan 1-4' ELSE 'Jan 5-Mar 31' END AS pickup_period,
       COUNT_BIG(*) AS trip_rows,
       SUM(CASE WHEN NULLIF(TRIM(cbd_congestion_fee), '') IS NULL THEN 1 ELSE 0 END) AS missing_fee_rows,
       SUM(CASE WHEN CBDFee = 0 THEN 1 ELSE 0 END) AS zero_fee_rows,
       SUM(CASE WHEN CBDFee <> 0 THEN 1 ELSE 0 END) AS nonzero_fee_rows
FROM #TripProfile
WHERE InStudyPeriod = 1
GROUP BY CASE WHEN PickupAt < @CBDStartDate THEN 'Jan 1-4' ELSE 'Jan 5-Mar 31' END
ORDER BY MIN(PickupAt);

PRINT '7. ODS scope and fare eligibility (date filter applied before pickup borough)';
SELECT @TripRows AS staged_trip_rows,
       SUM(CASE WHEN InStudyPeriod = 0 THEN 1 ELSE 0 END) AS exclude_pickup_date,
       SUM(CASE WHEN InStudyPeriod = 1 AND COALESCE(NYC_Pickup, 0) = 0 THEN 1 ELSE 0 END) AS exclude_pickup_zone,
       SUM(CASE WHEN InStudyPeriod = 1 AND NYC_Pickup = 1 THEN 1 ELSE 0 END) AS ods_trip_rows,
       COUNT(DISTINCT CASE WHEN InStudyPeriod = 1 AND NYC_Pickup = 1 THEN CONVERT(date, PickupAt) END) AS ods_pickup_dates
FROM #TripProfile;

SELECT PickupID AS pickup_location_id, COUNT_BIG(*) AS excluded_trip_rows
FROM #TripProfile
WHERE InStudyPeriod = 1 AND COALESCE(NYC_Pickup, 0) = 0
GROUP BY PickupID
ORDER BY PickupID;

PRINT '8. Review flags and fare-analysis eligibility among trips retained in the ODS';
SELECT SUM(CASE WHEN NYC_Dropoff = 0 THEN 1 ELSE 0 END) AS retained_non_nyc_dropoffs,
       SUM(CASE WHEN PickupAt < SourceMonth OR PickupAt >= DATEADD(month, 1, SourceMonth)
                THEN 1 ELSE 0 END) AS retained_source_month_differences,
       SUM(CASE WHEN PaymentCode IS NULL OR RateCode IS NULL OR TripTypeCode IS NULL
                THEN 1 ELSE 0 END) AS retained_missing_trip_categories,
       SUM(CASE WHEN BaseFare < 0 THEN 1 ELSE 0 END) AS retained_negative_fares,
       SUM(CASE WHEN BaseFare = 0 THEN 1 ELSE 0 END) AS retained_zero_fares,
       SUM(CASE WHEN TripMiles IS NULL OR TripMiles <= 0 OR TripMiles > 100
                THEN 1 ELSE 0 END) AS retained_distance_flags,
       SUM(CASE WHEN DurationMinutes IS NULL OR DurationMinutes <= 0 OR DurationMinutes > 180
                THEN 1 ELSE 0 END) AS retained_duration_flags,
       SUM(CASE WHEN CBDFee IS NULL THEN 1 ELSE 0 END) AS retained_missing_cbd_fees
FROM #TripProfile
WHERE InStudyPeriod = 1 AND NYC_Pickup = 1;

SELECT SUM(CASE WHEN RateCode = 1 AND BaseFare > 0 THEN 1 ELSE 0 END) AS positive_standard_fares,
       SUM(CASE WHEN RateCode = 1 AND BaseFare = 0 THEN 1 ELSE 0 END) AS zero_standard_fares
FROM #TripProfile
WHERE InStudyPeriod = 1 AND NYC_Pickup = 1;

PRINT '9. Trip records needing pickup-time exclusion and largest distance flags';
SELECT source_file, source_row_number, lpep_pickup_datetime, lpep_dropoff_datetime
FROM #TripProfile
WHERE InStudyPeriod = 0
ORDER BY source_file, source_row_number;

SELECT TOP (5) source_file, source_row_number, PickupAt, DropoffAt, TripMiles, BaseFare
FROM #TripProfile
WHERE TripMiles > 100
ORDER BY TripMiles DESC, source_file, source_row_number;

DROP TABLE #TripProfile, #ZoneProfile;
