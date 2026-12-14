-- MGMT 6570 | NYC Green Taxi Trips | January-March 2025
-- Run after 04_warehouse.sql. This check uses temporary data and reports any failed reconciliation.
-- sqlcmd -S . -E -C -d NYCGreenTaxiDW -b -W -i "sql scripts\05_validation.sql"

USE [NYCGreenTaxiDW];
GO

SET NOCOUNT ON;
SET XACT_ABORT ON;

IF DB_NAME() <> N'NYCGreenTaxiDW'
    THROW 51040, 'Connect to NYCGreenTaxiDW before running validation.', 1;
IF OBJECT_ID(N'dbo.FactTrip', N'U') IS NULL
    THROW 51041, 'Run 04_warehouse.sql before running validation.', 1;

DECLARE @StartDate date = '20250101';
DECLARE @EndDateExclusive date = '20250401';
DECLARE @Checks table
(
    check_id     int NOT NULL PRIMARY KEY,
    check_name   varchar(85) NOT NULL,
    expected     decimal(28, 2) NOT NULL,
    observed     decimal(28, 2) NULL
);

DROP TABLE IF EXISTS #ExpectedDisposition, #FactLinks;

BEGIN TRY
    BEGIN TRANSACTION;

    -- Use the same lock order as scripts 01, 03 and 04 to verify one consistent load.
    DECLARE @LockResult int;
    EXEC @LockResult = sys.sp_getapplock
        @Resource = N'NYCGreenTaxiDW.StagingLoad', @LockMode = N'Shared',
        @LockOwner = N'Transaction', @LockTimeout = 10000;
    IF @LockResult < 0
        THROW 51042, 'Could not acquire the staging validation lock.', 1;

    EXEC @LockResult = sys.sp_getapplock
        @Resource = N'NYCGreenTaxiDW.ODSLoad', @LockMode = N'Shared',
        @LockOwner = N'Transaction', @LockTimeout = 10000;
    IF @LockResult < 0
        THROW 51043, 'Could not acquire the ODS validation lock.', 1;

    EXEC @LockResult = sys.sp_getapplock
        @Resource = N'NYCGreenTaxiDW.WarehouseLoad', @LockMode = N'Shared',
        @LockOwner = N'Transaction', @LockTimeout = 10000;
    IF @LockResult < 0
        THROW 51044, 'Could not acquire the warehouse validation lock.', 1;

    -- Reapply the scope to staging so the audit can detect a wrong retained or excluded row.
    SELECT s.source_file, s.source_row_number, p.pickup_datetime, p.pickup_location_id,
           CASE WHEN p.pickup_datetime IS NULL THEN 'INVALID_PICKUP_TIMESTAMP'
                WHEN p.pickup_datetime < @StartDate OR p.pickup_datetime >= @EndDateExclusive
                    THEN 'PICKUP_OUTSIDE_STUDY_PERIOD'
                WHEN NOT EXISTS
                     (
                         SELECT 1 FROM dbo.StgTaxiZone AS z
                         WHERE TRY_CONVERT(int, NULLIF(TRIM(z.LocationID), '')) = p.pickup_location_id
                           AND TRIM(z.Borough) IN ('Bronx', 'Brooklyn', 'Manhattan', 'Queens', 'Staten Island')
                     ) THEN 'PICKUP_ZONE_OUTSIDE_NYC_SCOPE'
           END AS exclusion_reason
    INTO #ExpectedDisposition
    FROM dbo.StgGreenTrip AS s
    CROSS APPLY (VALUES (
        TRY_CONVERT(datetime2(6), NULLIF(TRIM(s.lpep_pickup_datetime), ''), 121),
        TRY_CONVERT(int, NULLIF(TRIM(s.PULocationID), ''))
    )) AS p (pickup_datetime, pickup_location_id);

    SELECT f.source_file, f.source_row_number, f.pickup_datetime, f.dropoff_datetime,
           f.fare_amount, f.total_amount, f.trip_distance, f.is_fare_flagged, f.is_distance_flagged,
           f.is_duration_flagged, f.pickup_month_differs_from_file,
           f.payment_type_key, f.rate_type_key, f.trip_type_key,
           d.calendar_date, t.hour_of_day, pickup.is_nyc AS pickup_is_nyc, dropoff.is_nyc AS dropoff_is_nyc,
           pickup.tlc_location_id AS pickup_location_id, dropoff.tlc_location_id AS dropoff_location_id,
           v.vendor_code, p.payment_code, r.rate_code, tt.trip_type_code,
           CASE WHEN d.date_key IS NULL OR t.time_key IS NULL OR pickup.zone_key IS NULL OR dropoff.zone_key IS NULL
                     OR v.vendor_key IS NULL OR p.payment_type_key IS NULL
                     OR r.rate_type_key IS NULL OR tt.trip_type_key IS NULL THEN 1 ELSE 0 END AS has_missing_dimension
    INTO #FactLinks
    FROM dbo.FactTrip AS f
    LEFT JOIN dbo.DimDate AS d ON d.date_key = f.pickup_date_key
    LEFT JOIN dbo.DimTime AS t ON t.time_key = f.pickup_time_key
    LEFT JOIN dbo.DimZone AS pickup ON pickup.zone_key = f.pickup_zone_key
    LEFT JOIN dbo.DimZone AS dropoff ON dropoff.zone_key = f.dropoff_zone_key
    LEFT JOIN dbo.DimVendor AS v ON v.vendor_key = f.vendor_key
    LEFT JOIN dbo.DimPaymentType AS p ON p.payment_type_key = f.payment_type_key
    LEFT JOIN dbo.DimRateType AS r ON r.rate_type_key = f.rate_type_key
    LEFT JOIN dbo.DimTripType AS tt ON tt.trip_type_key = f.trip_type_key;

    DECLARE @StagedRows bigint = (SELECT COUNT_BIG(*) FROM #ExpectedDisposition);
    DECLARE @OdsRows bigint = (SELECT COUNT_BIG(*) FROM dbo.OdsGreenTrip);
    DECLARE @ExcludedRows bigint = (SELECT COUNT_BIG(*) FROM dbo.OdsTripExclusion);
    DECLARE @FactRows bigint = (SELECT COUNT_BIG(*) FROM dbo.FactTrip);

    INSERT INTO @Checks (check_id, check_name, expected, observed)
    VALUES
        (1, 'Staged trips', 146486, @StagedRows),
        (2, 'Staged taxi zones', 265, (SELECT COUNT_BIG(*) FROM dbo.StgTaxiZone)),
        (3, 'In-period NYC pickups independently counted from staging', 146002,
            (SELECT COUNT_BIG(*) FROM #ExpectedDisposition WHERE exclusion_reason IS NULL)),
        (4, 'ODS retained trips', 146002, @OdsRows),
        (5, 'ODS trip exclusions', 484, @ExcludedRows),
        (6, 'ODS retained trips plus exclusions', @StagedRows, @OdsRows + @ExcludedRows),
        (7, 'ODS date exclusions', 11,
            (SELECT COUNT_BIG(*) FROM dbo.OdsTripExclusion WHERE exclusion_reason = 'PICKUP_OUTSIDE_STUDY_PERIOD')),
        (8, 'ODS pickup-zone exclusions', 473,
            (SELECT COUNT_BIG(*) FROM dbo.OdsTripExclusion WHERE exclusion_reason = 'PICKUP_ZONE_OUTSIDE_NYC_SCOPE')),
        (9, 'ODS taxi zones', 265, (SELECT COUNT_BIG(*) FROM dbo.OdsTaxiZone)),
        (10, 'FactTrip rows', @OdsRows, @FactRows),
        (11, 'Enabled and trusted fact foreign keys', 8,
             (SELECT COUNT_BIG(*) FROM sys.foreign_keys
              WHERE parent_object_id = OBJECT_ID(N'dbo.FactTrip') AND is_disabled = 0 AND is_not_trusted = 0)),
        (12, 'Fact rows with a missing dimension link', 0,
             (SELECT COUNT_BIG(*) FROM #FactLinks WHERE has_missing_dimension = 1)),
        (13, 'Fact rows with a repeated source file and row number', 0,
             (SELECT COALESCE(SUM(repeated.copies - 1), 0)
              FROM (SELECT COUNT_BIG(*) AS copies FROM dbo.FactTrip GROUP BY source_file, source_row_number
                    HAVING COUNT_BIG(*) > 1) AS repeated));

    INSERT INTO @Checks (check_id, check_name, expected, observed)
    SELECT 14, 'Staged rows with a wrong or overlapping ODS disposition', 0, COUNT_BIG(*)
    FROM #ExpectedDisposition AS s
    LEFT JOIN dbo.OdsGreenTrip AS o ON o.source_file = s.source_file AND o.source_row_number = s.source_row_number
    LEFT JOIN dbo.OdsTripExclusion AS e ON e.source_file = s.source_file AND e.source_row_number = s.source_row_number
    WHERE (s.exclusion_reason IS NULL AND
          (o.source_file IS NULL OR e.source_file IS NOT NULL
           OR o.pickup_datetime <> s.pickup_datetime OR o.pickup_location_id <> s.pickup_location_id))
       OR (s.exclusion_reason IS NOT NULL AND
          (e.source_file IS NULL OR o.source_file IS NOT NULL OR e.exclusion_reason <> s.exclusion_reason));

    WITH OdsDifferences AS
    (
        SELECT o.source_file, o.source_row_number, CONVERT(date, o.pickup_datetime) AS pickup_date,
               DATEPART(hour, o.pickup_datetime) AS pickup_hour, o.pickup_location_id, o.dropoff_location_id,
               o.vendor_id, o.payment_type, o.rate_code, o.trip_type, o.pickup_datetime, o.dropoff_datetime,
               o.fare_amount, o.total_amount, o.trip_distance, o.is_fare_flagged, o.is_distance_flagged,
               o.is_duration_flagged, o.pickup_month_differs_from_file
        FROM dbo.OdsGreenTrip AS o
        EXCEPT
        SELECT f.source_file, f.source_row_number, f.calendar_date, f.hour_of_day,
               f.pickup_location_id, f.dropoff_location_id, f.vendor_code, f.payment_code, f.rate_code, f.trip_type_code,
               f.pickup_datetime, f.dropoff_datetime, f.fare_amount, f.total_amount, f.trip_distance,
               f.is_fare_flagged, f.is_distance_flagged, f.is_duration_flagged, f.pickup_month_differs_from_file
        FROM #FactLinks AS f
    )
    INSERT INTO @Checks (check_id, check_name, expected, observed)
    SELECT 15, 'ODS rows missing or changed in the warehouse', 0, COUNT_BIG(*) FROM OdsDifferences;

    INSERT INTO @Checks (check_id, check_name, expected, observed)
    VALUES
        (16, 'Dates in the study calendar', 90, (SELECT COUNT_BIG(*) FROM dbo.DimDate
             WHERE calendar_date >= @StartDate AND calendar_date < @EndDateExclusive)),
        (17, 'Dates outside the study calendar', 0, (SELECT COUNT_BIG(*) FROM dbo.DimDate
             WHERE calendar_date < @StartDate OR calendar_date >= @EndDateExclusive)),
        (18, 'Weekdays in the study calendar', 64, (SELECT COUNT_BIG(*) FROM dbo.DimDate WHERE is_weekday = 1)),
        (19, 'Valid hour members', 24, (SELECT COUNT_BIG(*) FROM dbo.DimTime WHERE hour_of_day BETWEEN 0 AND 23)),
        (20, 'Hours with an incorrect commute-window label', 0, (SELECT COUNT_BIG(*) FROM dbo.DimTime
             WHERE hour_of_day > 23 OR time_period <> CASE WHEN hour_of_day IN (7, 8) THEN 'Morning commute window'
                                                         WHEN hour_of_day IN (16, 17, 18) THEN 'Evening commute window'
                                                         ELSE 'Other hours' END)),
        (21, 'Zone members, including the unspecified member', 266, (SELECT COUNT_BIG(*) FROM dbo.DimZone)),
        (22, 'Vendor members', 4, (SELECT COUNT_BIG(*) FROM dbo.DimVendor)),
        (23, 'Payment type members', 8, (SELECT COUNT_BIG(*) FROM dbo.DimPaymentType)),
        (24, 'Rate type members', 8, (SELECT COUNT_BIG(*) FROM dbo.DimRateType)),
        (25, 'Trip type members', 3, (SELECT COUNT_BIG(*) FROM dbo.DimTripType)),
        (26, 'Fact pickups outside the agreed date or NYC pickup scope', 0,
             (SELECT COUNT_BIG(*) FROM #FactLinks
              WHERE pickup_is_nyc <> 1 OR pickup_datetime < @StartDate OR pickup_datetime >= @EndDateExclusive)),
        (27, 'Qualifying trips retained with non-NYC drop-offs', 1614,
             (SELECT COUNT_BIG(*) FROM #FactLinks WHERE dropoff_is_nyc = 0 AND dropoff_location_id IS NOT NULL)),
        (28, 'Qualifying trips retained with a different source file month', 62,
             (SELECT COUNT_BIG(*) FROM #FactLinks WHERE pickup_month_differs_from_file = 1)),
        (29, 'Missing payment codes mapped to Unknown', 7896,
             (SELECT COUNT_BIG(*) FROM #FactLinks WHERE payment_type_key = 0 AND payment_code IS NULL)),
        (30, 'Missing rate codes mapped to Unknown', 7896,
             (SELECT COUNT_BIG(*) FROM #FactLinks WHERE rate_type_key = 0 AND rate_code IS NULL)),
        (31, 'Missing trip type codes mapped to Unknown', 7919,
             (SELECT COUNT_BIG(*) FROM #FactLinks WHERE trip_type_key = 0 AND trip_type_code IS NULL)),
        (32, 'Negative fares retained', 458, (SELECT COUNT_BIG(*) FROM #FactLinks WHERE fare_amount < 0)),
        (33, 'Zero fares retained', 168, (SELECT COUNT_BIG(*) FROM #FactLinks WHERE fare_amount = 0)),
        (34, 'Positive standard-rate fares eligible before weekday filters', 131206,
             (SELECT COUNT_BIG(*) FROM #FactLinks WHERE rate_code = 1 AND fare_amount > 0)),
        (35, 'Base fare total in dollars', (SELECT COALESCE(SUM(fare_amount), 0) FROM dbo.OdsGreenTrip),
             (SELECT COALESCE(SUM(fare_amount), 0) FROM dbo.FactTrip)),
        (36, 'Total charges in dollars', (SELECT COALESCE(SUM(total_amount), 0) FROM dbo.OdsGreenTrip),
             (SELECT COALESCE(SUM(total_amount), 0) FROM dbo.FactTrip)),
        (37, 'Total recorded trip miles', (SELECT COALESCE(SUM(trip_distance), 0) FROM dbo.OdsGreenTrip),
             (SELECT COALESCE(SUM(trip_distance), 0) FROM dbo.FactTrip));

    COMMIT TRANSACTION;
END TRY
BEGIN CATCH
    IF XACT_STATE() <> 0
        ROLLBACK TRANSACTION;
    THROW;
END CATCH;

SELECT check_id, check_name, expected, observed,
       CASE WHEN expected = observed THEN 'PASS' ELSE 'FAIL' END AS result
FROM @Checks
ORDER BY check_id;

SELECT COUNT(*) AS checks_run,
       SUM(CASE WHEN expected = observed THEN 1 ELSE 0 END) AS passed,
       SUM(CASE WHEN expected = observed THEN 0 ELSE 1 END) AS failed
FROM @Checks;

SELECT DATEFROMPARTS(YEAR(calendar_date), MONTH(calendar_date), 1) AS actual_pickup_month,
       COUNT_BIG(*) AS fact_rows, SUM(fare_amount) AS recorded_base_fare_total
FROM #FactLinks
GROUP BY DATEFROMPARTS(YEAR(calendar_date), MONTH(calendar_date), 1)
ORDER BY actual_pickup_month;

DROP TABLE #ExpectedDisposition, #FactLinks;

IF EXISTS (SELECT 1 FROM @Checks WHERE observed IS NULL OR expected <> observed)
    THROW 51045, 'Warehouse validation failed. Review the checks marked FAIL.', 1;
