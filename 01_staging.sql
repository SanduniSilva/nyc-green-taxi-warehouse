-- MGMT 6570 | NYC Green Taxi Trips | January-March 2025
-- Run with sqlcmd or with SQLCMD Mode enabled in SSMS. Update ProjectDir if moved.
-- From Final project: sqlcmd -S . -E -C -d tempdb -b -i "sql scripts\01_staging.sql"
-- Input layout under data\2025_Jan-Mar: put the four original files in raw\,
-- then run prepare_staging_csv.py with Python and PyArrow to create trip CSVs in csv\.
-- Stage all 146,486 trip records and all 265 zone rows for traceability.
-- Keep all 21 source trip fields as text. Script 03 applies the agreed pickup date and borough filters.
-- A staging reload commits only after the source counts and trip row numbers match.

:On Error exit
:setvar ProjectDir "C:\Data\Project\Final project"

USE [tempdb];
GO

IF DB_ID(N'NYCGreenTaxiDW') IS NULL
BEGIN
    CREATE DATABASE [NYCGreenTaxiDW]
    ON PRIMARY
    (
        NAME = N'NYCGreenTaxiDW',
        FILENAME = N'$(ProjectDir)\data\2025_Jan-Mar\NYCGreenTaxiDW.mdf'
    )
    LOG ON
    (
        NAME = N'NYCGreenTaxiDW_Log',
        FILENAME = N'$(ProjectDir)\data\2025_Jan-Mar\NYCGreenTaxiDW_Log.ldf'
    );
END;
GO

USE [NYCGreenTaxiDW];
GO

SET NOCOUNT ON;
SET XACT_ABORT ON;

IF DB_NAME() <> N'NYCGreenTaxiDW'
    THROW 51000, 'Connect to NYCGreenTaxiDW before loading staging.', 1;

