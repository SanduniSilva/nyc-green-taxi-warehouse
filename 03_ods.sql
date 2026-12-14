-- MGMT 6570 | NYC Green Taxi Trips | January-March 2025
-- Run after 01_staging.sql and review the results of 02_data_quality.sql.
-- sqlcmd -S . -E -C -d NYCGreenTaxiDW -b -W -i "sql scripts\03_ods.sql"
-- OdsGreenTrip contains one row per staged trip whose pickup was in scope.
-- OdsTripExclusion records the disposition of every trip outside that scope.
-- Scope is January-March 2025 by pickup timestamp and the five NYC boroughs by pickup zone.
-- Drop-off zone, source month differences, and fare, distance and duration flags stay available for analysis.

USE [NYCGreenTaxiDW];
GO

SET NOCOUNT ON;
SET XACT_ABORT ON;

IF DB_NAME() <> N'NYCGreenTaxiDW'
    THROW 51020, 'Connect to NYCGreenTaxiDW before running the ODS load.', 1;
IF OBJECT_ID(N'dbo.StgGreenTrip', N'U') IS NULL OR OBJECT_ID(N'dbo.StgTaxiZone', N'U') IS NULL
    THROW 51021, 'Run the staging script before loading the ODS.', 1;

DECLARE @StartDate date = '20250101';
DECLARE @EndDateExclusive date = '20250401';
DECLARE @DistanceReviewMiles decimal(9, 2) = 100.00;
DECLARE @DurationReviewMicroseconds bigint = 10800000000; -- 180 minutes
DECLARE @LoadedTrips bigint, @ExcludedTrips bigint, @LoadedZones bigint;

