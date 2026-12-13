import 'dart:convert';

import 'package:sing_box/sing_box.dart';
import 'package:yaml/yaml.dart';
import 'security.dart';
import 'node_tls.dart';
import 'subscription_profile.dart';
import 'clash_profile.dart';

/// Turns raw subscription content into sing-box outbound objects.
///
/// Delegates most formats to the plugin's [SingBoxShareLink.parseSubscription]
/// (sing-box config JSON, a JSON array of outbounds, SIP008, and share links —
/// plain or base64, i.e. the Shadowrocket / v2rayN / NekoBox style). The one
/// thing the plugin explicitly does not handle is **Clash YAML**, so this layer
/// detects a Clash document and converts its `proxies:` into sing-box outbounds
/// before handing anything over.
///
/// parse 保留旧的节点解析 API；实际导入使用 loadProfile/parseProfile，
/// 保存完整规则和策略组，无法保留语义时明确报错，不静默退化成节点列表。
abstract final class SubscriptionParser {
  /// 完整配置入口；不能用节点列表替代规则/策略组后再保存。
  static Map<String, dynamic> parseProfile(String content) {
    validateSubscriptionSize(content);
    final trimmed = content.replaceAll('\uFEFF', '').trim();
    if (trimmed.startsWith('{')) {
      final value = jsonDecode(trimmed);
      if (value is Map && value['proxies'] is List) {
        return preserveClashProfile(
          Map<String, dynamic>.from(value),
          _parseClash(trimmed),
        );
      }
      if (value is Map && value['outbounds'] is List) {
        return validateSubscriptionProfile(Map<String, dynamic>.from(value));
      }
    }
    if (_looksLikeClash(trimmed)) {
      final source = (_plain(loadYaml(trimmed)) as Map).cast<String, dynamic>();
      final nodes = _parseClash(trimmed);
      return preserveClashProfile(source, nodes);
    }
    return validateSubscriptionProfile({'outbounds': parse(content)});
  }

  /// provider 在导入/刷新时展开并随完整配置缓存，重启无需重新下载。
  static Future<Map<String, dynamic>> loadProfile(
    String content,
    Future<String> Function(String url, Map<String, String> headers) fetch,
  ) async {
    validateSubscriptionSize(content);
    dynamic value;
    try {
      value = _plain(loadYaml(content));
    } catch (_) {
      return parseProfile(content);
    }
    if (value is! Map ||
        (!value.containsKey('proxy-providers') &&
            !value.containsKey('rule-providers'))) {
      return parseProfile(content);
    }
    final source = value.cast<String, dynamic>();
    final proxyProviders = source['proxy-providers'] as Map? ?? {};
    final ruleProviders = source['rule-providers'] as Map? ?? {};
    if (proxyProviders.length + ruleProviders.length > 32) {
      throw const MobileSecurityException('msg.subscriptionTooLarge');
    }
    var total = content.length;
    Future<dynamic> payload(Map p) async {
      if (p['payload'] != null) return p['payload'];
      if (p['type'] != 'http' || p['url'] is! String) {
        throw const MobileConfigException('err.providerUnsupportedSource');
      }
      final headers = <String, String>{};
      for (final entry in (p['header'] as Map? ?? {}).entries) {
        final raw = entry.value;
        headers[entry.key.toString()] = raw is List
            ? raw.join(', ')
            : raw.toString();
      }
      final body = await fetch(p['url'], headers);
      validateSubscriptionSize(body);
      total += body.length;
      if (total > maxSubscriptionBytes) {
        throw const MobileSecurityException('msg.subscriptionTooLarge');
      }
      if (p['format'] == 'mrs' || p['format'] == 'binary') {
        throw const MobileConfigException('err.providerBinaryUnsupported');
      }
      if (p['format'] == 'text') {
        return body
            .split(RegExp(r'\r?\n'))
            .where((l) => l.trim().isNotEmpty && !l.trim().startsWith('#'))
            .toList();
      }
      final parsed = _plain(loadYaml(body));
      return parsed is Map ? (parsed['payload'] ?? parsed['proxies']) : parsed;
    }

    final providerNames = <String, List<String>>{};
    final proxies = <dynamic>[...(source['proxies'] as List? ?? [])];
    for (final entry in proxyProviders.entries) {
      final data = await payload(entry.value as Map);
      if (data is! List || data.any((n) => n is! Map)) {
        throw const MobileConfigException('err.invalidProxyProvider');
      }
      proxies.addAll(data);
      providerNames[entry.key.toString()] = data
          .map((n) => n['name'] as String)
          .toList();
    }
    source['proxies'] = proxies;
    for (final group in (source['proxy-groups'] as List? ?? []).cast<Map>()) {
      final uses =
          group['include-all'] == true || group['include-all-providers'] == true
          ? providerNames.keys.toList()
          : (group['use'] as List? ?? []).cast<String>();
      final names = <String>[
        ...(group['proxies'] as List? ?? []).cast<String>(),
      ];
      for (final name in uses) {
        if (!providerNames.containsKey(name)) {
          throw MobileConfigException('err.proxyProviderNotFound', {'name': name});
        }
        names.addAll(
          providerNames[name]!.where(
            (n) =>
                group['filter'] is! String ||
                RegExp(group['filter']).hasMatch(n),
          ),
        );
      }
      group['proxies'] = names.toSet().toList();
      group.remove('use');
    }
    for (final p in ruleProviders.values.cast<Map>()) {
      p['payload'] = await payload(p);
    }
    source.remove('proxy-providers');
    return parseProfile(jsonEncode(source));
  }

