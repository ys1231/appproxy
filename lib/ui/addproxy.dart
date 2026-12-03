import 'dart:async';
import 'dart:io';

import 'package:appproxy/data/common.dart';
import 'package:appproxy/data/ebpf_options.dart';
import 'package:appproxy/data/ebpf_proxy_data.dart';
import 'package:appproxy/data/proxy_config_data.dart';
import 'package:appproxy/events/debounce.dart';
import 'package:appproxy/generated/l10n.dart';
import 'package:appproxy/ui/ebpf_options_page.dart';
import 'package:flutter/material.dart';

/// 添加/修改代理配置表单：无保存按钮，修改即实时写入 proxyConfig.json。
/// 编辑态按名称覆盖写；新增态填齐必填项后自动创建条目，改名迁移旧条目。
class AddProxyWidget extends StatefulWidget {
  AddProxyWidget({super.key, required this.onData});

  Map<String, dynamic> onData = {};

  /// 创建 State
  @override
  State<AddProxyWidget> createState() => _AddProxyWidgetState();
}

class _AddProxyWidgetState extends State<AddProxyWidget> {
  // ---- 实时保存 ----
  final ProxyConfigData _proxyConfigData = ProxyConfigData();
  static const _persistDelay = Duration(milliseconds: 400);
  Timer? _persistTimer;
  bool _dirty = false;
  bool _popping = false;
  String _persistedName = ''; // 新增态已建条目的名称
  Future<void> _writeChain = Future.value(); // 串行写盘，防读-改-写交错

  final TextEditingController _controller_proxyName = TextEditingController();
  final TextEditingController _controller_proxyType = TextEditingController();
  final TextEditingController _controller_proxyHost = TextEditingController();
  final TextEditingController _controller_proxyPort = TextEditingController();
  final TextEditingController _controller_proxyUser = TextEditingController();
  final TextEditingController _controller_proxyPass = TextEditingController();

  final Debounce _debounce = Debounce(const Duration(seconds: 1));

  // 默认title 添加代理配置 false 为修改
  var isDefaultTitle = true;

  // ---- eBPF 透明代理（root）----
  // 开关表示「本条配置是否走 sing-box(eBPF)」。开关状态**存在设置侧**（AppSetings.ebpfProfiles，
  // 按配置名记录），不写进 proxyConfig.json —— 这样备份/恢复代理配置不会把引擎标记带到别的设备。
  // 是否可点由本机检测结果（原生 support.json 缓存）决定：打开页面时读缓存，不跑 root 命令（秒开）。
  bool _ebpfEnabled = false;
  bool _ebpfTouched = false; // 用户动过开关后，加载结果不回写覆盖
  EbpfSupportStatus _ebpfSupport = const EbpfSupportStatus();
  bool _ebpfSupportLoaded = false;

  // ---- eBPF 可调项（仅影响 eBPF 引擎；**写进 proxyConfig.json，跟随备份/恢复**）----
  // ebpfDataPlane: 数据面 cgroup / socket_assign（旧值 tc 已废弃）。
  //                空字符串 = 未显式选择，按本机检测能力选默认（cgroup 优先）
  // ebpfNetwork:   all = TCP+UDP 都接管（默认）；tcp = 只接管 TCP；udp = 只接管 UDP
  String _ebpfDataPlane = '';

  // 空字符串 = 未显式选择（自动，默认 all）。**保存时保持空串**，不要写推导值，
  // 这样切换代理类型时仍能保持「自动」语义。
  String _ebpfNetwork = '';

  // eBPF 高级选项（接管/DNS/兼容/JSON 覆盖），在「eBPF 高级选项」二级页编辑。
  // 空 = 全自动默认；所有键跟随 proxyConfig.json 备份/恢复。
  EbpfAdvancedOptions _ebpfAdvanced = EbpfAdvancedOptions();

