/*
    This backout script was part of a manual deployment carried out under release 17.11.
    Retained for documentation, audit and future reference purposes.
*/

/* DROP workload classifiers */

DROP WORKLOAD CLASSIFIER WGC_ELT_Pipeline_synrpduser;

DROP WORKLOAD CLASSIFIER WGC_FrontEnd_App;


/* DROP workload groups */

DROP WORKLOAD GROUP WG_ELT_Pipeline;

DROP WORKLOAD GROUP WG_FrontEnd_Query;