  /// Parse [content] into outbound objects (ready for
  /// `SingBoxConfigBuilder` / `connect`). Returns an empty list when nothing
  /// usable is found.
  static List<Map<String, dynamic>> parse(String content) {
    validateSubscriptionSize(content);
    final trimmed = content.trim();
    if (trimmed.isEmpty) return const [];

    if (_looksLikeClash(trimmed)) {
      final clash = _parseClash(trimmed);
      if (clash.isNotEmpty) {
        validateProxyOutbounds(clash);
        return clash;
      }
      // Fall through: a `proxies:`-less YAML or an all-unsupported list still
      // gets a chance at the generic parser below.
    }

    try {
      final outbounds = SingBoxShareLink.parseSubscription(
        content,
      ).map((o) => o.json).toList();
      for (final node in outbounds) {
        normalizeTls(node);
      }
      validateProxyOutbounds(outbounds);
      return outbounds;
    } on UnsupportedLinkOption catch (e) {
      throw MobileConfigException('tls.unsupported', {'detail': e.name});
    } on MobileConfigException {
      rethrow;
    } on MobileSecurityException {
      rethrow;
    } catch (_) {
      return const [];
    }
  }

  /// Heuristic: a Clash document is YAML (not JSON) with a `proxies:` block.
  static bool _looksLikeClash(String s) {
    if (s.startsWith('{') || s.startsWith('[')) return false; // JSON
    // A base64 blob is a single run without a YAML mapping colon.
    final hasProxiesKey = RegExp(
      r'^\s*proxies\s*:',
      multiLine: true,
    ).hasMatch(s);
    return hasProxiesKey;
  }

  static List<Map<String, dynamic>> _parseClash(String yamlText) {
    final dynamic doc;
    try {
      doc = loadYaml(yamlText);
    } catch (_) {
      return const [];
    }
    final root = _plain(doc);
    if (root is! Map) return const [];
    final proxies = root['proxies'];
    if (proxies is! List) return const [];

    final seen = <String>{};
    final result = <Map<String, dynamic>>[];
    for (final raw in proxies) {
      final p = _plain(raw);
      if (p is! Map) continue;
      final ob = _clashProxyToOutbound(p.cast<String, dynamic>());
      if (ob == null) continue;
      if (p['finalmask'] != null) {
        throw const MobileConfigException('tls.unsupported', {'detail': 'finalmask'});
      }
      normalizeTls(ob);
      ob['tag'] = _uniqueTag(
        (ob['tag'] as String?) ?? ob['type'] as String,
        seen,
      );
      result.add(ob);
    }
    return result;
  }

  static String _uniqueTag(String base, Set<String> seen) {
    final name = base.trim().isEmpty ? 'proxy' : base.trim();
    if (seen.add(name)) return name;
    var i = 2;
    while (!seen.add('$name ($i)')) {
      i++;
    }
    return '$name ($i)';
  }

