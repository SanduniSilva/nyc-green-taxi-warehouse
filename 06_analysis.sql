-- MGMT 6570 | NYC Green Taxi Trips | January-March 2025
-- Run after 05_validation.sql. Uses the validated warehouse and returns chart-ready summaries.
-- sqlcmd -S . -E -C -d NYCGreenTaxiDW -b -W -w 300 -i "sql scripts\06_analysis.sql"
-- The hypothesis compares pickup-zone shares during weekday commute windows and other weekday hours.
-- A weekday is Monday through Friday. Commute windows use NYC pickup hours 07-08 and 16-18.
-- The primary fare measure uses positive standard-rate base fares. A sensitivity check includes standard-rate zeros.

USE [NYCGreenTaxiDW];
GO

SET NOCOUNT ON;
SET XACT_ABORT ON;

IF DB_NAME() <> N'NYCGreenTaxiDW'
    THROW 51050, 'Connect to NYCGreenTaxiDW before running analysis.', 1;
IF OBJECT_ID(N'dbo.FactTrip', N'U') IS NULL
    THROW 51051, 'Run the warehouse build and validation before running analysis.', 1;

DECLARE @Weekdays int, @WeekendDays int, @CommuteHoursPerWeekday int;
DECLARE @MinimumFaresPerZonePeriod int = 30;
DECLARE @ChartZones int = 10;

DROP TABLE IF EXISTS #AnalysisTrips, #ZoneLabels, #LikelyReversals, #ZoneMix, #FareComparison;