  /// 初始化：编辑态回填已有配置；读取本机检测缓存（决定 eBPF 开关能否点）
  @override
  void initState() {
    super.initState();
    _persistedName = widget.onData.isNotEmpty
        ? (widget.onData['proxyName'] ?? '').toString()
        : '';

    if (widget.onData.isNotEmpty) {
      _controller_proxyName.text = widget.onData['proxyName'];
      _controller_proxyType.text = widget.onData['proxyType'];
      _controller_proxyHost.text = widget.onData['proxyHost'];
      _controller_proxyPort.text = widget.onData['proxyPort'];
      _controller_proxyUser.text = widget.onData['proxyUser'];
      _controller_proxyPass.text = widget.onData['proxyPass'];
      // 旧配置没有这些键时回落默认值：数据面空 = 按本机能力，网络空 = 自动(all)
      final savedPlane = (widget.onData['ebpfDataPlane'] ?? '').toString().trim().toLowerCase();
      final migratedPlane = savedPlane == 'tc' ? 'socket_assign' : savedPlane; // 旧配置兼容
      // 与 network 一致做白名单清洗：tc→socket_assign、空→空(自动)、仅接受
      // cgroup/socket_assign；其它非法值（手工编辑/异常备份）回落空串(自动)，
      // 避免作为 DropdownButton.value 触发断言、保存时又写回非法值
      _ebpfDataPlane =
          const {'cgroup', 'socket_assign'}.contains(migratedPlane) ? migratedPlane : '';
      final savedNetwork = (widget.onData['ebpfNetwork'] ?? '').toString().trim().toLowerCase();
      // 非法旧值按自动处理，避免下拉框拿到不存在的选项而断言失败
      _ebpfNetwork = const {'all', 'tcp', 'udp'}.contains(savedNetwork) ? savedNetwork : '';
      // 高级选项（接管/DNS/兼容/JSON 覆盖）：非法值在模型内部已回落默认
      _ebpfAdvanced = EbpfAdvancedOptions.fromProxyConfig(widget.onData);
      debugPrint('addproxy init: 回填 eBPF 可调项 dataPlane=$_ebpfDataPlane '
          'network=$_ebpfNetwork advancedDefault=${_ebpfAdvanced.isAllDefault}');
      isDefaultTitle = false;
    } else {
      isDefaultTitle = true;
    }
    _loadEbpfState();
  }

  /// 读「本机检测结果（缓存）」+「本条配置的引擎标记（设置侧）」
  Future<void> _loadEbpfState() async {
    try {
      final support = await EbpfProxyData.getSupportStatus();
      final profiles = await AppSetings.getEbpfProfiles();
      if (!mounted) return;
      setState(() {
        _ebpfSupport = support;
        if (!_ebpfTouched) {
          _ebpfEnabled = profiles.contains(widget.onData['proxyName']);
        }
        _ebpfSupportLoaded = true;
      });
      // 加载期间的落盘可能用了未解析的默认值，补写覆盖
      _schedulePersist();
    } catch (e) {
      debugPrint("_loadEbpfState: $e");
      if (mounted) {
        setState(() => _ebpfSupportLoaded = true);
      }
    }
  }

  /// 实际生效的接管网络：未显式选择时默认 all（http/socks5 相同）。
  /// 显式值原样使用；保存时写回的仍是 [_ebpfNetwork]（空 = 自动）。
  String get _effectiveNetwork => _ebpfNetwork.isEmpty ? 'all' : _ebpfNetwork;

  /// 实际生效的数据面：
  ///  - 未显式选择（空）→ 按本机检测能力，cgroup 优先，其次 socket_assign；
  ///  - 旧值 tc → socket_assign；
  ///  - 显式选择但本机不支持 → 切到另一个可用项（避免生成必然启动失败的配置）。
  String get _effectiveDataPlane {
    var plane = _ebpfDataPlane;
    if (plane == 'tc') plane = 'socket_assign'; // 兜底：init 已迁移
    if (plane.isEmpty) {
      if (_ebpfSupport.cgroup) return 'cgroup';
      if (_ebpfSupport.socketAssign) return 'socket_assign';
      // 未检测/未知时先展示 cgroup；真正启动前有检测拦截
      return 'cgroup';
    }
    if (!_ebpfSupportLoaded) return plane;
    if (plane == 'cgroup' && !_ebpfSupport.cgroup && _ebpfSupport.socketAssign) {
      return 'socket_assign';
    }
    if (plane == 'socket_assign' && !_ebpfSupport.socketAssign && _ebpfSupport.cgroup) {
      return 'cgroup';
    }
    return plane;
  }