  /// Convert one Clash proxy map into a sing-box outbound, or null if the type
  /// is not supported.
  static Map<String, dynamic>? _clashProxyToOutbound(Map<String, dynamic> m) {
    final type = (m['type'] ?? '').toString().toLowerCase();
    final name = (m['name'] ?? '').toString();
    final server = (m['server'] ?? '').toString();
    final port = _int(m['port']);
    if (server.isEmpty || port == null) return null;

    Map<String, dynamic> base() => {
      'tag': name,
      'server': server,
      'server_port': port,
    };

    switch (type) {
      case 'ss':
      case 'shadowsocks':
        final o = base()
          ..['type'] = 'shadowsocks'
          ..['method'] = (m['cipher'] ?? '').toString()
          ..['password'] = (m['password'] ?? '').toString();
        _applyPlugin(o, m);
        return o;
      case 'trojan':
        final o = base()
          ..['type'] = 'trojan'
          ..['password'] = (m['password'] ?? '').toString();
        _applyTls(o, m, defaultOn: true);
        _applyTransport(o, m);
        return o;
      case 'vmess':
        final o = base()
          ..['type'] = 'vmess'
          ..['uuid'] = (m['uuid'] ?? '').toString()
          ..['alter_id'] = _int(m['alterId']) ?? 0
          ..['security'] = (m['cipher'] ?? 'auto').toString();
        _applyTls(o, m, defaultOn: m['tls'] == true);
        _applyTransport(o, m);
        return o;
      case 'vless':
        final o = base()
          ..['type'] = 'vless'
          ..['uuid'] = (m['uuid'] ?? '').toString();
        final flow = (m['flow'] ?? '').toString();
        if (flow.isNotEmpty) o['flow'] = flow;
        _applyTls(o, m, defaultOn: m['tls'] == true);
        _applyTransport(o, m);
        return o;
      case 'hysteria2':
      case 'hy2':
        final o = base()
          ..['type'] = 'hysteria2'
          ..['password'] = (m['password'] ?? m['auth'] ?? '').toString();
        final obfs = m['obfs'];
        if (obfs != null && obfs.toString().isNotEmpty) {
          o['obfs'] = {
            'type': obfs.toString(),
            'password': (m['obfs-password'] ?? '').toString(),
          };
        }
        _applyTls(o, m, defaultOn: true);
        return o;
      case 'tuic':
        final o = base()
          ..['type'] = 'tuic'
          ..['uuid'] = (m['uuid'] ?? '').toString()
          ..['password'] = (m['password'] ?? '').toString();
        final cc = (m['congestion-controller'] ?? '').toString();
        if (cc.isNotEmpty) o['congestion_control'] = cc;
        _applyTls(o, m, defaultOn: true);
        return o;
      case 'socks5':
      case 'socks':
        final o = base()..['type'] = m['tls'] == true ? 'socks-tls' : 'socks';
        if (m['tls'] == true) _applyTls(o, m, defaultOn: true);
        if (m['username'] != null) o['username'] = m['username'].toString();
        if (m['password'] != null) o['password'] = m['password'].toString();
        return o;
      case 'http':
      case 'https':
        final o = base()..['type'] = 'http';
        if (m['username'] != null) o['username'] = m['username'].toString();
        if (m['password'] != null) o['password'] = m['password'].toString();
        if (type == 'https' || m['tls'] == true) {
          _applyTls(o, m, defaultOn: true);
        }
        return o;
      default:
        return null;
    }
  }

  /// Shadowsocks obfs / v2ray-plugin, expressed as a sing-box plugin string.
  static void _applyPlugin(Map<String, dynamic> o, Map<String, dynamic> m) {
    final plugin = (m['plugin'] ?? '').toString();
    if (plugin.isEmpty) return;
    final opts = _plain(m['plugin-opts']);
    if (plugin == 'obfs' && opts is Map) {
      final mode = (opts['mode'] ?? 'http').toString();
      final host = (opts['host'] ?? '').toString();
      o['plugin'] = 'obfs-local';
      o['plugin_opts'] = 'obfs=$mode${host.isEmpty ? '' : ';obfs-host=$host'}';
    } else if ((plugin == 'v2ray-plugin') && opts is Map) {
      final mode = (opts['mode'] ?? 'websocket').toString();
      final host = (opts['host'] ?? '').toString();
      final path = (opts['path'] ?? '').toString();
      final tls = opts['tls'] == true;
      o['plugin'] = 'v2ray-plugin';
      o['plugin_opts'] = [
        'mode=$mode',
        if (tls) 'tls',
        if (host.isNotEmpty) 'host=$host',
        if (path.isNotEmpty) 'path=$path',
      ].join(';');
    }
  }

