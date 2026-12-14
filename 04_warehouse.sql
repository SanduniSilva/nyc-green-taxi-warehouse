-- MGMT 6570 | NYC Green Taxi Trips | January-March 2025
-- Run after 03_ods.sql.
-- sqlcmd -S . -E -C -d NYCGreenTaxiDW -b -W -i "sql scripts\04_warehouse.sql"
-- FactTrip has one row per in-scope ODS record. Pickup date and hour come from the pickup timestamp.
-- DimZone serves both pickup and drop-off. Code labels follow the NYC TLC green taxi data dictionary.

USE [NYCGreenTaxiDW];
GO

SET NOCOUNT ON;
SET XACT_ABORT ON;

IF DB_NAME() <> N'NYCGreenTaxiDW'
    THROW 51030, 'Connect to NYCGreenTaxiDW before loading the warehouse.', 1;
IF OBJECT_ID(N'dbo.OdsGreenTrip', N'U') IS NULL OR OBJECT_ID(N'dbo.OdsTaxiZone', N'U') IS NULL
    THROW 51031, 'Run 03_ods.sql before loading the warehouse.', 1;

DECLARE @StartDate date = '20250101';
DECLARE @EndDateExclusive date = '20250401';
DECLARE @OdsRows bigint, @FactRows bigint;