  /// 释放：销毁输入防抖计时器；未落盘改动兜底写出
  @override
  void dispose() {
    _persistTimer?.cancel();
    // 兜底写盘读控制器文本，必须在控制器释放之前
    if (_dirty) _persist();
    _debounce.dispose();
    _controller_proxyName.dispose();
    _controller_proxyType.dispose();
    _controller_proxyHost.dispose();
    _controller_proxyPort.dispose();
    _controller_proxyUser.dispose();
    _controller_proxyPass.dispose();
    super.dispose();
  }

  /// 组装当前表单为配置条目；必填缺失或 type/port 非法返回 null（不落盘）
  Map<String, dynamic>? _buildConfigMap() {
    final config = <String, String>{
      'proxyName': _controller_proxyName.text,
      'proxyType': _controller_proxyType.text.trim().toLowerCase(),
      'proxyHost': _controller_proxyHost.text.trim(),
      'proxyPort': _controller_proxyPort.text.trim(),
    };
    if (config.values.any((v) => v.isEmpty)) return null;
    final port = int.tryParse(config['proxyPort']!);
    final typeOk =
        config['proxyType'] == 'http' || config['proxyType'] == 'socks5';
    if (!typeOk || port == null || port < 1 || port > 65535) return null;
    config['proxyUser'] = _controller_proxyUser.text;
    config['proxyPass'] = _controller_proxyPass.text;
    final result = <String, dynamic>{...config};
    result['ebpfDataPlane'] = _effectiveDataPlane;
    result['ebpfNetwork'] = _ebpfNetwork;
    result.addAll(_ebpfAdvanced.toProxyConfigEntries());
    return result;
  }

  /// 实时写盘：编辑态按名称覆盖；新增态必填齐全才建条目，改名同一次写盘迁移，
  /// 名称清空删除已建条目；引擎标记同步写设置侧。
  Future<void> _persistNow() async {
    _dirty = false;
    final name = _controller_proxyName.text;
    final isEdit = widget.onData.isNotEmpty;
    final map = _buildConfigMap();

    if (!isEdit) {
      if (name.isEmpty) {
        if (_persistedName.isNotEmpty) {
          await AppSetings.setEbpfProfile(_persistedName, false);
          await _proxyConfigData.removeProxyConfigByName(_persistedName);
          _persistedName = '';
        }
        return;
      }
      if (map == null) return; // 必填未齐：不建条目
      final renameFrom = _persistedName.isNotEmpty && _persistedName != name
          ? _persistedName
          : null;
      if (renameFrom != null) {
        await AppSetings.setEbpfProfile(renameFrom, false);
      }
      await _proxyConfigData.upsertProxyConfig(map, removeName: renameFrom);
      _persistedName = name;
      await AppSetings.setEbpfProfile(name, _ebpfEnabled);
      return;
    }

    await AppSetings.setEbpfProfile(name, _ebpfEnabled);
    if (map == null) return;
    await _proxyConfigData.upsertProxyConfig(map);
  }

  void _schedulePersist() {
    _dirty = true;
    _persistTimer?.cancel();
    _persistTimer = Timer(_persistDelay, () => _persist());
  }

  void _persist() {
    _writeChain = _writeChain
        .then((_) => _persistNow())
        .catchError((Object e) {
      _dirty = true; // 写盘失败恢复脏标记，dispose 兜底再试一次
      debugPrint('addproxy persist failed: $e');
    });
  }

  /// 返回前同步落盘再 pop，保证列表页重读时拿到最新内容
  Future<void> _flushBeforePop() async {
    if (_popping) return;
    _popping = true;
    _persistTimer?.cancel();
    if (_dirty) _persist();
    await _writeChain;
    if (mounted) Navigator.of(context).pop();
  }

