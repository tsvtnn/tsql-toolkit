/*
    Purpose:
        Quick blocking overview using sys.sysprocesses for fast troubleshooting.
    Notes:
        - Simple and easy to read.
        - Useful for quick triage when you just need blocker and blocked SPIDs.
        - Uses legacy sys.sysprocesses, so keep this as a lightweight support script,
          not your main long term monitoring script.
        - BlockerIdleMinutes is based on last_batch and is not true blocking duration.
*/

DECLARE @DOMAIN nvarchar(50) = N'';

SELECT DISTINCT
    REPLACE(s.loginame, @DOMAIN, '') AS BlockedName,
    s.spid AS BlockedSPID,
    s.blocked AS BlockerSPID,
    REPLACE(b.loginame, @DOMAIN, '') AS BlockerName,
    DATEDIFF(MINUTE, b.last_batch, GETDATE()) AS BlockerIdleMinutes,
    b.status AS CurrentStatus,
    b.program_name AS ProgramName,
    b.cmd AS Command,
    DB_NAME(s.dbid) AS BlockedDatabase,
    '-- KILL ' + CAST(s.blocked AS varchar(10)) AS KillBlockerCommand
FROM sys.sysprocesses AS s
LEFT JOIN sys.sysprocesses AS b
    ON s.blocked = b.spid
WHERE s.blocked > 0
  AND b.spid IS NOT NULL
ORDER BY
    DATEDIFF(MINUTE, b.last_batch, GETDATE()) DESC,
    s.blocked,
    s.spid;