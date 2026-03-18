/*
    Purpose:
      Search stored SQL object definitions for a text string
    Notes:
      - Searches objects such as procedures, views, functions and triggers
      - Leave @Search empty to return all SQL module objects
*/

DECLARE @Search nvarchar(255);
SET @Search = N'';

SELECT DISTINCT
    SCHEMA_NAME(o.schema_id) AS schema_name,
    o.name AS object_name,
    o.type_desc
    -- ,m.definition
FROM sys.sql_modules AS m
    INNER JOIN sys.objects AS o ON m.object_id = o.object_id
WHERE UPPER(m.definition) LIKE UPPER('%' + @Search + '%')
ORDER BY o.type_desc, o.name;