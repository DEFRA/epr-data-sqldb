-- EMR-541 test rollback: removes what post_deployment_test_script.sql created. Safe to re-run.
-- Kept as a reference example of a rollback script.
IF OBJECT_ID('dbo.post_deploy_test', 'U') IS NOT NULL
BEGIN
    DROP TABLE dbo.post_deploy_test;
    PRINT CONCAT('post deployment rollback test - ', DB_NAME(), ': dropped dbo.post_deploy_test');
END
ELSE
    PRINT CONCAT('post deployment rollback test - ', DB_NAME(), ': nothing to roll back');
