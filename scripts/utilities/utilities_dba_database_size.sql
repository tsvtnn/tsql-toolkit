/*
    Script: dba_database_size_overview.sql
    Purpose:
        Show database size overview across the instance.

    Parameters:
        @IncludeSystemDatabases : 1 = include master, model, msdb, tempdb
        @DatabaseNameLike       : optional LIKE filter, example N'Prod%'
        @MinTotalAllocatedMB    : optional minimum total size filter

    Output:
        Result set 1:
            - database metadata
            - ROWS data size / used / free MB
            - ROWS data used %
            - log size / used / free MB
            - log used %
            - total allocated MB / GB
            - file counts
            - collection status
        Result set 2:
            - any collection errors

    Notes:
        - ROWS data metrics are collected from sys.database_files inside each database.
        - Log usage is collected instance wide via DBCC SQLPERF(LOGSPACE).
        - Only ONLINE, accessible, non snapshot databases are targeted.
        - Internal SQL free space is not the same as OS disk free space.

*/

SET NOCOUNT ON;

DECLARE @IncludeSystemDatabases bit = 1;
DECLARE @DatabaseNameLike sysname = NULL;
DECLARE @MinTotalAllocatedMB decimal(18,2) = NULL;

IF OBJECT_ID('tempdb..#db_list') IS NOT NULL DROP TABLE #db_list;
IF OBJECT_ID('tempdb..#data_usage') IS NOT NULL DROP TABLE #data_usage;
IF OBJECT_ID('tempdb..#log_space') IS NOT NULL DROP TABLE #log_space;
IF OBJECT_ID('tempdb..#db_errors') IS NOT NULL DROP TABLE #db_errors;

CREATE TABLE #db_list
(
    database_id int NOT NULL,
    database_name sysname NOT NULL,
    is_system_database bit NOT NULL
);

CREATE TABLE #data_usage
(
    database_name sysname NOT NULL,
    data_size_mb decimal(18,2) NULL,
    data_used_mb decimal(18,2) NULL,
    data_free_mb decimal(18,2) NULL
);

CREATE TABLE #log_space
(
    DatabaseName sysname NULL,
    LogSizeMB decimal(18,2) NULL,
    LogSpaceUsedPct decimal(9,2) NULL,
    Status int NULL
);

CREATE TABLE #db_errors
(
    database_name sysname NOT NULL,
    collection_step nvarchar(100) NOT NULL,
    error_number int NULL,
    error_message nvarchar(4000) NOT NULL
);

INSERT INTO #db_list (database_id, database_name, is_system_database)
SELECT d.database_id,
       d.name,
       CASE WHEN d.database_id <= 4 THEN 1 ELSE 0 END
FROM sys.databases AS d
WHERE d.state_desc = 'ONLINE'
  AND d.source_database_id IS NULL
  AND HAS_DBACCESS(d.name) = 1
  AND (@IncludeSystemDatabases = 1 OR d.database_id > 4)
  AND (@DatabaseNameLike IS NULL OR d.name LIKE @DatabaseNameLike);

DECLARE @db sysname, @sql nvarchar(max);

DECLARE db_cursor CURSOR LOCAL FAST_FORWARD FOR
SELECT database_name
FROM #db_list
ORDER BY database_name;

OPEN db_cursor;
FETCH NEXT FROM db_cursor INTO @db;

WHILE @@FETCH_STATUS = 0
BEGIN
    SET @sql = N'USE ' + QUOTENAME(@db) + N';
    INSERT INTO #data_usage (database_name, data_size_mb, data_used_mb, data_free_mb)
    SELECT DB_NAME(),
           CAST(SUM(CASE WHEN type_desc = ''ROWS'' THEN size ELSE 0 END) * 8.0 / 1024 AS decimal(18,2)),
           CAST(SUM(CASE WHEN type_desc = ''ROWS'' THEN ISNULL(FILEPROPERTY(name, ''SpaceUsed''), 0) ELSE 0 END) * 8.0 / 1024 AS decimal(18,2)),
           CAST((SUM(CASE WHEN type_desc = ''ROWS'' THEN size ELSE 0 END) - SUM(CASE WHEN type_desc = ''ROWS'' THEN ISNULL(FILEPROPERTY(name, ''SpaceUsed''), 0) ELSE 0 END)) * 8.0 / 1024 AS decimal(18,2))
    FROM sys.database_files;';

    BEGIN TRY
        EXEC sys.sp_executesql @sql;
    END TRY
    BEGIN CATCH
        INSERT INTO #db_errors (database_name, collection_step, error_number, error_message)
        VALUES (@db, N'data file collection', ERROR_NUMBER(), ERROR_MESSAGE());
    END CATCH;

    FETCH NEXT FROM db_cursor INTO @db;
