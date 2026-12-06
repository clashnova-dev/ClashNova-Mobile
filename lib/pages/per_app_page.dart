import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../app_state.dart';
import '../core/device_bridge.dart';
import '../core/per_app.dart';
import '../theme.dart';

/// Android per-app VPN list, plus a public Wi-Fi login preset.
class PerAppPage extends StatefulWidget {
  const PerAppPage({super.key});

  @override
  State<PerAppPage> createState() => _PerAppPageState();
}

class _PerAppPageState extends State<PerAppPage> {
  final _query = TextEditingController();
  List<InstalledApp>? _apps;
  PerAppMode _mode = PerAppMode.bypass;
  Set<String> _selected = {};
  bool _wifi = false;
  bool _saving = false;
  bool _ready = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_ready) return;
    final state = AppScope.of(context);
    _mode = state.perAppMode;
    _selected = state.perAppPackages.toSet();
    _wifi = state.publicWifi;
    _ready = true;
    _load();
  }

  Future<void> _load() async {
    final apps = await AppScope.of(context).device.apps();
    if (!mounted) return;
    setState(() => _apps = apps);
  }

  @override
  void dispose() {
    _query.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    if (_saving) return;
    setState(() => _saving = true);
    await AppScope.of(context).setPerApp(
      mode: _mode,
      packages: _selected.toList()..sort(),
      wifi: _wifi,
    );
    if (mounted) Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    final t = AppScope.of(context).t;
    final apps = _apps;
    final q = _query.text.trim().toLowerCase();
    final shown = apps
            ?.where((app) => q.isEmpty || app.label.toLowerCase().contains(q) || app.packageName.contains(q))
            .toList() ??
        const <InstalledApp>[];
    return Scaffold(
      appBar: AppBar(
        title: Text(t('settings.perApp')),
        actions: [
          TextButton(
            onPressed: _saving ? null : _save,
            child: Text(t('common.save')),
          ),
        ],
      ),
      body: ListView(
        padding: pageScrollPadding(context, top: 8, bottom: 28),
        children: [
          _choice(t('settings.perAppBypass'), PerAppMode.bypass),
          _choice(t('settings.perAppInclude'), PerAppMode.include),
          const SizedBox(height: 8),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: Text(t('settings.perAppWifi'), style: TextStyle(color: AppColors.ink, fontSize: 15)),
            subtitle: Text(t('settings.perAppWifiHelp'), style: TextStyle(color: AppColors.muted, fontSize: 12)),
            value: _wifi,
            onChanged: (value) => setState(() => _wifi = value),
          ),
          if (_wifi)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Text(t('settings.perAppAlwaysOn'), style: TextStyle(color: AppColors.fair, fontSize: 12)),
            ),
          TextField(
            controller: _query,
            onChanged: (_) => setState(() {}),
            decoration: InputDecoration(
              hintText: t('settings.perAppSearch'),
              prefixIcon: const Icon(LucideIcons.search, size: 18),
            ),
          ),
          const SizedBox(height: 8),
          if (apps == null)
            for (var i = 0; i < 6; i++)
              Container(
                height: 48,
                margin: const EdgeInsets.only(bottom: 8),
                decoration: BoxDecoration(
                  color: AppColors.card,
                  borderRadius: BorderRadius.circular(AppMetrics.radiusSm),
                ),
              )
          else if (shown.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 28),
              child: Column(
                children: [
                  Text(t('settings.perAppEmpty'), style: TextStyle(color: AppColors.ink, fontWeight: FontWeight.w600)),
                  const SizedBox(height: 6),
                  Text(t('settings.perAppEmptyHint'), textAlign: TextAlign.center, style: TextStyle(color: AppColors.muted, fontSize: 13)),
                ],
              ),
            )
          else
            for (final app in shown)
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                value: _selected.contains(app.packageName),
                title: Text(app.label, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(color: AppColors.ink, fontSize: 15)),
                subtitle: Text(app.packageName, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(color: AppColors.muted, fontSize: 12)),
                onChanged: (checked) => setState(() {
                  if (checked == true) {
                    _selected.add(app.packageName);
                  } else {
                    _selected.remove(app.packageName);
                  }
                }),
              ),
        ],
      ),
    );
  }

  Widget _choice(String label, PerAppMode mode) {
    final selected = _mode == mode;
    return InkWell(
      onTap: () => setState(() => _mode = mode),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 12),
        child: Row(
          children: [
            Expanded(child: Text(label, style: TextStyle(color: selected ? AppColors.brandText : AppColors.ink, fontWeight: selected ? FontWeight.w600 : FontWeight.w500))),
            if (selected) Icon(LucideIcons.circleCheck, size: 20, color: AppColors.brand),
          ],
        ),
      ),
    );
  }
}
