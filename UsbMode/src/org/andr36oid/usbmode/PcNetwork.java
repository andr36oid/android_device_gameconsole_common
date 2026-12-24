package org.andr36oid.usbmode;

import android.content.Context;
import android.net.ConnectivityManager;
import android.net.LinkAddress;
import android.net.LinkProperties;
import android.net.Network;
import android.net.RouteInfo;
import android.os.SystemProperties;

import java.net.Inet4Address;

/** EthernetService owns DHCP, route selection and DNS. Observe only our adapter. */
final class PcNetwork {
    static String status(Context context) {
        String iface = SystemProperties.get(UsbDeviceControl.PREFIX + "pc_iface");
        if (PcInternet.ours(iface)) {
            ConnectivityManager cm = context.getSystemService(ConnectivityManager.class);
            for (Network network : cm.getAllNetworks()) {
                LinkProperties link = cm.getLinkProperties(network);
                if (link == null || !iface.equals(link.getInterfaceName())) continue;
                boolean gateway = false;
                for (RouteInfo route : link.getRoutes()) {
                    if (route.isIPv4Default() && route.hasGateway()) gateway = true;
                }
                for (LinkAddress local : link.getLinkAddresses()) {
                    if (!(local.getAddress() instanceof Inet4Address)) continue;
                    String address = local.getAddress().getHostAddress();
                    if (PcInternet.ready(address, gateway, !link.getDnsServers().isEmpty())) {
                        return context.getString(R.string.usb_pc_connected, address);
                    }
                }
            }
        }
        return context.getString(R.string.usb_pc_wait);
    }
}
