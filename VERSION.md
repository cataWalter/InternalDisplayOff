// VERSION.md — single source of truth for the app version.
//
// Format: the version number on the first non-empty line, e.g. "1.1.0".
// build.sh reads this value, stamps it into Info.plist (CFBundleShortVersionString
// and a numeric CFBundleVersion) and injects it into the binary via -DAppVersion.
1.1.0
