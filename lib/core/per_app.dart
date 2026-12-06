import 'package:sing_box/sing_box.dart';

/// How selected Android packages are applied to the VPN.
enum PerAppMode { bypass, include }

/// Packages the system uses to show a public Wi-Fi login page.
/// They have no launcher icon, so they are not in the app list.
const captivePortalPackages = <String>[
  'com.android.captiveportallogin',
  'com.google.android.captiveportallogin',
];

/// Hosts a captive portal and the OS probe before the user can sign in.
const captivePortalDomains = <String>[
  'connectivitycheck.gstatic.com',
  'connectivitycheck.android.com',
  'www.google.cn',
  'captive.apple.com',
  'www.msftconnecttest.com',
  'www.msftncsi.com',
  'detectportal.firefox.com',
];

class PerAppSelection {
  const PerAppSelection({
    this.mode = PerAppMode.bypass,
    this.packages = const [],
    this.publicWifi = false,
    this.defaultBrowser,
  });

  final PerAppMode mode;
  final List<String> packages;
  final bool publicWifi;

  /// Package that opens http links, added only while [publicWifi] is on.
  final String? defaultBrowser;

  PerAppMode get storedMode => mode;
}

PerAppMode perAppModeFromName(String? name) =>
    name == 'include' ? PerAppMode.include : PerAppMode.bypass;

/// Merge the user's app list into [base].
///
/// Include mode names the only packages that enter the VPN, so the login app
/// must stay off that list. Bypass mode adds it to the excluded packages.
/// Domain probes are sent direct in both modes.
SingBoxRoutingRules composePerApp(SingBoxRoutingRules base, PerAppSelection selection) {
  final extra = selection.publicWifi
      ? <String>[
          ...captivePortalPackages,
          if (selection.defaultBrowser != null && selection.defaultBrowser!.isNotEmpty)
            selection.defaultBrowser!,
        ]
      : const <String>[];
  final domains = selection.publicWifi
      ? <String>[...base.bypassDomains, ...captivePortalDomains]
      : base.bypassDomains;
  if (selection.mode == PerAppMode.include && selection.packages.isNotEmpty) {
    final blocked = extra.toSet();
    return base.copyWith(
      proxyApps: selection.packages.where((name) => !blocked.contains(name)).toList(),
      bypassApps: const [],
      bypassDomains: domains,
    );
  }
  return base.copyWith(
    proxyApps: const [],
    bypassApps: [...selection.packages, ...extra],
    bypassDomains: domains,
  );
}