BEGIN TRY
    BEGIN TRANSACTION;

    DECLARE @LockResult int;
    EXEC @LockResult = sys.sp_getapplock
        @Resource = N'NYCGreenTaxiDW.WarehouseLoad', @LockMode = N'Shared',
        @LockOwner = N'Transaction', @LockTimeout = 10000;
    IF @LockResult < 0
        THROW 51052, 'Could not acquire the warehouse analysis lock.', 1;

    SELECT @Weekdays = SUM(CONVERT(int, is_weekday)), @WeekendDays = SUM(1 - CONVERT(int, is_weekday))
    FROM dbo.DimDate;

    SELECT @CommuteHoursPerWeekday = COUNT(*)
    FROM dbo.DimTime
    WHERE time_period IN ('Morning commute window', 'Evening commute window');

    SELECT zone_key, tlc_location_id, zone_name, borough
    INTO #ZoneLabels
    FROM dbo.DimZone;

    SELECT f.trip_key, f.pickup_zone_key, f.dropoff_zone_key, f.vendor_key,
           f.pickup_datetime, f.dropoff_datetime, f.fare_amount, f.total_amount, f.trip_distance,
           f.is_distance_flagged, DATEFROMPARTS(d.calendar_year, d.calendar_month, 1) AS pickup_month,
           d.is_weekday, t.hour_of_day, t.time_period, r.rate_code,
           CASE WHEN t.time_period IN ('Morning commute window', 'Evening commute window')
                THEN 1 ELSE 0 END AS is_commute_hour
    INTO #AnalysisTrips
    FROM dbo.FactTrip AS f
    JOIN dbo.DimDate AS d ON d.date_key = f.pickup_date_key
    JOIN dbo.DimTime AS t ON t.time_key = f.pickup_time_key
    JOIN dbo.DimZone AS z ON z.zone_key = f.pickup_zone_key AND z.is_nyc = 1
    JOIN dbo.DimRateType AS r ON r.rate_type_key = f.rate_type_key;

    IF (SELECT COUNT_BIG(*) FROM #AnalysisTrips) <> 146002
       OR COALESCE(@Weekdays, 0) <> 64 OR COALESCE(@WeekendDays, 0) <> 26 OR @CommuteHoursPerWeekday <> 5
        THROW 51053, 'Analysis counts do not match the validated study population.', 1;

    COMMIT TRANSACTION;
END TRY
BEGIN CATCH
    IF XACT_STATE() <> 0
        ROLLBACK TRANSACTION;
    THROW;
END CATCH;

-- Keep the negative side of an unambiguous opposite-charge pair as a sensitivity flag.
-- Matching fields are vendor, timestamps, zones, distance, base fare magnitude and total charge magnitude.
SELECT MAX(CASE WHEN fare_amount < 0 THEN trip_key ELSE 0 END) AS trip_key
INTO #LikelyReversals
FROM #AnalysisTrips
WHERE ((fare_amount < 0 AND total_amount < 0) OR (fare_amount > 0 AND total_amount > 0))
  AND vendor_key <> 0 AND dropoff_zone_key <> 0 AND dropoff_datetime IS NOT NULL AND trip_distance IS NOT NULL
GROUP BY vendor_key, pickup_datetime, dropoff_datetime, pickup_zone_key, dropoff_zone_key, trip_distance,
         ABS(fare_amount), ABS(total_amount)
HAVING COUNT_BIG(*) = 2 AND SUM(CASE WHEN fare_amount < 0 THEN 1 ELSE 0 END) = 1;

WITH ZoneCounts AS
(
    SELECT a.pickup_month, a.pickup_zone_key,
           SUM(CASE WHEN a.is_commute_hour = 1 THEN CAST(1 AS bigint) ELSE 0 END) AS commute_trips,
           SUM(CASE WHEN a.is_commute_hour = 0 THEN CAST(1 AS bigint) ELSE 0 END) AS other_trips,
           SUM(CASE WHEN a.is_commute_hour = 1 AND m.trip_key IS NULL THEN CAST(1 AS bigint) ELSE 0 END)
               AS commute_without_reversals,
           SUM(CASE WHEN a.is_commute_hour = 0 AND m.trip_key IS NULL THEN CAST(1 AS bigint) ELSE 0 END)
               AS other_without_reversals
    FROM #AnalysisTrips AS a
    LEFT JOIN #LikelyReversals AS m ON m.trip_key = a.trip_key
    WHERE a.is_weekday = 1
    GROUP BY GROUPING SETS ((a.pickup_zone_key), (a.pickup_month, a.pickup_zone_key))
), PeriodTotals AS
(
    SELECT *, SUM(commute_trips) OVER (PARTITION BY pickup_month) AS all_commute_trips,
              SUM(other_trips) OVER (PARTITION BY pickup_month) AS all_other_trips,
              SUM(commute_without_reversals) OVER (PARTITION BY pickup_month) AS all_commute_without_reversals,
              SUM(other_without_reversals) OVER (PARTITION BY pickup_month) AS all_other_without_reversals
    FROM ZoneCounts
)
SELECT pickup_month, pickup_zone_key, commute_trips, other_trips, commute_without_reversals, other_without_reversals,
       CAST(1.0 * commute_trips / NULLIF(all_commute_trips, 0) AS decimal(18, 10)) AS commute_share,
       CAST(1.0 * other_trips / NULLIF(all_other_trips, 0) AS decimal(18, 10)) AS other_share,
       CAST(1.0 * commute_without_reversals / NULLIF(all_commute_without_reversals, 0) AS decimal(18, 10))
           AS commute_share_without_reversals,
       CAST(1.0 * other_without_reversals / NULLIF(all_other_without_reversals, 0) AS decimal(18, 10))
           AS other_share_without_reversals
INTO #ZoneMix
FROM PeriodTotals;

PRINT '1. Study coverage and pickup intensity during weekdays';
SELECT (SELECT COUNT_BIG(*) FROM #AnalysisTrips) AS all_pickup_records,
       @Weekdays AS weekday_days, @WeekendDays AS weekend_days,
       @Weekdays * @CommuteHoursPerWeekday AS commute_hours,
       @Weekdays * (24 - @CommuteHoursPerWeekday) AS other_weekday_hours,
       SUM(commute_trips) AS commute_pickups, SUM(other_trips) AS other_weekday_pickups,
       CAST(1.0 * SUM(commute_trips) / NULLIF(@Weekdays * @CommuteHoursPerWeekday, 0) AS decimal(10, 2))
           AS commute_pickups_per_hour,
       CAST(1.0 * SUM(other_trips) / NULLIF(@Weekdays * (24 - @CommuteHoursPerWeekday), 0) AS decimal(10, 2))
           AS other_weekday_pickups_per_hour
FROM #ZoneMix
WHERE pickup_month IS NULL;

PRINT '2. Pickup-zone distribution differences by pickup month and quarter';
-- The distribution distance is half the sum of the absolute zone-share differences.
SELECT COALESCE(CONVERT(char(7), pickup_month, 120), 'Quarter') AS period,
       SUM(commute_trips) AS commute_pickups, SUM(other_trips) AS other_weekday_pickups,
       CAST(50.0 * SUM(ABS(commute_share - other_share)) AS decimal(9, 3)) AS zone_distribution_distance_pp,
       SUM(commute_trips - commute_without_reversals) AS likely_reversals_during_commute,
       SUM(other_trips - other_without_reversals) AS likely_reversals_during_other_hours,
       CAST(50.0 * SUM(ABS(commute_share_without_reversals - other_share_without_reversals)) AS decimal(9, 3))
           AS zone_distribution_distance_without_likely_reversals_pp
FROM #ZoneMix
GROUP BY pickup_month
ORDER BY pickup_month;

SELECT (SELECT COUNT_BIG(*) FROM #LikelyReversals) AS likely_negative_reversals_all_days;

PRINT '3. Pickup zones with the largest weekday share shifts';
WITH LargestShifts AS
(
    SELECT TOP (@ChartZones) pickup_zone_key, commute_trips, other_trips, commute_share, other_share,
           commute_share - other_share AS share_difference
    FROM #ZoneMix
    WHERE pickup_month IS NULL
    ORDER BY ABS(commute_share - other_share) DESC, pickup_zone_key
)
SELECT z.tlc_location_id, z.zone_name, z.borough,
       s.commute_trips, s.other_trips,
       CAST(100.0 * s.commute_share AS decimal(9, 3)) AS commute_share_pct,
       CAST(100.0 * s.other_share AS decimal(9, 3)) AS other_share_pct,
       CAST(100.0 * s.share_difference AS decimal(9, 3)) AS commute_minus_other_pp,
       recurrence.months_in_same_direction
FROM LargestShifts AS s
JOIN #ZoneLabels AS z ON z.zone_key = s.pickup_zone_key
CROSS APPLY
(
    SELECT COUNT(*) AS months_in_same_direction
    FROM #ZoneMix AS m
    WHERE m.pickup_zone_key = s.pickup_zone_key AND m.pickup_month IS NOT NULL
      AND SIGN(m.commute_share - m.other_share) = SIGN(s.share_difference)
) AS recurrence
ORDER BY ABS(s.share_difference) DESC, z.tlc_location_id;

PRINT '4. Pickup chart data by hour and by weekday time window';
SELECT hour_of_day,
       CAST(1.0 * SUM(CASE WHEN is_weekday = 1 THEN 1 ELSE 0 END) / @Weekdays AS decimal(10, 2))
           AS average_weekday_pickups,
       CAST(1.0 * SUM(CASE WHEN is_weekday = 0 THEN 1 ELSE 0 END) / @WeekendDays AS decimal(10, 2))
           AS average_weekend_pickups
FROM #AnalysisTrips
GROUP BY hour_of_day
ORDER BY hour_of_day;

WITH BusiestZones AS
(
    SELECT TOP (@ChartZones) pickup_zone_key, commute_trips + other_trips AS weekday_pickups
    FROM #ZoneMix
    WHERE pickup_month IS NULL
    ORDER BY commute_trips + other_trips DESC, pickup_zone_key
), TimeWindows AS
(
    SELECT time_period, pickup_hours
    FROM (VALUES ('Morning commute window', 2), ('Evening commute window', 3),
                 ('Other hours', 24 - @CommuteHoursPerWeekday)) AS w (time_period, pickup_hours)
), Counts AS
(
    SELECT a.pickup_zone_key, a.time_period, COUNT_BIG(*) AS pickups
    FROM #AnalysisTrips AS a
    JOIN BusiestZones AS b ON b.pickup_zone_key = a.pickup_zone_key
    WHERE a.is_weekday = 1
    GROUP BY a.pickup_zone_key, a.time_period
)
SELECT z.tlc_location_id, z.zone_name, z.borough, w.time_period, COALESCE(c.pickups, 0) AS pickups,
       CAST(1.0 * COALESCE(c.pickups, 0) / (@Weekdays * w.pickup_hours) AS decimal(10, 2)) AS pickups_per_hour
FROM BusiestZones AS b
JOIN #ZoneLabels AS z ON z.zone_key = b.pickup_zone_key
CROSS JOIN TimeWindows AS w
LEFT JOIN Counts AS c ON c.pickup_zone_key = b.pickup_zone_key AND c.time_period = w.time_period
ORDER BY b.weekday_pickups DESC, z.tlc_location_id, w.pickup_hours;

WITH FareCounts AS
(
    SELECT pickup_zone_key,
           SUM(CASE WHEN is_commute_hour = 1 AND fare_amount > 0 THEN 1 ELSE 0 END) AS commute_fares,
           SUM(CASE WHEN is_commute_hour = 0 AND fare_amount > 0 THEN 1 ELSE 0 END) AS other_fares,
           SUM(CASE WHEN is_commute_hour = 1 AND fare_amount = 0 THEN 1 ELSE 0 END) AS commute_zero_fares,
           SUM(CASE WHEN is_commute_hour = 0 AND fare_amount = 0 THEN 1 ELSE 0 END) AS other_zero_fares,
           SUM(CASE WHEN is_commute_hour = 1 THEN fare_amount ELSE 0 END) AS commute_fare_total,
           SUM(CASE WHEN is_commute_hour = 0 THEN fare_amount ELSE 0 END) AS other_fare_total,
           SUM(CASE WHEN is_commute_hour = 1 AND fare_amount > 0 AND is_distance_flagged = 0
                    THEN trip_distance ELSE 0 END) AS commute_miles,
           SUM(CASE WHEN is_commute_hour = 0 AND fare_amount > 0 AND is_distance_flagged = 0
                    THEN trip_distance ELSE 0 END) AS other_miles,
           SUM(CASE WHEN is_commute_hour = 1 AND fare_amount > 0 AND is_distance_flagged = 0 THEN 1 ELSE 0 END)
               AS commute_valid_distances,
           SUM(CASE WHEN is_commute_hour = 0 AND fare_amount > 0 AND is_distance_flagged = 0 THEN 1 ELSE 0 END)
               AS other_valid_distances
    FROM #AnalysisTrips
    WHERE is_weekday = 1 AND rate_code = 1 AND fare_amount >= 0
    GROUP BY GROUPING SETS ((), (pickup_zone_key))
)
SELECT pickup_zone_key, commute_fares, other_fares, commute_zero_fares, other_zero_fares,
       CAST(commute_fare_total / NULLIF(commute_fares, 0) AS decimal(12, 6)) AS commute_average_fare,
       CAST(other_fare_total / NULLIF(other_fares, 0) AS decimal(12, 6)) AS other_average_fare,
       CAST(commute_fare_total / NULLIF(commute_fares + commute_zero_fares, 0) AS decimal(12, 6))
           AS commute_average_with_zeros,
       CAST(other_fare_total / NULLIF(other_fares + other_zero_fares, 0) AS decimal(12, 6)) AS other_average_with_zeros,
       CAST(commute_miles / NULLIF(commute_valid_distances, 0) AS decimal(12, 4)) AS commute_average_distance,
       CAST(other_miles / NULLIF(other_valid_distances, 0) AS decimal(12, 4)) AS other_average_distance
INTO #FareComparison
FROM FareCounts;

PRINT '5. Weekday standard-rate base fares and sensitivity to including zeros';
SELECT commute_fares, other_fares,
       CAST(commute_average_fare AS decimal(10, 3)) AS commute_average_fare,
       CAST(other_average_fare AS decimal(10, 3)) AS other_average_fare,
       CAST(commute_average_fare - other_average_fare AS decimal(10, 3)) AS commute_minus_other_dollars,
       commute_zero_fares, other_zero_fares,
       CAST(commute_average_with_zeros AS decimal(10, 3)) AS commute_average_with_zeros,
       CAST(other_average_with_zeros AS decimal(10, 3)) AS other_average_with_zeros,
       commute_average_distance, other_average_distance
FROM #FareComparison
WHERE pickup_zone_key IS NULL;

PRINT '6. Within-zone fare comparison for zones with adequate observations in both periods';
-- Use the same zone weights in both periods. Each weight uses that zone's combined positive-fare count.
SELECT @MinimumFaresPerZonePeriod AS minimum_fares_in_each_period,
       COUNT(*) AS comparable_pickup_zones,
       SUM(CASE WHEN commute_average_fare > other_average_fare THEN 1 ELSE 0 END) AS higher_commute_fare_zones,
       SUM(CASE WHEN commute_average_fare < other_average_fare THEN 1 ELSE 0 END) AS lower_commute_fare_zones,
       SUM(CASE WHEN commute_average_fare = other_average_fare THEN 1 ELSE 0 END) AS equal_fare_zones,
       CAST(SUM((commute_fares + other_fares) * (commute_average_fare - other_average_fare))
            / NULLIF(SUM(commute_fares + other_fares), 0) AS decimal(10, 3)) AS zone_weighted_commute_minus_other_dollars,
       CAST(SUM((commute_fares + other_fares) * (commute_average_with_zeros - other_average_with_zeros))
            / NULLIF(SUM(commute_fares + other_fares), 0) AS decimal(10, 3)) AS zone_weighted_difference_with_zeros
FROM #FareComparison
WHERE pickup_zone_key IS NOT NULL
  AND commute_fares >= @MinimumFaresPerZonePeriod AND other_fares >= @MinimumFaresPerZonePeriod;

SELECT TOP (@ChartZones) z.tlc_location_id, z.zone_name, z.borough, f.commute_fares, f.other_fares,
       CAST(f.commute_average_fare AS decimal(10, 2)) AS commute_average_fare,
       CAST(f.other_average_fare AS decimal(10, 2)) AS other_average_fare,
       CAST(f.commute_average_fare - f.other_average_fare AS decimal(10, 2)) AS commute_minus_other_dollars,
       CAST(f.commute_average_distance AS decimal(10, 2)) AS commute_average_distance,
       CAST(f.other_average_distance AS decimal(10, 2)) AS other_average_distance
FROM #FareComparison AS f
JOIN #ZoneLabels AS z ON z.zone_key = f.pickup_zone_key
WHERE f.commute_fares >= @MinimumFaresPerZonePeriod AND f.other_fares >= @MinimumFaresPerZonePeriod
ORDER BY f.commute_fares + f.other_fares DESC, z.tlc_location_id;

PRINT '7. Positive standard-rate fare percentiles by weekday period';
WITH FarePercentiles AS
(
    SELECT is_commute_hour, fare_amount,
           PERCENTILE_CONT(0.05) WITHIN GROUP (ORDER BY fare_amount) OVER (PARTITION BY is_commute_hour) AS p05,
           PERCENTILE_CONT(0.25) WITHIN GROUP (ORDER BY fare_amount) OVER (PARTITION BY is_commute_hour) AS p25,
           PERCENTILE_CONT(0.50) WITHIN GROUP (ORDER BY fare_amount) OVER (PARTITION BY is_commute_hour) AS p50,
           PERCENTILE_CONT(0.75) WITHIN GROUP (ORDER BY fare_amount) OVER (PARTITION BY is_commute_hour) AS p75,
           PERCENTILE_CONT(0.95) WITHIN GROUP (ORDER BY fare_amount) OVER (PARTITION BY is_commute_hour) AS p95
    FROM #AnalysisTrips
    WHERE is_weekday = 1 AND rate_code = 1 AND fare_amount > 0
)
SELECT is_commute_hour, COUNT_BIG(*) AS fares_in_distribution,
       CAST(AVG(fare_amount) AS decimal(10, 4)) AS mean_fare,
       CAST(MIN(p05) AS decimal(10, 4)) AS fare_p05,
       CAST(MIN(p25) AS decimal(10, 4)) AS fare_p25,
       CAST(MIN(p50) AS decimal(10, 4)) AS fare_median,
       CAST(MIN(p75) AS decimal(10, 4)) AS fare_p75,
       CAST(MIN(p95) AS decimal(10, 4)) AS fare_p95
FROM FarePercentiles
GROUP BY is_commute_hour
ORDER BY is_commute_hour DESC;

PRINT '8. Positive standard-rate average fares by usable trip distance';
-- Band comparison includes positive recorded distances up to 100 miles.
WITH DistanceBands AS
(
    SELECT band_number, lower_miles, upper_miles, distance_band
    FROM (VALUES (1, 0, 1, 'Under 1'), (2, 1, 2, '1 to <2'), (3, 2, 3, '2 to <3'),
                 (4, 3, 5, '3 to <5'), (5, 5, 8, '5 to <8'), (6, 8, NULL, '8 to 100'))
         AS b (band_number, lower_miles, upper_miles, distance_band)
)
SELECT b.distance_band,
       SUM(CASE WHEN a.is_commute_hour = 1 AND a.fare_amount IS NOT NULL THEN 1 ELSE 0 END) AS commute_distance_fares,
       SUM(CASE WHEN a.is_commute_hour = 0 AND a.fare_amount IS NOT NULL THEN 1 ELSE 0 END) AS other_distance_fares,
       CAST(AVG(CASE WHEN a.is_commute_hour = 1 THEN a.fare_amount END) AS decimal(10, 4)) AS commute_fare_by_distance,
       CAST(AVG(CASE WHEN a.is_commute_hour = 0 THEN a.fare_amount END) AS decimal(10, 4)) AS other_fare_by_distance
FROM DistanceBands AS b
LEFT JOIN #AnalysisTrips AS a
    ON a.trip_distance >= b.lower_miles AND (a.trip_distance < b.upper_miles OR b.upper_miles IS NULL)
    AND a.is_weekday = 1 AND a.rate_code = 1 AND a.fare_amount > 0 AND a.is_distance_flagged = 0
GROUP BY b.band_number, b.distance_band
ORDER BY b.band_number;

DROP TABLE #AnalysisTrips, #ZoneLabels, #LikelyReversals, #ZoneMix, #FareComparison;
