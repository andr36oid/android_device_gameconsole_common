package org.andr36oid.usbmode;

/** Session identity and the minimum usable IPv4 lease from Windows ICS. */
final class PcInternet {
    static boolean active(String target, boolean busy) {
        return "internet".equals(target) && busy;
    }

    static boolean ours(String iface) {
        return iface != null && iface.matches("usb36[0-9]+");
    }

    static boolean ready(String address, boolean gateway, boolean dns) {
        return !address.isEmpty() && !address.startsWith("169.254.") && gateway && dns;
    }
}
