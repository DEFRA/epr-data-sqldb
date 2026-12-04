/*
 Post-deployment script placeholder - DO NOT EDIT.

 The epr-data-sqldb build pipeline replaces this file at build time with the
 release script chosen in its 'postDeployScript' parameter (a file name from
 scripts/post/, e.g. 17_16.sql). That script is compiled into the dacpac and
 runs automatically after every deployment of that dacpac.

 When no script is chosen, this placeholder is compiled in and does nothing.

 To add a release script: add scripts/post/<release>.sql via a PR, then queue
 the build with postDeployScript = <release>.sql. See scripts/post/README.md.
*/
PRINT 'No post-deployment script in this build.';
