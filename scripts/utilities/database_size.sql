/*
    Purpose:
        Show database size overview across the instance.

    Output:
        - Data size MB
        - Data used MB
        - Data free MB
        - Log size MB
        - Log used MB
        - Log free MB
        - Total allocated MB / GB
        - Data and log file counts

    Notes:
        - Data file usage is collected from sys.database_files inside each database.
        - Log usage is collected instance-wide via DBCC SQLPERF(LOGSPACE).
        - Only ONLINE, accessible, non-snapshot databases are included.
        - Second result set shows any errors encountered.
*/

SET NOCOUNT ON;

IF OBJECT_ID('tempdb..#db_list') IS NOT NULL DROP TABLE #db_list;
IF OBJECT_ID('tempdb..#data_usage') IS NOT NULL DROP TABLE #data_usage;
IF OBJECT_ID('tempdb..#log_space') IS NOT NULL DROP TABLE #log_space;
IF OBJECT_ID('tempdb..#db_errors') IS NOT NULL DROP TABLE #db_errors;

CREATE TABLE #db_list (database_id int NOT NULL, database_name sysname NOT NULL);
CREATE TABLE #data_usage (database_name sysname NOT NULL, data_size_mb decimal(18,2) NULL, data_used_mb decimal(18,2) NULL, data_free_mb decimal(18,2) NULL);
CREATE TABLE #log_space (DatabaseName sysname NULL, LogSizeMB decimal(18,2) NULL, LogSpaceUsedPct decimal(9,2) NULL, Status int NULL);
CREATE TABLE #db_errors (database_name sysname NOT NULL, error_message nvarchar(4000) NOT NULL);

INSERT INTO #db_list (database_id, database_name)
SELECT d.database_id, d.name
FROM sys.databases AS d
WHERE d.state_desc = 'ONLINE'
  AND d.source_database_id IS NULL
  AND HAS_DBACCESS(d.name) = 1;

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
        INSERT INTO #db_errors (database_name, error_message) VALUES (@db, ERROR_MESSAGE());
    END CATCH;

    FETCH NEXT FROM db_cursor INTO @db;
END

CLOSE db_cursor;
DEALLOCATE db_cursor;

BEGIN TRY
    INSERT INTO #log_space
    EXEC ('DBCC SQLPERF(LOGSPACE) WITH NO_INFOMSGS;');
END TRY
BEGIN CATCH
    INSERT INTO #db_errors (database_name, error_message) VALUES (N'(instance)', ERROR_MESSAGE());
END CATCH;

WITH file_counts AS
(
    SELECT mf.database_id,
           SUM(CASE WHEN mf.type_desc = 'ROWS' THEN 1 ELSE 0 END) AS data_file_count,
           SUM(CASE WHEN mf.type_desc = 'LOG' THEN 1 ELSE 0 END) AS log_file_count
    FROM sys.master_files AS mf
        INNER JOIN #db_list AS dl ON dl.database_id = mf.database_id
    GROUP BY mf.database_id
)
SELECT d.name AS database_name,
       d.state_desc,
       d.recovery_model_desc,
       d.compatibility_level,
       du.data_size_mb,
       du.data_used_mb,
       du.data_free_mb,
       ls.LogSizeMB AS log_size_mb,
       CAST(ls.LogSizeMB * ls.LogSpaceUsedPct / 100.0 AS decimal(18,2)) AS log_used_mb,
       CAST(ls.LogSizeMB * (100.0 - ls.LogSpaceUsedPct) / 100.0 AS decimal(18,2)) AS log_free_mb,
       CAST(ISNULL(du.data_size_mb, 0) + ISNULL(ls.LogSizeMB, 0) AS decimal(18,2)) AS total_allocated_mb,
       CAST((ISNULL(du.data_size_mb, 0) + ISNULL(ls.LogSizeMB, 0)) / 1024.0 AS decimal(18,2)) AS total_allocated_gb,
       fc.data_file_count,
       fc.log_file_count
FROM #db_list AS dl
    INNER JOIN sys.databases AS d ON d.database_id = dl.database_id
    LEFT JOIN #data_usage AS du ON d.name = du.database_name
    LEFT JOIN #log_space AS ls ON d.name = ls.DatabaseName
    LEFT JOIN file_counts AS fc ON d.database_id = fc.database_id
ORDER BY total_allocated_mb DESC, d.name;

SELECT database_name, error_message
FROM #db_errors
ORDER BY database_name;