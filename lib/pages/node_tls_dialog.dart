import 'package:flutter/material.dart';
import '../app_state.dart';
import '../core/node_tls.dart';
import '../widgets.dart';

class NodeTlsDialog extends StatefulWidget {
  const NodeTlsDialog({
    super.key,
    required this.state,
    required this.sub,
    required this.nodes,
  });
  final AppState state;
  final ExternalSub sub;
  final List<Map<String, dynamic>> nodes;

  @override
  State<NodeTlsDialog> createState() => _NodeTlsDialogState();
}

class _NodeTlsDialogState extends State<NodeTlsDialog> {
  late String tag;
  late TlsOptions draft;
  bool saving = false;
  String? error;

  @override
  void initState() {
    super.initState();
    final selected = widget.state.selectedNodeId;
    select(
      widget.nodes.any((n) => n['tag'] == selected)
          ? selected
          : widget.nodes.first['tag'],
    );
  }

  void select(String value) {
    tag = value;
    draft = {...?widget.sub.tlsOverrides[tag]};
    error = null;
  }

  Future<void> save({bool reset = false}) async {
    if (saving) return;
    setState(() => saving = true);
    final result = await widget.state.saveNodeTls(
      widget.sub,
      tag,
      reset
          ? {}
          : {
              for (final e in draft.entries)
                if (e.value.trim().isNotEmpty) e.key: e.value.trim(),
            },
    );
    if (!mounted) return;
    if (result == null) {
      Navigator.pop(context);
    } else {
      setState(() {
        error = result;
        saving = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = widget.state.t;
    final node = widget.nodes.firstWhere((n) => n['tag'] == tag);
    const choices = {
      'fingerprint': [
        'unsafe',
        'chrome',
        'firefox',
        'safari',
        'edge',
        'ios',
        'android',
      ],
      'fragment': ['off', 'fragment', 'record_fragment'],
      'min': ['1.2', '1.3'],
      'max': ['1.2', '1.3'],
    };
    return AlertDialog(
      scrollable: true,
      title: Text(t('tls.title')),
      content: SizedBox(
        width: 380,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            AppSelect<String>(
              value: tag,
              options: [
                for (final n in widget.nodes)
                  AppSelectOption(n['tag'], n['tag']),
              ],
              onChanged: (v) => setState(() => select(v)),
            ),
            for (final field in choices.entries) ...[
              const SizedBox(height: 10),
              Text(t('tls.${field.key}')),
              AppSelect<String>(
                value: draft[field.key] ?? '',
                options: [
                  AppSelectOption('', t('tls.inherit')),
                  for (final value in field.value)
                    AppSelectOption(
                      value,
                      value == 'off'
                          ? t('tls.off')
                          : value == 'unsafe'
                          ? 'Native (unsafe)'
                          : value,
                    ),
                ],
                onChanged: (v) => setState(() => draft[field.key] = v),
              ),
            ],
            for (final field in {
              'suites': t('tls.suites'),
              'alpn': 'ALPN',
              if (node['transport']?['type'] == 'ws')
                'early': 'WS Early Data (B)',
            }.entries)
              TextFormField(
                key: ValueKey((tag, field.key)),
                initialValue: draft[field.key],
                onChanged: (v) => draft[field.key] = v,
                keyboardType: field.key == 'early'
                    ? TextInputType.number
                    : TextInputType.text,
                decoration: InputDecoration(
                  labelText: field.value,
                  hintText: t('tls.inherit'),
                ),
              ),
            const SizedBox(height: 12),
            Text(t('tls.next')),
            if (error != null)
              Text(
                error!,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: saving ? null : () => save(reset: true),
          child: Text(t('tls.reset')),
        ),
        TextButton(
          onPressed: saving ? null : () => Navigator.pop(context),
          child: Text(t('common.cancel')),
        ),
        FilledButton(
          onPressed: saving ? null : () => save(),
          child: Text(t('common.save')),
        ),
      ],
    );
  }
}
