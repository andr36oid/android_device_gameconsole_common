# App startup profiles

A `<module>.prof` here is a binary ART baseline profile for the prebuilt app of
that module name (the image used to ship one each for Daijishou and Simple UI;
neither app is in the image any more, so there is none right now).
`PRODUCT_DEX_PREOPT_PROFILE_DIR` selects them by module name. The Android 11 build
validates their dex checksums, updates their profile keys, and compiles the
matching code with `speed-profile` on the host. Do not set `speed-profile`
globally without supplying matching profiles: an empty profile does not provide
compiled startup methods.

Refresh a profile whenever its APK changes, from the repository root:

```sh
unzip -p apps/<Module>/<Module>.apk assets/dexopt/baseline.prof > dexpreopt-profiles/<Module>.prof
```

Validate using this tree's host `profman`, from the Android source root. The
reference output must exist before calling the tool:

```sh
profile_output=$(mktemp)
out/soong/host/linux-x86/bin/profman --copy-and-update-profile-key \
    --profile-file=device/gameconsole/common/dexpreopt-profiles/<Module>.prof \
    --apk=device/gameconsole/common/apps/<Module>/<Module>.apk \
    --dex-location=/system/app/<Module>/<Module>.apk \
    --reference-profile-file="$profile_output"
rm -f "$profile_output"
```

Require exit status 0 and a nonempty output. The build's `Profile out of date`
message is a fallback, not evidence of a warm native-code cache. For an app
update without a compatible profile, remove its stale profile and measure the
fallback before shipping. The boot image uses the framework's existing generic
profile; do not replace it with an app profile.
