import 'dart:convert';
import 'package:sing_box/sing_box.dart';
import 'security.dart';

typedef Profile = Map<String, dynamic>;

List<Profile> profileNodes(Profile config) =>
    (config['outbounds'] as List? ?? [])
        .whereType<Map>()
        .where(
          (o) => !const {
            'direct',
            'block',
            'dns',
            'selector',
            'urltest',
            'clash-url-test',
            'clash-fallback',
            'clash-load-balance',
          }.contains(o['type']),
        )
        .map((o) => Map<String, dynamic>.from(o))
        .toList();

// 配置保留规则/DNS/策略关系，监听器和控制 API 仍由客户端生成。
Profile validateSubscriptionProfile(Profile input) {
  final config = jsonDecode(jsonEncode(input)) as Profile;
  config.removeWhere(
    (k, v) => !const {
      'outbounds',
      'endpoints',
      'route',
      'dns',
      'http_clients',
    }.contains(k),
  );
  validateProxyOutbounds(profileNodes(config));
  if (utf8.encode(jsonEncode(config)).length > maxSubscriptionBytes) {
    throw const MobileSecurityException('msg.subscriptionTooLarge');
  }
  final outs = (config['outbounds'] as List? ?? [])
      .map((o) => Map<String, dynamic>.from(o as Map))
      .toList();
  final byTag = <String, Profile>{};
  for (final o in outs) {
    final tag = o['tag'];
    if (tag is! String || tag.isEmpty || byTag.containsKey(tag)) {
      throw const FormatException('订阅出站标签为空或重复');
    }
    byTag[tag] = o;
    if (o['type'] == 'dns') throw const FormatException('订阅包含已移除的 dns 出站');
    if (const {
      'direct',
      'block',
      'selector',
      'urltest',
      'clash-url-test',
      'clash-fallback',
      'clash-load-balance',
    }.contains(o['type'])) {
      const allowed = {
        'type',
        'tag',
        'outbounds',
        'default',
        'interrupt_exist_connections',
        'url',
        'interval',
        'tolerance',
        'idle_timeout',
        'strategy',
        'hash_key',
        'timeout',
        'lazy',
        'disable_udp',
        'expected_status',
      };
      if (o.keys.any((k) => !allowed.contains(k))) {
        throw const FormatException('不支持该移动端策略选项');
      }
    }
  }
  final visiting = <String>{}, visited = <String>{};
  void visit(String tag) {
    if (!byTag.containsKey(tag)) throw FormatException('订阅引用不存在的出站：$tag');
    if (visiting.contains(tag) || visiting.length >= 64) {
      throw const FormatException('订阅策略组存在循环或嵌套过深');
    }
    if (!visited.add(tag)) return;
    visiting.add(tag);
    final o = byTag[tag]!;
    if (o['outbounds'] is List) {
      final members = (o['outbounds'] as List).cast<String>();
      if (members.isEmpty ||
          (o['default'] != null && !members.contains(o['default']))) {
        throw const FormatException('订阅策略组为空或默认节点无效');
      }
      for (final child in members) {
        visit(child);
      }
    }
    if (o['detour'] is String) visit(o['detour']);
    visiting.remove(tag);
  }

  for (final tag in byTag.keys) {
    visit(tag);
  }
  // 规则允许进程路径作为匹配值，但禁止从订阅读取本地文件/执行插件。
  var count = 0;
  void inspect(dynamic value, int depth) {
    if (depth > 32 || ++count > 100000) {
      throw const MobileSecurityException('msg.unsafeSubscription');
    }
    if (value is List) {
      for (final x in value) {
        inspect(x, depth + 1);
      }
    }
    if (value is Map) {
      for (final entry in value.entries) {
        final key = entry.key.toString();
        if ((key.endsWith('_path') ||
                key.endsWith('_paths') ||
                key.endsWith('_file') ||
                key.endsWith('_files') ||
                key.endsWith('_directory')) &&
            !const {'process_path', 'process_path_regex'}.contains(key)) {
          throw const MobileSecurityException('msg.unsafeSubscription');
        }
        if (const {
          'command',
          'script',
          'plugin',
          'plugin_opts',
          'acme',
          'include',
          'certificate_path',
          'key_path',
          'path',
          'directory',
          'netns',
          'output',
        }.contains(key)) {
          // HTTP DNS 的 path 是 URL 路径，规则集的 path 则是本地文件。
          if (!(key == 'path' &&
              const {'https', 'h3'}.contains(value['type']))) {
            throw const MobileSecurityException('msg.unsafeSubscription');
          }
        }
        if (key == 'outbound' &&
            entry.value is String &&
            !byTag.containsKey(entry.value)) {
          throw FormatException('规则引用不存在的出站：${entry.value}');
        }
        inspect(entry.value, depth + 1);
      }
      if (value['type'] == 'remote') {
        final uri = Uri.tryParse(value['url']?.toString() ?? '');
        if (uri == null ||
            !const {'http', 'https'}.contains(uri.scheme) ||
            uri.host.isEmpty ||
            uri.userInfo.isNotEmpty) {
          throw const MobileSecurityException('msg.unsafeSubscription');
        }
      }
      if (value['type'] == 'local' && value.containsKey('path')) {
        throw const MobileSecurityException('msg.unsafeSubscription');
      }
    }
  }

  inspect(config['route'], 0);
  inspect(config['dns'], 0);
  inspect(config['http_clients'], 0);
  final finalTag = (config['route'] as Map?)?['final'];
  if (finalTag != null && !byTag.containsKey(finalTag)) {
    throw const FormatException('默认出口不存在');
  }
  if (config['endpoints'] != null) {
    throw const FormatException('移动订阅暂不支持 endpoints，请使用代理出站格式');
  }
  return config;
}