  /// 构建表单：名称 → 类型 → 地址 → 端口 → 账号/密码 → eBPF 开关
  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, result) async {
        if (didPop) return;
        await _flushBeforePop();
      },
      child: Scaffold(
        appBar: AppBar(
          title: Text(
              isDefaultTitle ? S.of(context).text_add_proxy : S.of(context).text_modify_config),
          // backgroundColor: const Color.fromRGBO(142, 0, 244, 1.0),
          backgroundColor: Theme.of(context).primaryColor,
        ),
        body: Container(
            color: Theme.of(context).canvasColor,
            // 获取当前设备的屏幕高度,解决Column没有充满屏幕出现白色问题
            height: MediaQuery.of(context).size.height,
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(20.0),
              child: Column(
                // 设置UI布局中子元素的主轴线对齐方式
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  TextField(
                      readOnly: widget.onData.isNotEmpty,
                      controller: _controller_proxyName,
                      decoration: InputDecoration(
                        labelText: S.of(context).text_config_name,
                        border: const OutlineInputBorder(),
                      ),
                      onChanged: (_) => _schedulePersist(),
                      onTap: () {
                        if (widget.onData.isNotEmpty) {
                          ScaffoldMessenger.of(context).showSnackBar(SnackBar(
                              content: Text(S.of(context).text_config_cannot_be_modified),
                              backgroundColor: Colors.purple.withOpacity(0.4)));
                        }
                      }),
                  const SizedBox(height: 20.0),
                  ProxyType(
                    controller: _controller_proxyType,
                    onChanged: _schedulePersist,
                  ),
                  const SizedBox(height: 20.0),
                  TextField(
                    controller: _controller_proxyHost,
                    decoration: InputDecoration(
                      labelText: S.of(context).text_proxy_addr,
                      border: const OutlineInputBorder(),
                    ),
                    onChanged: (value) {
                      // 校验只能输入ip地址
                      // if (value.isNotEmpty &&
                      //     !RegExp(r'^[0-9.]+$').hasMatch(value)) {
                      //   _controller_proxyHost.text =
                      //       value.substring(0, value.length - 1);
                      // }
                      _debounce.call(context, checkConnect);
                      _schedulePersist();
                    },
                  ),
                  const SizedBox(height: 20.0),
                  TextField(
                    controller: _controller_proxyPort,
                    decoration: InputDecoration(
                      labelText: S.of(context).text_proxy_port,
                      border: const OutlineInputBorder(),
                    ),
                    onChanged: (value) {
                      // 校验只能输入数字
                      if (value.isNotEmpty && !RegExp(r'^[0-9]+$').hasMatch(value)) {
                        _controller_proxyPort.text = value.substring(0, value.length - 1);
                      }
                      _debounce.call(context, checkConnect);
                      _schedulePersist();
                    },
                  ),
                  const SizedBox(height: 20.0),
                  TextField(
                    controller: _controller_proxyUser,
                    decoration: InputDecoration(
                      labelText: S.of(context).text_proxy_username,
                      border: const OutlineInputBorder(),
                    ),
                    onChanged: (_) => _schedulePersist(),
                  ),
                  const SizedBox(height: 20.0),
                  TextField(
                    // 设置密码输入框的配置
                    // 控制器，用于管理输入框的文本状态
                    controller: _controller_proxyPass,
                    // 是否隐藏密码字符
                    obscureText: true,
                    // 用于隐藏密码的字符，默认为"*"
                    obscuringCharacter: "*",
                    decoration: InputDecoration(
                      // 输入框的标签文本
                      labelText: S.of(context).text_proxy_passworld,
                      // 输入框的边框样式
                      border: const OutlineInputBorder(),
                    ),
                    onChanged: (_) => _schedulePersist(),
                  ),
                  const SizedBox(height: 20.0),
                  _buildEbpfSwitch(context),
                ],
              ),
            )))
    );
  }

  /// eBPF 透明代理开关（root）。
  ///
  /// 行为约定：
  ///  - 开关是否可点**只由本机检测结果**决定（原生 support.json 缓存，打开页面时读取，秒开）；
  ///  - 开关状态存设置侧（AppSetings.ebpfProfiles，按配置名），不写进 proxyConfig.json，
  ///    因此不会跟着代理配置的备份/恢复跑到别的设备上；
  ///  - 检测按钮在「设置 → eBPF 透明代理」，这里只显示状态与原因。
  Widget _buildEbpfSwitch(BuildContext context) {
    final s = S.of(context);
    final supported = _ebpfSupport.supported;
    String status;
    if (!_ebpfSupportLoaded) {
      status = s.ebpf_status_loading;
    } else if (!_ebpfSupport.root) {
      status = s.ebpf_status_no_root;
    } else if (_ebpfSupport.neverChecked) {
      status = s.ebpf_status_never_checked;
    } else if (supported) {
      status = '${s.ebpf_status_supported} (${_ebpfSupport.cgroup ? "cgroup" : "socket_assign"})';
    } else {
      final reasons = _ebpfSupport.reasons.take(2).join('; ');
      status =
          reasons.isEmpty ? s.ebpf_status_unsupported : '${s.ebpf_status_unsupported}: $reasons';
    }
    return Card(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            height: 50.0,
            padding: const EdgeInsets.only(left: 10.0, right: 10.0),
            child: Row(
              children: [
                Expanded(child: Text(s.ebpf_engine_title)),
                Switch(
                  value: _ebpfEnabled,
                  // 只有检测通过才可点；不支持时置灰
                  onChanged: supported
                      ? (bool value) {
                          setState(() {
                            _ebpfEnabled = value;
                            _ebpfTouched = true;
                          });
                          _schedulePersist();
                        }
                      : null,
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.only(left: 10.0, right: 10.0, bottom: 10.0),
            child: Text(
              status,
              style: TextStyle(
                fontSize: 12.0,
                color: supported ? Colors.green : Colors.orange,
              ),
            ),
          ),
          // 开启 eBPF 后才显示可调项：数据面 / 接管网络 / DNS 解析。
          // 目的是兼容性兜底 —— 不同机型内核能力、不同上游代理对 UDP 的支持都不同，
          // 出问题时可切换组合（如 http 代理 + 仅 TCP、或换 DoH）直到可用
          if (_ebpfEnabled && supported) ...[
            _ebpfOptionRow(
              label: S.of(context).ebpf_opt_data_plane,
              // 显示实际生效值：未显式选择时按本机能力给默认（cgroup 优先）
              value: _effectiveDataPlane,
              items: {
                'cgroup': _ebpfSupport.cgroup
                    ? S.of(context).ebpf_opt_data_plane_cgroup
                    : '${S.of(context).ebpf_opt_data_plane_cgroup} (${S.of(context).ebpf_opt_unsupported})',
                // 新版二进制已移除 tc，改名 socket_assign
                'socket_assign': _ebpfSupport.socketAssign
                    ? S.of(context).ebpf_opt_data_plane_socket_assign
                    : '${S.of(context).ebpf_opt_data_plane_socket_assign} (${S.of(context).ebpf_opt_unsupported})',
              },
              // 本机检测不支持的数据面置灰
              disabledValues: {
                if (!_ebpfSupport.cgroup) 'cgroup',
                if (!_ebpfSupport.socketAssign) 'socket_assign',
              },
              onChanged: (v) {
                setState(() => _ebpfDataPlane = v);
                _schedulePersist();
              },
            ),
            _ebpfOptionRow(
              label: S.of(context).ebpf_opt_network,
              value: _effectiveNetwork,
              items: {
                'all': S.of(context).ebpf_opt_network_all,
                'tcp': S.of(context).ebpf_opt_network_tcp,
                'udp': S.of(context).ebpf_opt_network_udp,
              },
              onChanged: (v) {
                setState(() => _ebpfNetwork = v);
                _schedulePersist();
              },
            ),
            _ebpfAdvancedEntry(context),
          ],
        ],
      ),
    );
  }

  /// 「eBPF 高级选项」入口行：接管 / DNS / 兼容 / JSON 覆盖都在二级页编辑，
  /// 保持本表单简洁；右侧副标题提示是否已自定义（默认 = 全部自动）。
  Widget _ebpfAdvancedEntry(BuildContext context) {
    final s = S.of(context);
    return InkWell(
      onTap: () {
        Navigator.push<EbpfAdvancedOptions>(
          context,
          MaterialPageRoute(
            builder: (_) => EbpfAdvancedOptionsPage(
              initial: _ebpfAdvanced,
              proxyType: _controller_proxyType.text,
              onChanged: (updated) {
                setState(() => _ebpfAdvanced = updated);
                _schedulePersist();
              },
            ),
          ),
        );
      },
      child: Padding(
        padding: const EdgeInsets.fromLTRB(10.0, 4.0, 10.0, 6.0),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(s.ebpf_adv_entry, style: const TextStyle(fontSize: 13.0)),
                  Text(
                    _ebpfAdvanced.isAllDefault
                        ? s.ebpf_adv_entry_default
                        : s.ebpf_adv_entry_customized,
                    style: TextStyle(
                      fontSize: 11.0,
                      color:
                          _ebpfAdvanced.isAllDefault ? Colors.grey : Theme.of(context).primaryColor,
                    ),
                  ),
                ],
              ),
            ),
            const Icon(Icons.chevron_right, size: 20.0, color: Colors.grey),
          ],
        ),
      ),
    );
  }

  /// eBPF 可调项行：左标签 + 右下拉（表单内联，风格与现有行一致）
  ///
  /// [disabledValues] 里的选项不可选（例如探测明确不支持的数据面）。
  Widget _ebpfOptionRow({
    required String label,
    required String value,
    required Map<String, String> items,
    required ValueChanged<String> onChanged,
    Set<String> disabledValues = const {},
  }) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(10.0, 0, 10.0, 6.0),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Expanded(child: Text(label, style: const TextStyle(fontSize: 13.0))),
          DropdownButton<String>(
            value: value,
            underline: const SizedBox.shrink(),
            items: items.entries
                .map((e) => DropdownMenuItem<String>(
                      value: e.key,
                      enabled: !disabledValues.contains(e.key),
                      child: Text(
                        e.value,
                        style: TextStyle(
                          fontSize: 13.0,
                          color: disabledValues.contains(e.key) ? Colors.grey : null,
                        ),
                      ),
                    ))
                .toList(),
            onChanged: (v) {
              if (v != null) {
                debugPrint('addproxy: $label -> $v');
                onChanged(v);
              }
            },
          ),
        ],
      ),
    );
  }

  /// 地址/端口变更后（防抖 1s）做一次 TCP 连通性探测，把结果弹给用户；不影响保存
  void checkConnect(context) async {
    final ip = _controller_proxyHost.text;
    final port = _controller_proxyPort.text;

    if (ip.isEmpty || port.isEmpty) {
      return;
    }
    debugPrint("checkConnect:$ip:$port");
    try {
      final socket = await Socket.connect(ip, int.parse(port), timeout: const Duration(seconds: 1));
      socket.close();
      ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('connect success'), backgroundColor: Colors.greenAccent));
    } catch (e) {
      debugPrint(e.toString());
    }
  }
}

