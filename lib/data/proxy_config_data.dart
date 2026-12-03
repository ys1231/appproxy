import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';
import 'dart:convert';

import 'ebpf_options.dart';

class ProxyConfigData {

  // List<Map<String, dynamic>> dataConfiglists = [ ];

  Future<String> get _localPath async {
    final directory = await getApplicationDocumentsDirectory();
    return directory.path;
  }

  Future<File> get _localFile async {
    final path = await _localPath;
    return File('$path/proxyConfig.json');
  }

  /// 整表写回代理配置（新增/修改/删除后都调它，覆盖写 proxyConfig.json）
  Future<void> addProxyConfig(List<Map<String, dynamic>>  data) async {
    final file = await _localFile;
    // Write the file
    if (data.isEmpty ){
      return ;
    }
    // if (dataConfiglists.any((item) => item['proxyName'] == data['proxyName'])) {
    //   if (kDebugMode) {
    //     print("addProxyConfig Data already exists in the list, skipping.");
    //   }
    // }else{
    //   dataConfiglists.add(data);
    // }
    if (kDebugMode) {
      print("addProxyConfig:$data");
    }
    String jsonString = jsonEncode(data);
    file.writeAsStringSync(jsonString);
    return ;
  }

  /// 整表写回代理配置（删除场景，与 addProxyConfig 同为覆盖写）
  Future<void> deleteProxyConfig(List<Map<String, dynamic>> data) async {
    final file = await _localFile;
    // 删除最后一条时也必须写入 []，否则旧 proxyConfig.json 会在下次启动时复活
    if (kDebugMode) {
      print("delete ProxyConfig:$data");
    }
    final jsonString = jsonEncode(data);
    file.writeAsStringSync(jsonString);
  }

  // 获取打印所有配置 只能执行一次
  Future<List<Map<String, dynamic>>?> readProxyConfig() async {
    try {
      final file = await _localFile;
      String contents = file.readAsStringSync();
      List<dynamic> decodedList = jsonDecode(contents);
      List<Map<String, dynamic>> dataConfiglists=[];
      for (var item in decodedList) {
        // 兼容手工编辑/异常备份：只接受对象条目，且必须有名称；
        // 旧代码用 assert 判断，debug 包遇到坏数据会直接崩溃
        if (item is Map) {
          final config = Map<String, dynamic>.from(item);
          if ((config['proxyName'] ?? '').toString().trim().isEmpty) {
            continue;
          }
          dataConfiglists.add(config);
        }
      }
      if (dataConfiglists.isEmpty) {
        return null;
      }
      if(kDebugMode){
        for (var i = 0; i < dataConfiglists.length; i++){
          print("readProxyConfig:${dataConfiglists[i]}");
        }
      }
      return dataConfiglists;
    } catch (e) {
      // If we encounter an error, return 0
      if(kDebugMode){
        print("readProxyConfig: fail $e");
      }
      return null;
    }
  }

  /// 单条配置实时写入：读整表 → 按 proxyName 替换/追加 → 覆盖写回。
  /// [removeName] 非空时在同一写里删掉旧名条目（新增页改名迁移用，一次写盘避免两步写中间丢数据）。
  Future<void> upsertProxyConfig(Map<String, dynamic> config,
      {String? removeName}) async {
    final name = (config['proxyName'] ?? '').toString();
    if (name.isEmpty) return;
    final list = (await readProxyConfig()) ?? <Map<String, dynamic>>[];
    if (removeName != null && removeName.isNotEmpty) {
      list.removeWhere((e) => e['proxyName'] == removeName);
    }
    final index = list.indexWhere((e) => e['proxyName'] == name);
    if (index >= 0) {
      // 先清 ebpf* 键再合并：「改成默认」= 表单不携带该键，旧值必须删掉才生效
      list[index].removeWhere((key, _) =>
          EbpfAdvancedOptions.storageKeys.contains(key) ||
          key == 'ebpfDataPlane' ||
          key == 'ebpfNetwork');
      list[index].addAll(Map<String, dynamic>.from(config));
    } else {
      list.add(Map<String, dynamic>.from(config));
    }
    await addProxyConfig(list);
  }

  /// 按名称删除单条（列表页删除用；读整表再写，避免用内存旧列表覆盖掉实时保存的改动）
  Future<void> removeProxyConfigByName(String name) async {
    if (name.isEmpty) return;
    final list = (await readProxyConfig()) ?? <Map<String, dynamic>>[];
    list.removeWhere((e) => e['proxyName'] == name);
    await deleteProxyConfig(list);
  }

  /// 把配置文件读成字节（备份用，交给系统"保存文件"对话框写出）
  Future<Uint8List> toBytes() async{
    final file = await _localFile;
    try{
      return file.readAsBytesSync();
    }catch(e){
      debugPrint(e.toString());
      return Uint8List(0);
    }
  }

  /// 用备份文件增量合并本地配置（还原用）。
  ///
  /// 校验备份后按 proxyName 合并：备份覆盖同名条目、备份独有条目追加、
  /// 本地独有条目保留；本地文件缺失/损坏时直接写备份（等同全新恢复）。
  Future<bool> fromBytes(Uint8List bytes) async{
    List<dynamic> backup;
    try{
      final decoded = jsonDecode(utf8.decode(bytes));
      if (decoded is! List) {
        debugPrint('fromBytes: 备份格式非法（不是 JSON 数组）');
        return false;
      }
      for (final item in decoded) {
        if (item is! Map ||
            (item['proxyName'] ?? '').toString().trim().isEmpty) {
          debugPrint('fromBytes: 备份格式非法（条目不是带 proxyName 的对象）');
          return false;
        }
      }
      backup = decoded;
    }catch(e){
      debugPrint('fromBytes: 备份解析失败 $e');
      return false;
    }

    final file = await _localFile;
    try{
      // 本地读不出（缺失/损坏）时按空表处理，结果 = 备份内容
      final local = (await readProxyConfig()) ?? <Map<String, dynamic>>[];
      final merged = <Map<String, dynamic>>[...local];
      for (final item in backup) {
        final entry = Map<String, dynamic>.from(item as Map);
        final name = (entry['proxyName'] ?? '').toString();
        final index = merged.indexWhere((e) => e['proxyName'] == name);
        if (index >= 0) {
          merged[index] = entry; // 同名：备份覆盖本地
        } else {
          merged.add(entry); // 备份独有：追加
        }
      }
      file.writeAsStringSync(jsonEncode(merged));
      return true;
    }catch(e){
      debugPrint(e.toString());
      return false;
    }
  }

}
