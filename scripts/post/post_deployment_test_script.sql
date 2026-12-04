-- EMR-541 test: leaves a marker row so the rollback has something to undo. Safe to re-run.
-- Paired with post_deployment_test_script_rollback.sql. Kept as a reference example of a release script and its rollback.
IF OBJECT_ID('dbo.post_deploy_test', 'U') IS NULL
    CREATE TABLE dbo.post_deploy_test
    (
        run_at datetime2    NOT NULL,
        note   varchar(100) NOT NULL
    )
    WITH (DISTRIBUTION = ROUND_ROBIN, HEAP);

INSERT INTO dbo.post_deploy_test (run_at, note)
SELECT SYSUTCDATETIME(), 'post deployment script test';

DECLARE @rows int;
SET @rows = (SELECT COUNT(*) FROM dbo.post_deploy_test);
PRINT CONCAT('post deployment script test - ', DB_NAME(), ': dbo.post_deploy_test now has ', @rows, ' row(s)');