END

CLOSE db_cursor;
DEALLOCATE db_cursor;

BEGIN TRY
    INSERT INTO #log_space
    EXEC (N'DBCC SQLPERF(LOGSPACE) WITH NO_INFOMSGS;');
END TRY
BEGIN CATCH
    INSERT INTO #db_errors (database_name, collection_step, error_number, error_message)
    VALUES (N'(instance)', N'log space collection', ERROR_NUMBER(), ERROR_MESSAGE());
END CATCH;

WITH file_counts AS
(
    SELECT mf.database_id,
           SUM(CASE WHEN mf.type_desc = 'ROWS' THEN 1 ELSE 0 END) AS data_file_count,
           SUM(CASE WHEN mf.type_desc = 'LOG' THEN 1 ELSE 0 END) AS log_file_count
    FROM sys.master_files AS mf
    INNER JOIN #db_list AS dl ON dl.database_id = mf.database_id
    GROUP BY mf.database_id
),
results AS
(
    SELECT CAST(SERVERPROPERTY('ServerName') AS nvarchar(128)) AS server_name,
           CONVERT(datetime2(0), SYSDATETIME()) AS captured_at,
           d.database_id,
           d.name AS database_name,
           dl.is_system_database,
           d.state_desc,
           d.recovery_model_desc,
           d.compatibility_level,
           d.user_access_desc,
           du.data_size_mb,
           du.data_used_mb,
           du.data_free_mb,
           CAST(CASE WHEN du.data_size_mb > 0 THEN du.data_used_mb * 100.0 / du.data_size_mb END AS decimal(9,2)) AS data_used_pct,
           ls.LogSizeMB AS log_size_mb,
           CAST(ls.LogSpaceUsedPct AS decimal(9,2)) AS log_used_pct,
           CAST(CASE WHEN ls.LogSizeMB IS NOT NULL THEN ls.LogSizeMB * ls.LogSpaceUsedPct / 100.0 END AS decimal(18,2)) AS log_used_mb,
           CAST(CASE WHEN ls.LogSizeMB IS NOT NULL THEN ls.LogSizeMB * (100.0 - ls.LogSpaceUsedPct) / 100.0 END AS decimal(18,2)) AS log_free_mb,
           CAST(CASE WHEN du.data_size_mb IS NULL AND ls.LogSizeMB IS NULL THEN NULL ELSE ISNULL(du.data_size_mb, 0) + ISNULL(ls.LogSizeMB, 0) END AS decimal(18,2)) AS total_allocated_mb,
           CAST(CASE WHEN du.data_size_mb IS NULL AND ls.LogSizeMB IS NULL THEN NULL ELSE (ISNULL(du.data_size_mb, 0) + ISNULL(ls.LogSizeMB, 0)) / 1024.0 END AS decimal(18,2)) AS total_allocated_gb,
           fc.data_file_count,
           fc.log_file_count,
           CASE
               WHEN du.database_name IS NOT NULL AND ls.DatabaseName IS NOT NULL THEN N'Collected'
               WHEN du.database_name IS NOT NULL AND ls.DatabaseName IS NULL THEN N'Data only'
               WHEN du.database_name IS NULL AND ls.DatabaseName IS NOT NULL THEN N'Log only'
               ELSE N'Not collected'
           END AS collection_status
    FROM #db_list AS dl
    INNER JOIN sys.databases AS d ON d.database_id = dl.database_id
    LEFT JOIN #data_usage AS du ON d.name = du.database_name
    LEFT JOIN #log_space AS ls ON d.name = ls.DatabaseName
    LEFT JOIN file_counts AS fc ON d.database_id = fc.database_id
)
SELECT server_name,
       captured_at,
       database_id,
       database_name,
       is_system_database,
       state_desc,
       recovery_model_desc,
       compatibility_level,
       user_access_desc,
       data_size_mb,
       data_used_mb,
       data_free_mb,
       data_used_pct,
       log_size_mb,
       log_used_mb,
       log_free_mb,
       log_used_pct,
       total_allocated_mb,
       total_allocated_gb,
       data_file_count,
       log_file_count,
       collection_status
FROM results
WHERE @MinTotalAllocatedMB IS NULL OR total_allocated_mb >= @MinTotalAllocatedMB
ORDER BY total_allocated_mb DESC, database_name;

SELECT database_name,
       collection_step,
       error_number,
       error_message
FROM #db_errors
ORDER BY database_name, collection_step;