class ProxyType extends StatefulWidget {
  const ProxyType({super.key, required this.controller, this.onChanged});

  final TextEditingController controller;
  final VoidCallback? onChanged;

  /// 创建 State
  @override
  State<ProxyType> createState() => _ProxyTypeState();
}

enum proxyItem {
  http('http'),
  socks5('socks5');

  const proxyItem(this.label);

  final String label;
}

class _ProxyTypeState extends State<ProxyType> {
  final String defaultValue = 'socks5';

  /// 构建表单：名称 → 类型 → 地址 → 端口 → 账号/密码 → eBPF 开关
  @override
  Widget build(BuildContext context) {
    return DropdownMenu<proxyItem>(
      menuStyle: MenuStyle(
        backgroundColor: WidgetStateProperty.all(Colors.purple[100]),
      ),
      // 设置DropdownMenu的宽度将与其父级的宽度相同
      expandedInsets: EdgeInsets.zero,
      // 设置初始选中项为_http
      initialSelection: widget.controller.text == defaultValue ? proxyItem.socks5 : proxyItem.http,
      // 关联的控制器
      controller: widget.controller,
      // 点击时不自动获取焦点
      requestFocusOnTap: false,
      // 禁用搜索功能
      enableSearch: false,
      // 菜单标签
      label: Text(S.of(context).text_proxy_type),
      onSelected: (_) => widget.onChanged?.call(),
      // 生成下拉菜单项的列表
      dropdownMenuEntries: proxyItem.values.map<DropdownMenuEntry<proxyItem>>((proxyItem item) {
        // 为每个proxyItem生成一个DropdownMenuEntry
        return DropdownMenuEntry<proxyItem>(
          value: item, // 设置菜单项的值
          label: item.label, // 设置菜单项的显示文本
        );
      }).toList(),
    );
  }
}
