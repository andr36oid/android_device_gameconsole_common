package org.andr36oid.subsystemsetup;

/** A saved preference or old error is never evidence of this boot failing. */
final class BootOutcome {
    static boolean showFailure(String outcome,String token,String currentBoot,
            String reason,String error,boolean androidChosen) {
        if(androidChosen||!"failed".equals(outcome)||currentBoot==null||currentBoot.isEmpty()
                ||!currentBoot.equals(token)||!reason.equals(error))return false;
        switch(reason) {
            case "no_image":case "busy":case "fail_safe":case "state_failed":
            case "not_fullscreen":case "invalid_choice":case "failed_launch":case "ended_early":return true;
            default:return false;
        }
    }
}
