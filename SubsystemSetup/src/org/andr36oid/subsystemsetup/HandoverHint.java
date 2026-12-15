package org.andr36oid.subsystemsetup;

final class HandoverHint {
    private HandoverHint() {}
    static boolean show(boolean handover, boolean offlineAtStart) {
        return handover && offlineAtStart;
    }
}