class MobileProfile {
  MobileProfile(this.config, this.selector, this.autoSelector, this.root);
  final Profile config;
  final String selector, autoSelector, root;

  // 只改变主出口中的 selector 路径，独立媒体组和 urltest 的选择不被覆盖。
  List<(String, String)> select(String tag) {
    final byTag = {
      for (final o in (config['outbounds'] as List).cast<Profile>())
        o['tag'] as String: o,
    };
    List<(String, String)>? path(String current, Set<String> seen) {
      if (current == tag) return [];
      if (!seen.add(current)) return null;
      final group = byTag[current];
      if (group?['type'] != 'selector') return null;
      for (final child in (group!['outbounds'] as List).cast<String>()) {
        final next = path(child, {...seen});
        if (next != null) return [...next, (current, child)];
      }
      return null;
    }

    final changes =
        path(root, {}) ??
        (throw const FormatException('当前订阅主策略不包含该节点，不能覆盖独立分流策略'));
    if (!changes.any((step) => step.$1 == selector)) {
      changes.add((selector, tag));
    }
    for (final (group, member) in changes) {
      byTag[group]!['default'] = member;
    }
    return changes;
  }
}

MobileProfile buildMobileProfile(
  Profile source, {
  String? selectedTag,
  SingBoxConfigOptions options = const SingBoxConfigOptions(),
  SingBoxRoutingRules rules = const SingBoxRoutingRules(),
}) {
  final input = validateSubscriptionProfile(source);
  final nodes = profileNodes(input);
  if (nodes.isEmpty) throw const FormatException('订阅中没有可用节点');
  final tags = <String>{
    for (final items in [
      input['outbounds'],
      input['dns']?['servers'],
      input['route']?['rule_set'],
      input['http_clients'],
    ])
      if (items is List)
        ...items.whereType<Map>().map((o) => o['tag']).whereType<String>(),
  };
  var prefix = 'clashnova-mobile-';
  var suffix = 0;
  while (tags.any((tag) => tag.startsWith(prefix))) {
    prefix = 'clashnova-mobile-${++suffix}-';
  }
  // 从同一构建器获取平台 TUN/DNS 默认值，使用独立命名空间避免和订阅标签碰撞。
  final generated = SingBoxConfigBuilder(options).build([
    {'type': 'socks', 'tag': 'seed', 'server': '127.0.0.1', 'server_port': 9},
  ]);
  dynamic rename(dynamic v) {
    if (v is String &&
        const {
          'proxy',
          'auto',
          'direct',
          'dns-remote',
          'dns-direct',
          'dns-local',
          'dns-fakeip',
          'tun-in',
          'seed',
        }.contains(v)) {
      return '$prefix$v';
    }
    if (v is List) return v.map(rename).toList();
    if (v is Map) return v.map((k, v) => MapEntry(k, rename(v)));
    return v;
  }

  final cfg = Map<String, dynamic>.from(rename(generated) as Map);
  final selector = '${prefix}proxy', auto = '${prefix}auto';
  final nodeTags = nodes.map((o) => o['tag'] as String).toList();
  final originals = (input['outbounds'] as List).cast<Profile>();
  cfg['outbounds'] = [
    {
      'type': 'selector',
      'tag': selector,
      'outbounds': [auto, ...nodeTags],
      'default': auto,
    },
    {
      'type': 'urltest',
      'tag': auto,
      'outbounds': nodeTags,
      'url': 'https://www.gstatic.com/generate_204',
      'interval': '3m',
    },
    {'type': 'direct', 'tag': '${prefix}direct'},
    ...originals,
  ];
  final importedRoute = Map<String, dynamic>.from(input['route'] as Map? ?? {});
  final root =
      (importedRoute['final'] as String?) ??
      ((originals.where((o) => o['type'] == 'selector').firstOrNull?['tag']
              as String?) ??
          selector);
  final generatedRoute = cfg['route'] as Map;
  cfg['route'] = {
    ...generatedRoute,
    ...importedRoute,
    'final': root,
    'auto_detect_interface': true,
    'rules': [
      {'action': 'sniff'},
      {'protocol': 'dns', 'action': 'hijack-dns'},
      {'clash_mode': 'Direct', 'outbound': '${prefix}direct'},
      {'clash_mode': 'Global', 'outbound': selector},
      ...(importedRoute['rules'] as List? ?? []),
    ],
  };
  if (input['dns'] != null) {
    cfg['dns'] = input['dns'];
    final servers = (cfg['dns']['servers'] as List? ?? []);
    if (importedRoute['default_domain_resolver'] == null) {
      if (servers.length == 1) {
        cfg['route']['default_domain_resolver'] = servers.first['tag'];
      } else {
        servers.add({'type': 'local', 'tag': '${prefix}bootstrap'});
        cfg['dns']['servers'] = servers;
        cfg['route']['default_domain_resolver'] = '${prefix}bootstrap';
      }
    }
  }
  if (input['http_clients'] != null) {
    cfg['http_clients'] = input['http_clients'];
  }
  SingBoxDnsServer.migrateLegacyBlock(cfg['dns'] as Profile);
  for (final node in profileNodes(cfg)) {
    // 旧拨号策略改为 resolver 选项，不能直接删掉 IPv4/IPv6 偏好。
    final strategy = node.remove('domain_strategy');
    if (strategy != null && strategy != 'as_is') {
      node['domain_resolver'] ??= {
        'server': cfg['route']['default_domain_resolver'],
        'strategy': strategy,
      };
    }
    final index = (cfg['outbounds'] as List).indexWhere(
      (o) => o['tag'] == node['tag'],
    );
    cfg['outbounds'][index] = node;
  }
  // 远程规则集使用显式 HTTP 客户端，保留下载出口；不回退成意外直连。
  for (final rs in (cfg['route']['rule_set'] as List? ?? []).whereType<Map>()) {
    if (rs['type'] != 'remote') continue;
    final detour = rs.remove('download_detour');
    if (detour != null && rs['http_client'] != null) {
      throw const FormatException('规则集下载出口冲突');
    }
    if (detour != null || (cfg['http_clients'] as List? ?? []).isEmpty) {
      rs.putIfAbsent(
        'http_client',
        () => detour != null ? {'detour': detour} : {'default_outbound': true},
      );
    }
  }
  final profile = MobileProfile(
    SingBoxConfigBuilder(options).apply(cfg, rules: rules),
    selector,
    auto,
    root,
  );
  if (selectedTag != null) profile.select(selectedTag);
  return profile;
}
