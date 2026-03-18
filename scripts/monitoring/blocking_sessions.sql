/*
    Purpose:
        Shows current blocking chains using DMVs, including root blockers and blocked sessions.
    Notes:
        - Use while blocking is happening.
        - Returns blocker/blocked relationship, wait info, login, host, program,batch text, and current statement where available.
        - Snapshot only. This does not keep history.
*/

SET NOCOUNT ON;

WITH session_data AS (
    SELECT
        s.session_id, s.login_name, s.host_name, s.program_name,
        s.status AS session_status, s.is_user_process, s.open_transaction_count,
        s.last_request_start_time, s.last_request_end_time,
        c.connect_time, r.request_id, r.blocking_session_id,
        r.status AS request_status, r.command, r.database_id,
        DB_NAME(r.database_id) AS database_name, r.wait_type, r.wait_time,
        r.wait_resource, r.last_wait_type, r.cpu_time, r.total_elapsed_time,
        r.reads, r.writes, r.logical_reads, r.row_count, r.sql_handle,
        r.statement_start_offset, r.statement_end_offset, c.most_recent_sql_handle
    FROM sys.dm_exec_sessions s
    LEFT JOIN sys.dm_exec_requests r ON s.session_id = r.session_id
    LEFT JOIN sys.dm_exec_connections c ON s.session_id = c.session_id
    WHERE s.session_id <> @@SPID
),
enriched AS (
    SELECT
        sd.*,
        txt.text AS batch_text,
        CASE
            WHEN sd.sql_handle IS NOT NULL THEN
                SUBSTRING(
                    txt.text,
                    (sd.statement_start_offset / 2) + 1,
                    ((CASE sd.statement_end_offset WHEN -1 THEN DATALENGTH(txt.text) ELSE sd.statement_end_offset END) - sd.statement_start_offset) / 2 + 1
                )
        END AS current_statement
    FROM session_data sd
    OUTER APPLY sys.dm_exec_sql_text(COALESCE(sd.sql_handle, sd.most_recent_sql_handle)) txt
),
roots AS (
    SELECT e.*
    FROM enriched e
    WHERE e.session_id IN (
        SELECT DISTINCT blocking_session_id
        FROM sys.dm_exec_requests
        WHERE blocking_session_id > 0
    )
    AND ISNULL(e.blocking_session_id, 0) = 0
),
blocking_tree AS (
    SELECT
        CAST(RIGHT('00000' + CAST(r.session_id AS varchar(5)), 5) AS varchar(4000)) AS sort_path,
        CAST(CAST(r.session_id AS varchar(20)) AS varchar(4000)) AS chain_path,
        0 AS level_no,
        r.*
    FROM roots r

    UNION ALL

    SELECT
        CAST(bt.sort_path + '>' + RIGHT('00000' + CAST(c.session_id AS varchar(5)), 5) AS varchar(4000)) AS sort_path,
        CAST(bt.chain_path + ' -> ' + CAST(c.session_id AS varchar(20)) AS varchar(4000)) AS chain_path,
        bt.level_no + 1 AS level_no,
        c.*
    FROM enriched c
    INNER JOIN blocking_tree bt ON c.blocking_session_id = bt.session_id
    WHERE c.session_id <> c.blocking_session_id
)
SELECT
    REPLICATE('    ', bt.level_no) + CASE WHEN bt.level_no = 0 THEN 'ROOT ' ELSE 'BLOCKED ' END + 'SPID ' + CAST(bt.session_id AS varchar(10)) AS blocking_chain,
    bt.chain_path, bt.level_no, bt.session_id, bt.blocking_session_id, bt.database_name,
    bt.session_status, bt.request_status, bt.command, bt.wait_type, bt.wait_time,
    bt.wait_resource, bt.last_wait_type, bt.open_transaction_count, bt.cpu_time,
    bt.total_elapsed_time, bt.reads, bt.writes, bt.logical_reads, bt.row_count,
    bt.login_name, bt.host_name, bt.program_name, bt.is_user_process,
    bt.last_request_start_time, bt.last_request_end_time,
    '-- KILL ' + CAST(bt.session_id AS varchar(10)) AS commented_kill_command,
    bt.batch_text, bt.current_statement
FROM blocking_tree bt
ORDER BY bt.sort_path
OPTION (MAXRECURSION 100);