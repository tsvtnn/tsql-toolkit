/*
    Purpose:
      1. Show missing index candidates for the current database
      2. Show existing indexes for one chosen table
    Notes:
      - Missing index DMVs are suggestions only
      - DMV data resets after restart, failover, or service recycle
      - Review existing indexes and execution plans before creating anything
*/

SET NOCOUNT ON;

/* Section 1: missing index candidates for current database */
DECLARE @TopRows int = 50;
DECLARE @MinReads bigint = 25;
DECLARE @MinImpact decimal(5,2) = 50.00;

/* Section 2: existing indexes for one chosen table
   Set these after reviewing section 1 */
DECLARE @SchemaName sysname = N'dbo';
DECLARE @TableName sysname = N'YourTableName';

;WITH TableRows AS
(
    SELECT
        ps.object_id,
        SUM(ps.row_count) AS row_count
    FROM sys.dm_db_partition_stats AS ps
    WHERE ps.index_id IN (0,1)
    GROUP BY
        ps.object_id
),
ExistingIndexCounts AS
(
    SELECT
        i.object_id,
        COUNT(*) AS existing_nonclustered_indexes
    FROM sys.indexes AS i
    WHERE i.index_id > 0
      AND i.type = 2
      AND i.is_hypothetical = 0
    GROUP BY
        i.object_id
)
SELECT TOP (@TopRows)
    OBJECT_SCHEMA_NAME(mid.object_id, mid.database_id) AS schema_name,
    OBJECT_NAME(mid.object_id, mid.database_id) AS table_name,
    ISNULL(tr.row_count, 0) AS table_rows,
    ISNULL(eic.existing_nonclustered_indexes, 0) AS existing_nonclustered_indexes,
    migs.user_seeks,
    migs.user_scans,
    migs.user_seeks + migs.user_scans AS total_reads,
    migs.avg_total_user_cost,
    migs.avg_user_impact,
    migs.last_user_seek,
    CAST
    (
        migs.avg_total_user_cost *
        (migs.avg_user_impact / 100.0) *
        (migs.user_seeks + migs.user_scans)
        AS decimal(18,2)
    ) AS improvement_score,
    mid.equality_columns,
    mid.inequality_columns,
    mid.included_columns,
    'CREATE INDEX ' +
    QUOTENAME
    (
        LEFT
        (
            'IX_Review_' +
            REPLACE(REPLACE(OBJECT_SCHEMA_NAME(mid.object_id, mid.database_id), '[', ''), ']', '') + '_' +
            REPLACE(REPLACE(OBJECT_NAME(mid.object_id, mid.database_id), '[', ''), ']', '') + '_' +
            CAST(mid.index_handle AS varchar(20)),
            128
        )
    ) +
    ' ON ' +
    QUOTENAME(OBJECT_SCHEMA_NAME(mid.object_id, mid.database_id)) + '.' +
    QUOTENAME(OBJECT_NAME(mid.object_id, mid.database_id)) +
    ' (' +
        COALESCE(mid.equality_columns, '') +
        CASE
            WHEN mid.equality_columns IS NOT NULL
             AND mid.inequality_columns IS NOT NULL
            THEN ', '
            ELSE ''
        END +
        COALESCE(mid.inequality_columns, '') +
    ')' +
    CASE
        WHEN mid.included_columns IS NOT NULL
        THEN ' INCLUDE (' + mid.included_columns + ')'
        ELSE ''
    END AS suggested_create_index
FROM sys.dm_db_missing_index_group_stats AS migs
INNER JOIN sys.dm_db_missing_index_groups AS mig
    ON migs.group_handle = mig.index_group_handle
INNER JOIN sys.dm_db_missing_index_details AS mid
    ON mig.index_handle = mid.index_handle
LEFT JOIN TableRows AS tr
    ON mid.object_id = tr.object_id
LEFT JOIN ExistingIndexCounts AS eic
    ON mid.object_id = eic.object_id
WHERE mid.database_id = DB_ID()
  AND migs.user_seeks + migs.user_scans >= @MinReads
  AND migs.avg_user_impact >= @MinImpact
  AND (mid.equality_columns IS NOT NULL OR mid.inequality_columns IS NOT NULL)
ORDER BY
    improvement_score DESC,
    total_reads DESC,
    migs.last_user_seek DESC;

--------------------------------------------------------------------------------

SELECT
    i.name AS index_name,
    i.type_desc,
    i.is_unique,
    i.is_primary_key,
    i.has_filter,
    i.filter_definition,
    STUFF
    (
        (
            SELECT
                ', ' + QUOTENAME(c.name) +
                CASE
                    WHEN ic.is_descending_key = 1 THEN ' DESC'
                    ELSE ' ASC'
                END
            FROM sys.index_columns AS ic
            INNER JOIN sys.columns AS c
                ON ic.object_id = c.object_id
               AND ic.column_id = c.column_id
            WHERE ic.object_id = i.object_id
              AND ic.index_id = i.index_id
              AND ic.is_included_column = 0
            ORDER BY
                ic.key_ordinal
            FOR XML PATH(''), TYPE
        ).value('.', 'nvarchar(max)'),
        1,
        2,
        ''
    ) AS key_columns,
    STUFF
    (
        (
            SELECT
                ', ' + QUOTENAME(c.name)
            FROM sys.index_columns AS ic
            INNER JOIN sys.columns AS c
                ON ic.object_id = c.object_id
               AND ic.column_id = c.column_id
            WHERE ic.object_id = i.object_id
              AND ic.index_id = i.index_id
              AND ic.is_included_column = 1
            ORDER BY
                ic.index_column_id
            FOR XML PATH(''), TYPE
        ).value('.', 'nvarchar(max)'),
        1,
        2,
        ''
    ) AS included_columns
FROM sys.indexes AS i
INNER JOIN sys.tables AS t
    ON i.object_id = t.object_id
INNER JOIN sys.schemas AS s
    ON t.schema_id = s.schema_id
WHERE s.name = @SchemaName
  AND t.name = @TableName
  AND i.index_id > 0
  AND i.is_hypothetical = 0
ORDER BY
    i.is_primary_key DESC,
    i.is_unique DESC,
    i.name;