  static void _applyTls(
    Map<String, dynamic> o,
    Map<String, dynamic> m, {
    required bool defaultOn,
  }) {
    final on = m['tls'] == true || defaultOn;
    if (!on) return;
    final tls = <String, dynamic>{'enabled': true};
    final sni = (m['servername'] ?? m['sni'] ?? m['server'] ?? '').toString();
    if (sni.isNotEmpty) tls['server_name'] = sni;
    if (m['skip-cert-verify'] == true) tls['insecure'] = true;
    final alpn = _plain(m['alpn']);
    if (alpn is List && alpn.isNotEmpty) {
      tls['alpn'] = alpn.map((e) => e.toString()).toList();
    }
    final suites = m['cipher-suites'] ?? m['cipherSuites'] ?? m['cipher_suites'] ?? m['ciphersuites'];
    if (suites != null) tls['cipher_suites'] = suites;
    final fp = (m['client-fingerprint'] ?? '').toString();
    if (fp.isNotEmpty) tls['utls'] = {'enabled': true, 'fingerprint': fp};
    final reality = _plain(m['reality-opts']);
    if (reality is Map) {
      tls['reality'] = {
        'enabled': true,
        'public_key': (reality['public-key'] ?? '').toString(),
        'short_id': (reality['short-id'] ?? '').toString(),
      };
      tls['utls'] ??= {
        'enabled': true,
        'fingerprint': fp.isEmpty ? 'chrome' : fp,
      };
    }
    o['tls'] = tls;
  }

  static void _applyTransport(Map<String, dynamic> o, Map<String, dynamic> m) {
    final net = (m['network'] ?? '').toString().toLowerCase();
    switch (net) {
      case 'ws':
        final ws = _plain(m['ws-opts']) as Map? ?? {};
        final headers = _plain(ws['headers'] ?? m['ws-headers']);
        final host = headers is Map ? headers['Host'] ?? headers['host'] : m['host'];
        final early = ws['max-early-data']?.toString();
        final header = ws['early-data-header-name']?.toString();
        final transport = buildTransport(
          network: 'ws', link: '', host: host?.toString(),
          path: (ws['path'] ?? m['ws-path'])?.toString(),
          earlyData: early, earlyHeader: header,
        )!;
        if (early != null) setEarlyData(transport, early, header);
        o['transport'] = transport;
        break;
      case 'grpc':
        final t = <String, dynamic>{'type': 'grpc'};
        final g = _plain(m['grpc-opts']);
        if (g is Map && g['grpc-service-name'] != null) {
          t['service_name'] = g['grpc-service-name'].toString();
        }
        o['transport'] = t;
        break;
      case 'h2':
      case 'http':
        final t = <String, dynamic>{'type': 'http'};
        final h = _plain(m['h2-opts'] ?? m['http-opts']);
        if (h is Map) {
          final path = h['path'];
          if (path is List && path.isNotEmpty) {
            t['path'] = path.first.toString();
          } else if (path != null) {
            t['path'] = path.toString();
          }
          final host = h['host'] ?? h['Host'];
          if (host is List) {
            t['host'] = host.map((e) => e.toString()).toList();
          } else if (host != null) {
            t['host'] = [host.toString()];
          }
        }
        o['transport'] = t;
        break;
    }
  }

  static int? _int(Object? v) {
    if (v is int) return v;
    if (v is num) return v.toInt();
    return int.tryParse(v?.toString() ?? '');
  }

  /// Recursively convert YAML nodes (YamlMap/YamlList) into plain Dart
  /// Map/List/scalars so the rest of the converter is YAML-agnostic.
  static Object? _plain(Object? node) {
    var visited = 0;
    Object? walk(Object? value, int depth) {
      if (depth > 32 || ++visited > 100000) {
        throw const MobileSecurityException('msg.unsafeSubscription');
      }
      if (value is YamlMap) {
        return value.map((k, v) => MapEntry(k.toString(), walk(v, depth + 1)));
      }
      if (value is YamlList) {
        return value.map((v) => walk(v, depth + 1)).toList();
      }
      if (value is YamlScalar) return value.value;
      return value;
    }

    return walk(node, 0);
  }
}

/// A test seam: re-export JSON helpers if callers want to inspect results.
String encodeOutbounds(List<Map<String, dynamic>> outbounds) =>
    jsonEncode(outbounds);
