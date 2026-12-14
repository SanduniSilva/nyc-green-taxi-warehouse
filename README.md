# NYC Green Taxi Pickup Patterns and Base Fares

[View the project website](https://sandunisilva.github.io/nyc-green-taxi-warehouse/) · [Read the public report](nyc-green-taxi-report.pdf)

Sanduni Silva’s Advanced Data Management final project analyzes weekday pickup activity and base fares for NYC green taxis in January–March 2025. The SQL Server warehouse retained 146,002 trips from the five boroughs. Weekday commute periods averaged 122.33 pickups per hour, compared with 59.85 during other weekday hours. Among positive standard-rate fares, the corresponding average base fares were $15.35 and $16.21.

## Rebuild the warehouse

1. Use SQL Server 2017 or later with `sqlcmd` or SQL Server Management Studio in SQLCMD Mode. The staging script uses Windows paths and the SQL Server service must be able to access the data folder and write its database files.
2. Under a project directory, place the [January](green_tripdata_2025-01.csv), [February](green_tripdata_2025-02.csv), and [March](green_tripdata_2025-03.csv) CSVs in `data\2025_Jan-Mar\csv\`. Place [the zone lookup](taxi_zone_lookup.csv) in `data\2025_Jan-Mar\raw\`. The three trip CSVs already include source filenames and row numbers.
3. In a local copy of [01_staging.sql](01_staging.sql), set the `ProjectDir` SQLCMD variable to the project directory. Run the scripts in order.

| Script | Purpose |
| --- | --- |
| [01_staging.sql](01_staging.sql) | Create the database and load trip records and zones |
| [02_data_quality.sql](02_data_quality.sql) | Profile missing fields, duplicate records, and outliers |
| [03_ods.sql](03_ods.sql) | Apply pickup scope and load the operational data store |
| [04_warehouse.sql](04_warehouse.sql) | Build the trip fact table and seven dimensions |
| [05_validation.sql](05_validation.sql) | Validate counts, keys, and amounts across the pipeline |
| [06_analysis.sql](06_analysis.sql) | Produce pickup and fare summaries |

The six SQL scripts, three trip CSVs, and lookup CSV are byte-for-byte copies of the submission files. The public PDF omits the student ID. The cover image on the website is AI-generated.

[NYC Taxi & Limousine Commission trip record source](https://www.nyc.gov/site/tlc/about/tlc-trip-record-data.page)
