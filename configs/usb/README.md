# Optional USB modules

`modules-4.19.txt` and `modules-5.10.txt` are dependency orders from the released
#41/#51 module files. `A36_WIFI_KERNEL_LINE` selects both these and the Wi-Fi
load chains; 5.10 build wrappers must set it explicitly. A missing module is
skipped, so a built-in driver is never replaced.

The disabled, one-shot `andr36oid-usb-modules` init service starts at
post-fs-data. It runs alongside direct admission and Android startup. Each
insmod has a two-second bound and the entire service has a 25-second bound.
The service neither waits for a dongle nor owns the framework/display gate.
It uses the ordinary timeout tool, not the direct-admission guard: a failed
optional adapter must never change a direct-start property or release gate.
Already loaded modules are skipped. RTL8150 and the module-backed serial
adapters now register their device IDs; Keyspan's redistributable firmware is
included. CH341 and the serial core are already built in on 5.10. Most of the
same drivers are built in on 4.19.

These lists do not add drivers, USB IDs or modem session-management software
to the kernels. Bluetooth's existing btusb/ath3k family loading remains in
init.rk30board.rc. Adapter operation is hardware-unverified unless separately
recorded in the candidate hardware report.