BEGIN TRY
    BEGIN TRANSACTION;

    DECLARE @LockResult int;
    EXEC @LockResult = sys.sp_getapplock
        @Resource = N'NYCGreenTaxiDW.StagingLoad',
        @LockMode = N'Exclusive',
        @LockOwner = N'Transaction',
        @LockTimeout = 10000;
    IF @LockResult < 0
        THROW 51001, 'Could not acquire the staging load lock.', 1;

    IF OBJECT_ID(N'dbo.StgGreenTrip', N'U') IS NULL
    BEGIN
        CREATE TABLE dbo.StgGreenTrip
        (
            source_file            varchar(64) NOT NULL,
            source_row_number      int NOT NULL,
            VendorID               varchar(64) NULL,
            lpep_pickup_datetime   varchar(64) NULL,
            lpep_dropoff_datetime  varchar(64) NULL,
            store_and_fwd_flag     varchar(64) NULL,
            RatecodeID             varchar(64) NULL,
            PULocationID           varchar(64) NULL,
            DOLocationID           varchar(64) NULL,
            passenger_count        varchar(64) NULL,
            trip_distance          varchar(64) NULL,
            fare_amount            varchar(64) NULL,
            extra                  varchar(64) NULL,
            mta_tax                varchar(64) NULL,
            tip_amount             varchar(64) NULL,
            tolls_amount           varchar(64) NULL,
            ehail_fee              varchar(64) NULL,
            improvement_surcharge  varchar(64) NULL,
            total_amount           varchar(64) NULL,
            payment_type           varchar(64) NULL,
            trip_type              varchar(64) NULL,
            congestion_surcharge   varchar(64) NULL,
            cbd_congestion_fee     varchar(64) NULL,
            CONSTRAINT PK_StgGreenTrip PRIMARY KEY (source_file, source_row_number)
        );
    END;

    IF OBJECT_ID(N'dbo.StgTaxiZone', N'U') IS NULL
    BEGIN
        CREATE TABLE dbo.StgTaxiZone
        (
            LocationID    varchar(64) NULL,
            Borough       nvarchar(100) NULL,
            Zone          nvarchar(150) NULL,
            service_zone  nvarchar(100) NULL
        );
    END;

    DELETE FROM dbo.StgGreenTrip;
    DELETE FROM dbo.StgTaxiZone;

    BULK INSERT dbo.StgGreenTrip
    FROM '$(ProjectDir)\data\2025_Jan-Mar\csv\green_tripdata_2025-01.csv'
    WITH (FORMAT = 'CSV', FIRSTROW = 2, CODEPAGE = '65001',
          ROWTERMINATOR = '0x0a', KEEPNULLS, MAXERRORS = 0, TABLOCK);

    BULK INSERT dbo.StgGreenTrip
    FROM '$(ProjectDir)\data\2025_Jan-Mar\csv\green_tripdata_2025-02.csv'
    WITH (FORMAT = 'CSV', FIRSTROW = 2, CODEPAGE = '65001',
          ROWTERMINATOR = '0x0a', KEEPNULLS, MAXERRORS = 0, TABLOCK);

    BULK INSERT dbo.StgGreenTrip
    FROM '$(ProjectDir)\data\2025_Jan-Mar\csv\green_tripdata_2025-03.csv'
    WITH (FORMAT = 'CSV', FIRSTROW = 2, CODEPAGE = '65001',
          ROWTERMINATOR = '0x0a', KEEPNULLS, MAXERRORS = 0, TABLOCK);

    BULK INSERT dbo.StgTaxiZone
    FROM '$(ProjectDir)\data\2025_Jan-Mar\raw\taxi_zone_lookup.csv'
    WITH (FORMAT = 'CSV', FIRSTROW = 2, CODEPAGE = '65001',
          ROWTERMINATOR = '0x0d0a', KEEPNULLS, MAXERRORS = 0, TABLOCK);

    DECLARE @ExpectedTrips table
    (
        source_file varchar(64) PRIMARY KEY,
        expected_rows int NOT NULL
    );
    INSERT INTO @ExpectedTrips (source_file, expected_rows)
    VALUES ('green_tripdata_2025-01.parquet', 48326),
           ('green_tripdata_2025-02.parquet', 46621),
           ('green_tripdata_2025-03.parquet', 51539);

    DECLARE @LoadedTrips table
    (
        source_file varchar(64) PRIMARY KEY,
        loaded_rows bigint NOT NULL,
        first_source_row int NOT NULL,
        last_source_row int NOT NULL
    );
    INSERT INTO @LoadedTrips (source_file, loaded_rows, first_source_row, last_source_row)
    SELECT source_file, COUNT_BIG(*), MIN(source_row_number), MAX(source_row_number)
    FROM dbo.StgGreenTrip
    GROUP BY source_file;

    IF EXISTS
    (
        SELECT 1
        FROM @ExpectedTrips AS expected
        FULL JOIN @LoadedTrips AS loaded ON loaded.source_file = expected.source_file
        WHERE expected.source_file IS NULL OR loaded.source_file IS NULL
           OR loaded.loaded_rows <> expected.expected_rows
           OR loaded.first_source_row <> 1
           OR loaded.last_source_row <> expected.expected_rows
    )
        THROW 51002, 'Staging trip counts or source row numbers did not match the expected files.', 1;

    DECLARE @LoadedZones bigint = (SELECT COUNT_BIG(*) FROM dbo.StgTaxiZone);
    IF @LoadedZones <> 265
        THROW 51003, 'Expected 265 staging rows in the taxi zone lookup.', 1;

    COMMIT TRANSACTION;
END TRY
BEGIN CATCH
    IF XACT_STATE() <> 0
        ROLLBACK TRANSACTION;
    THROW;
END CATCH;

SELECT expected.source_file, expected.expected_rows, loaded.loaded_rows
FROM @ExpectedTrips AS expected
JOIN @LoadedTrips AS loaded ON loaded.source_file = expected.source_file
ORDER BY expected.source_file;

SELECT 'StgGreenTrip' AS staging_table, SUM(expected_rows) AS expected_rows,
       (SELECT SUM(loaded_rows) FROM @LoadedTrips) AS loaded_rows
FROM @ExpectedTrips
UNION ALL
SELECT 'StgTaxiZone', 265, @LoadedZones;