BEGIN TRY
    BEGIN TRANSACTION;

    DECLARE @LockResult int;
    EXEC @LockResult = sys.sp_getapplock
        @Resource = N'NYCGreenTaxiDW.StagingLoad',
        @LockMode = N'Shared',
        @LockOwner = N'Transaction',
        @LockTimeout = 10000;
    IF @LockResult < 0
        THROW 51022, 'Could not acquire the staging read lock.', 1;

    EXEC @LockResult = sys.sp_getapplock
        @Resource = N'NYCGreenTaxiDW.ODSLoad',
        @LockMode = N'Exclusive',
        @LockOwner = N'Transaction',
        @LockTimeout = 10000;
    IF @LockResult < 0
        THROW 51023, 'Could not acquire the ODS load lock.', 1;

    IF OBJECT_ID(N'dbo.OdsTaxiZone', N'U') IS NULL
    BEGIN
        CREATE TABLE dbo.OdsTaxiZone
        (
            location_id   int NOT NULL CONSTRAINT PK_OdsTaxiZone PRIMARY KEY,
            borough       nvarchar(100) NOT NULL,
            zone_name     nvarchar(150) NOT NULL,
            service_zone  nvarchar(100) NOT NULL,
            is_nyc        bit NOT NULL
        );
    END;

    IF OBJECT_ID(N'dbo.OdsGreenTrip', N'U') IS NULL
    BEGIN
        CREATE TABLE dbo.OdsGreenTrip
        (
            source_file                   varchar(64) NOT NULL,
            source_row_number             int NOT NULL,
            vendor_id                     int NULL,
            pickup_datetime               datetime2(6) NOT NULL,
            dropoff_datetime              datetime2(6) NULL,
            store_and_fwd_flag            char(1) NULL,
            rate_code                     int NULL,
            pickup_location_id            int NOT NULL,
            dropoff_location_id           int NULL,
            passenger_count               int NULL,
            trip_distance                 decimal(12, 2) NULL,
            fare_amount                   decimal(12, 2) NULL,
            extra                         decimal(12, 2) NULL,
            mta_tax                       decimal(12, 2) NULL,
            tip_amount                    decimal(12, 2) NULL,
            tolls_amount                  decimal(12, 2) NULL,
            improvement_surcharge         decimal(12, 2) NULL,
            total_amount                  decimal(12, 2) NULL,
            payment_type                  int NULL,
            trip_type                     int NULL,
            congestion_surcharge          decimal(12, 2) NULL,
            cbd_congestion_fee            decimal(12, 2) NULL,
            is_fare_flagged               bit NOT NULL,
            is_distance_flagged           bit NOT NULL,
            is_duration_flagged           bit NOT NULL,
            pickup_month_differs_from_file bit NOT NULL,
            CONSTRAINT PK_OdsGreenTrip PRIMARY KEY (source_file, source_row_number),
            CONSTRAINT FK_OdsGreenTrip_PickupZone FOREIGN KEY (pickup_location_id)
                REFERENCES dbo.OdsTaxiZone (location_id),
            CONSTRAINT FK_OdsGreenTrip_DropoffZone FOREIGN KEY (dropoff_location_id)
                REFERENCES dbo.OdsTaxiZone (location_id)
        );
    END;

    IF OBJECT_ID(N'dbo.OdsTripExclusion', N'U') IS NULL
    BEGIN
        CREATE TABLE dbo.OdsTripExclusion
        (
            source_file        varchar(64) NOT NULL,
            source_row_number  int NOT NULL,
            pickup_datetime    datetime2(6) NULL,
            pickup_location_id int NULL,
            exclusion_reason   varchar(40) NOT NULL,
            CONSTRAINT PK_OdsTripExclusion PRIMARY KEY (source_file, source_row_number)
        );
    END;

    DELETE FROM dbo.OdsTripExclusion;
    DELETE FROM dbo.OdsGreenTrip;
    DELETE FROM dbo.OdsTaxiZone;

    -- Keep the full lookup, including places that can only appear as drop-offs.
    INSERT INTO dbo.OdsTaxiZone (location_id, borough, zone_name, service_zone, is_nyc)
    SELECT TRY_CONVERT(int, NULLIF(TRIM(LocationID), '')),
           NULLIF(TRIM(Borough), ''), NULLIF(TRIM(Zone), ''), NULLIF(TRIM(service_zone), ''),
           CASE WHEN TRIM(Borough) IN ('Bronx', 'Brooklyn', 'Manhattan', 'Queens', 'Staten Island')
                THEN 1 ELSE 0 END
    FROM dbo.StgTaxiZone;
    SET @LoadedZones = ROWCOUNT_BIG();

    DROP TABLE IF EXISTS #TripDisposition;
    CREATE TABLE #TripDisposition
    (
        source_file        varchar(64) COLLATE DATABASE_DEFAULT NOT NULL,
        source_row_number  int NOT NULL,
        pickup_datetime    datetime2(6) NULL,
        pickup_location_id int NULL,
        exclusion_reason   varchar(40) NULL,
        PRIMARY KEY (source_file, source_row_number)
    );

    -- Assign one reason per excluded trip. Apply the date rule before the zone rule.
    INSERT INTO #TripDisposition
        (source_file, source_row_number, pickup_datetime, pickup_location_id, exclusion_reason)
    SELECT trip.source_file, trip.source_row_number, pickup.pickup_datetime, pickup.pickup_location_id,
           CASE WHEN pickup.pickup_datetime IS NULL THEN 'INVALID_PICKUP_TIMESTAMP'
                WHEN pickup.pickup_datetime < @StartDate OR pickup.pickup_datetime >= @EndDateExclusive
                    THEN 'PICKUP_OUTSIDE_STUDY_PERIOD'
                WHEN zone.location_id IS NULL OR zone.is_nyc = 0 THEN 'PICKUP_ZONE_OUTSIDE_NYC_SCOPE'
           END
    FROM dbo.StgGreenTrip AS trip
    CROSS APPLY (VALUES (
        TRY_CONVERT(datetime2(6), NULLIF(TRIM(trip.lpep_pickup_datetime), ''), 121),
        TRY_CONVERT(int, NULLIF(TRIM(trip.PULocationID), ''))
    )) AS pickup (pickup_datetime, pickup_location_id)
    LEFT JOIN dbo.OdsTaxiZone AS zone ON zone.location_id = pickup.pickup_location_id;

    INSERT INTO dbo.OdsTripExclusion
        (source_file, source_row_number, pickup_datetime, pickup_location_id, exclusion_reason)
    SELECT source_file, source_row_number, pickup_datetime, pickup_location_id, exclusion_reason
    FROM #TripDisposition
    WHERE exclusion_reason IS NOT NULL;
    SET @ExcludedTrips = ROWCOUNT_BIG();

    -- Currency is stored to cents. Zero and negative amounts retain their sign and value.
    -- Blank category codes and fees remain NULL. The empty ehail_fee stays in staging.
    INSERT INTO dbo.OdsGreenTrip
    (
        source_file, source_row_number, vendor_id, pickup_datetime, dropoff_datetime,
        store_and_fwd_flag, rate_code, pickup_location_id, dropoff_location_id, passenger_count,
        trip_distance, fare_amount, extra, mta_tax, tip_amount, tolls_amount, improvement_surcharge,
        total_amount, payment_type, trip_type, congestion_surcharge, cbd_congestion_fee,
        is_fare_flagged, is_distance_flagged, is_duration_flagged, pickup_month_differs_from_file
    )
    SELECT trip.source_file, trip.source_row_number,
           TRY_CONVERT(int, NULLIF(TRIM(trip.VendorID), '')), disposition.pickup_datetime, typed.dropoff_datetime,
           NULLIF(TRIM(trip.store_and_fwd_flag), ''), TRY_CONVERT(int, NULLIF(TRIM(trip.RatecodeID), '')),
           disposition.pickup_location_id, TRY_CONVERT(int, NULLIF(TRIM(trip.DOLocationID), '')),
           TRY_CONVERT(int, NULLIF(TRIM(trip.passenger_count), '')),
           typed.trip_distance, typed.fare_amount,
           TRY_CONVERT(decimal(12, 2), NULLIF(TRIM(trip.extra), '')),
           TRY_CONVERT(decimal(12, 2), NULLIF(TRIM(trip.mta_tax), '')),
           TRY_CONVERT(decimal(12, 2), NULLIF(TRIM(trip.tip_amount), '')),
           TRY_CONVERT(decimal(12, 2), NULLIF(TRIM(trip.tolls_amount), '')),
           TRY_CONVERT(decimal(12, 2), NULLIF(TRIM(trip.improvement_surcharge), '')),
           TRY_CONVERT(decimal(12, 2), NULLIF(TRIM(trip.total_amount), '')),
           TRY_CONVERT(int, NULLIF(TRIM(trip.payment_type), '')), TRY_CONVERT(int, NULLIF(TRIM(trip.trip_type), '')),
           TRY_CONVERT(decimal(12, 2), NULLIF(TRIM(trip.congestion_surcharge), '')),
           TRY_CONVERT(decimal(12, 2), NULLIF(TRIM(trip.cbd_congestion_fee), '')),
           CASE WHEN typed.fare_amount IS NULL OR typed.fare_amount <= 0 THEN 1 ELSE 0 END,
           CASE WHEN typed.trip_distance IS NULL OR typed.trip_distance <= 0
                     OR typed.trip_distance > @DistanceReviewMiles THEN 1 ELSE 0 END,
           CASE WHEN typed.dropoff_datetime IS NULL OR typed.dropoff_datetime <= disposition.pickup_datetime
                     OR DATEDIFF_BIG(microsecond, disposition.pickup_datetime, typed.dropoff_datetime)
                        > @DurationReviewMicroseconds THEN 1 ELSE 0 END,
           CASE WHEN typed.source_month <> DATEFROMPARTS(YEAR(disposition.pickup_datetime),
                                                        MONTH(disposition.pickup_datetime), 1)
                THEN 1 ELSE 0 END
    FROM dbo.StgGreenTrip AS trip
    JOIN #TripDisposition AS disposition ON disposition.source_file = trip.source_file
        AND disposition.source_row_number = trip.source_row_number
    CROSS APPLY (VALUES (
        TRY_CONVERT(datetime2(6), NULLIF(TRIM(trip.lpep_dropoff_datetime), ''), 121),
        TRY_CONVERT(decimal(12, 2), NULLIF(TRIM(trip.trip_distance), '')),
        TRY_CONVERT(decimal(12, 2), NULLIF(TRIM(trip.fare_amount), '')),
        TRY_CONVERT(date, SUBSTRING(trip.source_file, LEN('green_tripdata_') + 1, 7) + '-01', 23)
    )) AS typed (dropoff_datetime, trip_distance, fare_amount, source_month)
    WHERE disposition.exclusion_reason IS NULL;
    SET @LoadedTrips = ROWCOUNT_BIG();

    DECLARE @DateExclusions bigint = (
        SELECT COUNT_BIG(*) FROM dbo.OdsTripExclusion
        WHERE exclusion_reason IN ('INVALID_PICKUP_TIMESTAMP', 'PICKUP_OUTSIDE_STUDY_PERIOD')
    );
    DECLARE @ZoneExclusions bigint = (
        SELECT COUNT_BIG(*) FROM dbo.OdsTripExclusion
        WHERE exclusion_reason = 'PICKUP_ZONE_OUTSIDE_NYC_SCOPE'
    );

    IF @LoadedTrips + @ExcludedTrips <> (SELECT COUNT_BIG(*) FROM dbo.StgGreenTrip)
       OR @LoadedTrips <> 146002 OR @ExcludedTrips <> 484 OR @LoadedZones <> 265
       OR @DateExclusions <> 11 OR @ZoneExclusions <> 473
        THROW 51024, 'ODS row counts did not reconcile with the January-March 2025 staging data.', 1;

    SELECT @LoadedTrips + @ExcludedTrips AS staged_trips, @LoadedTrips AS ods_trips,
           @ExcludedTrips AS excluded_trips, @LoadedZones AS ods_taxi_zones;

    SELECT exclusion_reason, COUNT_BIG(*) AS excluded_trips
    FROM dbo.OdsTripExclusion
    GROUP BY exclusion_reason
    ORDER BY exclusion_reason;

    COMMIT TRANSACTION;
END TRY
BEGIN CATCH
    IF XACT_STATE() <> 0
        ROLLBACK TRANSACTION;
    THROW;
END CATCH;

DROP TABLE #TripDisposition;