BEGIN TRY
    BEGIN TRANSACTION;

    DECLARE @LockResult int;
    EXEC @LockResult = sys.sp_getapplock
        @Resource = N'NYCGreenTaxiDW.ODSLoad',
        @LockMode = N'Shared',
        @LockOwner = N'Transaction',
        @LockTimeout = 10000;
    IF @LockResult < 0
        THROW 51032, 'Could not acquire the ODS read lock.', 1;

    EXEC @LockResult = sys.sp_getapplock
        @Resource = N'NYCGreenTaxiDW.WarehouseLoad',
        @LockMode = N'Exclusive',
        @LockOwner = N'Transaction',
        @LockTimeout = 10000;
    IF @LockResult < 0
        THROW 51033, 'Could not acquire the warehouse load lock.', 1;

    SET @OdsRows = (SELECT COUNT_BIG(*) FROM dbo.OdsGreenTrip);
    IF @OdsRows <> 146002 OR (SELECT COUNT_BIG(*) FROM dbo.OdsTaxiZone) <> 265
        THROW 51034, 'The ODS counts differ from the verified study scope. Review 03_ods.sql.', 1;

    IF OBJECT_ID(N'dbo.DimDate', N'U') IS NULL
    BEGIN
        CREATE TABLE dbo.DimDate
        (
            date_key        int NOT NULL CONSTRAINT PK_DimDate PRIMARY KEY,
            calendar_date   date NOT NULL CONSTRAINT UQ_DimDate_CalendarDate UNIQUE,
            calendar_year   smallint NOT NULL,
            calendar_month  tinyint NOT NULL,
            weekday_number  tinyint NOT NULL, -- Monday = 1, Sunday = 7
            day_of_week     varchar(9) NOT NULL,
            is_weekday      bit NOT NULL
        );
    END;

    IF OBJECT_ID(N'dbo.DimTime', N'U') IS NULL
    BEGIN
        CREATE TABLE dbo.DimTime
        (
            time_key     tinyint NOT NULL CONSTRAINT PK_DimTime PRIMARY KEY,
            hour_of_day  tinyint NOT NULL CONSTRAINT UQ_DimTime_Hour UNIQUE,
            time_period  varchar(24) NOT NULL
        );
    END;

    IF OBJECT_ID(N'dbo.DimZone', N'U') IS NULL
    BEGIN
        CREATE TABLE dbo.DimZone
        (
            zone_key         int NOT NULL CONSTRAINT PK_DimZone PRIMARY KEY,
            tlc_location_id  int NULL CONSTRAINT UQ_DimZone_TLCID UNIQUE,
            zone_name        nvarchar(150) NOT NULL,
            borough          nvarchar(100) NOT NULL,
            service_zone     nvarchar(100) NOT NULL,
            is_nyc           bit NOT NULL
        );
    END;

    IF OBJECT_ID(N'dbo.DimVendor', N'U') IS NULL
    BEGIN
        CREATE TABLE dbo.DimVendor
        (
            vendor_key   smallint NOT NULL CONSTRAINT PK_DimVendor PRIMARY KEY,
            vendor_code  int NULL CONSTRAINT UQ_DimVendor_Code UNIQUE,
            vendor_name  nvarchar(100) NOT NULL
        );
    END;

    IF OBJECT_ID(N'dbo.DimPaymentType', N'U') IS NULL
    BEGIN
        CREATE TABLE dbo.DimPaymentType
        (
            payment_type_key  smallint NOT NULL CONSTRAINT PK_DimPaymentType PRIMARY KEY,
            payment_code      int NULL CONSTRAINT UQ_DimPaymentType_Code UNIQUE,
            payment_label     varchar(32) NOT NULL
        );
    END;

    IF OBJECT_ID(N'dbo.DimRateType', N'U') IS NULL
    BEGIN
        CREATE TABLE dbo.DimRateType
        (
            rate_type_key  smallint NOT NULL CONSTRAINT PK_DimRateType PRIMARY KEY,
            rate_code      int NULL CONSTRAINT UQ_DimRateType_Code UNIQUE,
            rate_label     varchar(32) NOT NULL
        );
    END;

    IF OBJECT_ID(N'dbo.DimTripType', N'U') IS NULL
    BEGIN
        CREATE TABLE dbo.DimTripType
        (
            trip_type_key    smallint NOT NULL CONSTRAINT PK_DimTripType PRIMARY KEY,
            trip_type_code   int NULL CONSTRAINT UQ_DimTripType_Code UNIQUE,
            trip_type_label  varchar(32) NOT NULL
        );
    END;

    IF OBJECT_ID(N'dbo.FactTrip', N'U') IS NULL
    BEGIN
        CREATE TABLE dbo.FactTrip
        (
            trip_key                       bigint NOT NULL CONSTRAINT PK_FactTrip PRIMARY KEY,
            source_file                    varchar(64) NOT NULL,
            source_row_number              int NOT NULL,
            pickup_date_key                int NOT NULL,
            pickup_time_key                tinyint NOT NULL,
            pickup_zone_key                int NOT NULL,
            dropoff_zone_key               int NOT NULL,
            vendor_key                     smallint NOT NULL,
            payment_type_key               smallint NOT NULL,
            rate_type_key                  smallint NOT NULL,
            trip_type_key                  smallint NOT NULL,
            pickup_datetime                datetime2(6) NOT NULL,
            dropoff_datetime               datetime2(6) NULL,
            fare_amount                    decimal(12, 2) NULL,
            total_amount                   decimal(12, 2) NULL,
            trip_distance                  decimal(12, 2) NULL,
            is_fare_flagged                bit NOT NULL,
            is_distance_flagged            bit NOT NULL,
            is_duration_flagged            bit NOT NULL,
            pickup_month_differs_from_file bit NOT NULL,
            CONSTRAINT UQ_FactTrip_SourceRow UNIQUE (source_file, source_row_number),
            CONSTRAINT FK_FactTrip_Date FOREIGN KEY (pickup_date_key) REFERENCES dbo.DimDate (date_key),
            CONSTRAINT FK_FactTrip_Time FOREIGN KEY (pickup_time_key) REFERENCES dbo.DimTime (time_key),
            CONSTRAINT FK_FactTrip_PickupZone FOREIGN KEY (pickup_zone_key) REFERENCES dbo.DimZone (zone_key),
            CONSTRAINT FK_FactTrip_DropoffZone FOREIGN KEY (dropoff_zone_key) REFERENCES dbo.DimZone (zone_key),
            CONSTRAINT FK_FactTrip_Vendor FOREIGN KEY (vendor_key) REFERENCES dbo.DimVendor (vendor_key),
            CONSTRAINT FK_FactTrip_PaymentType FOREIGN KEY (payment_type_key)
                REFERENCES dbo.DimPaymentType (payment_type_key),
            CONSTRAINT FK_FactTrip_RateType FOREIGN KEY (rate_type_key) REFERENCES dbo.DimRateType (rate_type_key),
            CONSTRAINT FK_FactTrip_TripType FOREIGN KEY (trip_type_key) REFERENCES dbo.DimTripType (trip_type_key)
        );
    END;

    -- Refresh dependent rows before replacing the dimension members.
    DELETE FROM dbo.FactTrip;
    DELETE FROM dbo.DimDate;
    DELETE FROM dbo.DimTime;
    DELETE FROM dbo.DimZone;
    DELETE FROM dbo.DimVendor;
    DELETE FROM dbo.DimPaymentType;
    DELETE FROM dbo.DimRateType;
    DELETE FROM dbo.DimTripType;

    WITH StudyDates AS
    (
        SELECT @StartDate AS calendar_date
        UNION ALL
        SELECT DATEADD(day, 1, calendar_date)
        FROM StudyDates
        WHERE DATEADD(day, 1, calendar_date) < @EndDateExclusive
    )
    INSERT INTO dbo.DimDate
        (date_key, calendar_date, calendar_year, calendar_month, weekday_number, day_of_week, is_weekday)
    SELECT CONVERT(int, CONVERT(char(8), d.calendar_date, 112)), d.calendar_date,
           YEAR(d.calendar_date), MONTH(d.calendar_date), w.weekday_number,
           CHOOSE(w.weekday_number, 'Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday', 'Sunday'),
           CASE WHEN w.weekday_number <= 5 THEN 1 ELSE 0 END
    FROM StudyDates AS d
    CROSS APPLY (VALUES ((DATEDIFF(day, CONVERT(date, '19000101'), d.calendar_date) % 7) + 1)) AS w (weekday_number)
    OPTION (MAXRECURSION 366);

    -- The date dimension supplies weekday status. These labels describe hours only.
    INSERT INTO dbo.DimTime (time_key, hour_of_day, time_period)
    SELECT h.hour_of_day, h.hour_of_day,
           CASE WHEN h.hour_of_day IN (7, 8) THEN 'Morning commute window'
                WHEN h.hour_of_day IN (16, 17, 18) THEN 'Evening commute window'
                ELSE 'Other hours' END
    FROM (VALUES (0), (1), (2), (3), (4), (5), (6), (7), (8), (9), (10), (11),
                 (12), (13), (14), (15), (16), (17), (18), (19), (20), (21), (22), (23)) AS h (hour_of_day);

    INSERT INTO dbo.DimZone (zone_key, tlc_location_id, zone_name, borough, service_zone, is_nyc)
    SELECT ROW_NUMBER() OVER (ORDER BY location_id), location_id, zone_name, borough, service_zone, is_nyc
    FROM dbo.OdsTaxiZone;

    -- In zone and code dimensions, key 0 marks a missing source value.
    -- TLC's coded unknowns have their own rows.
    INSERT INTO dbo.DimZone (zone_key, tlc_location_id, zone_name, borough, service_zone, is_nyc)
    VALUES (0, NULL, N'Unspecified zone', N'Unknown', N'Unknown', 0);

    INSERT INTO dbo.DimVendor (vendor_key, vendor_code, vendor_name)
    VALUES (0, NULL, N'Unknown (missing code)'),
           (1, 1, N'Creative Mobile Technologies, LLC'),
           (2, 2, N'Curb Mobility, LLC'),
           (3, 6, N'Myle Technologies Inc');

    INSERT INTO dbo.DimPaymentType (payment_type_key, payment_code, payment_label)
    VALUES (0, NULL, 'Unknown (missing code)'), (1, 0, 'Flex Fare'),
           (2, 1, 'Credit card'), (3, 2, 'Cash'), (4, 3, 'No charge'),
           (5, 4, 'Dispute'), (6, 5, 'Unknown (TLC code 5)'), (7, 6, 'Voided trip');

    INSERT INTO dbo.DimRateType (rate_type_key, rate_code, rate_label)
    VALUES (0, NULL, 'Unknown (missing code)'), (1, 1, 'Standard rate'),
           (2, 2, 'JFK'), (3, 3, 'Newark'), (4, 4, 'Nassau or Westchester'),
           (5, 5, 'Negotiated fare'), (6, 6, 'Group ride'), (7, 99, 'Unknown (TLC code 99)');

    INSERT INTO dbo.DimTripType (trip_type_key, trip_type_code, trip_type_label)
    VALUES (0, NULL, 'Unknown (missing code)'), (1, 1, 'Street-hail'), (2, 2, 'Dispatch');

    -- Preserve observed fares and exceptions. Apply fare eligibility in the analysis script.
    INSERT INTO dbo.FactTrip
    (
        trip_key, source_file, source_row_number, pickup_date_key, pickup_time_key,
        pickup_zone_key, dropoff_zone_key, vendor_key, payment_type_key, rate_type_key, trip_type_key,
        pickup_datetime, dropoff_datetime, fare_amount, total_amount, trip_distance,
        is_fare_flagged, is_distance_flagged, is_duration_flagged, pickup_month_differs_from_file
    )
    SELECT ROW_NUMBER() OVER (ORDER BY trip.source_file, trip.source_row_number),
           trip.source_file, trip.source_row_number, d.date_key, t.time_key, pickup.zone_key,
           CASE WHEN trip.dropoff_location_id IS NULL THEN 0 ELSE dropoff.zone_key END,
           CASE WHEN trip.vendor_id IS NULL THEN 0 ELSE v.vendor_key END,
           CASE WHEN trip.payment_type IS NULL THEN 0 ELSE p.payment_type_key END,
           CASE WHEN trip.rate_code IS NULL THEN 0 ELSE r.rate_type_key END,
           CASE WHEN trip.trip_type IS NULL THEN 0 ELSE tt.trip_type_key END,
           trip.pickup_datetime, trip.dropoff_datetime, trip.fare_amount, trip.total_amount, trip.trip_distance,
           trip.is_fare_flagged, trip.is_distance_flagged, trip.is_duration_flagged, trip.pickup_month_differs_from_file
    FROM dbo.OdsGreenTrip AS trip
    LEFT JOIN dbo.DimDate AS d ON d.calendar_date = CONVERT(date, trip.pickup_datetime)
    LEFT JOIN dbo.DimTime AS t ON t.hour_of_day = DATEPART(hour, trip.pickup_datetime)
    LEFT JOIN dbo.DimZone AS pickup ON pickup.tlc_location_id = trip.pickup_location_id AND pickup.is_nyc = 1
    LEFT JOIN dbo.DimZone AS dropoff ON dropoff.tlc_location_id = trip.dropoff_location_id
    LEFT JOIN dbo.DimVendor AS v ON v.vendor_code = trip.vendor_id
    LEFT JOIN dbo.DimPaymentType AS p ON p.payment_code = trip.payment_type
    LEFT JOIN dbo.DimRateType AS r ON r.rate_code = trip.rate_code
    LEFT JOIN dbo.DimTripType AS tt ON tt.trip_type_code = trip.trip_type;
    SET @FactRows = ROWCOUNT_BIG();

    IF @FactRows <> @OdsRows
       OR (SELECT COUNT_BIG(*) FROM dbo.DimDate) <> DATEDIFF(day, @StartDate, @EndDateExclusive)
       OR (SELECT COUNT_BIG(*) FROM dbo.DimTime) <> 24
       OR (SELECT COUNT_BIG(*) FROM dbo.DimZone) <> 266
        THROW 51035, 'Warehouse row counts failed reconciliation. The load was rolled back.', 1;

    COMMIT TRANSACTION;
END TRY
BEGIN CATCH
    IF XACT_STATE() <> 0
        ROLLBACK TRANSACTION;
    THROW;
END CATCH;

SELECT @OdsRows AS ods_trip_rows, @FactRows AS fact_trip_rows;

SELECT 'DimDate' AS dimension_name, COUNT_BIG(*) AS dimension_rows FROM dbo.DimDate
UNION ALL SELECT 'DimTime', COUNT_BIG(*) FROM dbo.DimTime
UNION ALL SELECT 'DimZone', COUNT_BIG(*) FROM dbo.DimZone
UNION ALL SELECT 'DimVendor', COUNT_BIG(*) FROM dbo.DimVendor
UNION ALL SELECT 'DimPaymentType', COUNT_BIG(*) FROM dbo.DimPaymentType
UNION ALL SELECT 'DimRateType', COUNT_BIG(*) FROM dbo.DimRateType
UNION ALL SELECT 'DimTripType', COUNT_BIG(*) FROM dbo.DimTripType;
