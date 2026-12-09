// 语音朗读设置页：选引擎 + 按厂商填 Key + 试听。
//
// 为什么要单独一页：此前"在线 TTS"的入口藏在小说阅读器的一个底部弹窗里，
// 而真正要填的 Key 又放在「AI 模块」的厂商配置里 —— 用的人和配的人不在同一处。
// 这一页把「选哪家 → 填什么 → 能不能响」收在一条线上。
//
// 照 STYLE_GUIDE：不用 emoji；卡片圆角 12；失败信息三段式（现象/原因/怎么办）。
import 'package:flutter/material.dart';
import 'package:just_audio/just_audio.dart';

import 'api_keys.dart';
import 'api_keys_store.dart';
import 'play_tag.dart';
import 'tts.dart';
import 'tts_autopair_page.dart';
import 'tts_engines_page.dart';
import 'tts_online.dart';
import 'tts_presets.dart';
import 'tts_vendors.dart';
import 'i18n.dart';
import 'ui/th_page.dart';

class TtsSettingsPage extends StatefulWidget {
  const TtsSettingsPage({super.key});
  @override
  State<TtsSettingsPage> createState() => _TtsSettingsPageState();
}

class _TtsSettingsPageState extends State<TtsSettingsPage> {
  final _player = AudioPlayer();
  List<TtsVendor> _all = const [];
  List<TtsVendor> _custom = const [];
  final Map<String, TtsConfig> _cfg = {};
  String _cur = 'system';
  bool _loading = true;
  String _busy = ''; // 正在试听的厂商 id

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _player.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final all = await TtsOnline.allVendors();
    final custom = await TtsOnline.customVendors();
    final cur = await TtsManager.engine();
    _cfg.clear();
    for (final v in all) {
      _cfg[v.id] = await TtsOnline.configOf(v.id);
    }
    if (!mounted) return;
    setState(() {
      _all = all;
      _custom = custom;
      _cur = cur;
      _loading = false;
    });
  }

  Future<void> _pick(String id) async {
    await TtsManager.setEngine(id);
    if (!mounted) return;
    setState(() => _cur = id);
  }

  Future<void> _preview(TtsVendor v) async {
    setState(() => _busy = v.id);
    try {
      final f = await TtsOnline.preview(v);
      await _player.setAudioSource(
          tagFile(f, title: '试听 · ${v.name}', album: 'ThirdHub 语音朗读'));
      await _player.play();
    } catch (e) {
      if (mounted) {
        await showDialog<void>(
          context: context,
          builder: (c) => AlertDialog(
            title: Text('试听「${v.name}」失败'),
            content: SingleChildScrollView(
                child: Text('$e', style: const TextStyle(fontSize: 13))),
            actions: [
              TextButton(
                  onPressed: () => Navigator.pop(c), child: Text(tr('知道了'))),
            ],
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _busy = '');
    }
  }

  /// 第一家"已经配好能发请求"的在线厂商（用于那条"你配了 Key 但还在用系统朗读"的提示）。
  ///
  /// 只挑在线厂商：自托管的 `readyFor` 看的是服务地址，普通用户没有，
  /// 拿它去提示等于催人去搭服务器。
  TtsVendor? get _firstReady {
    for (final v in _all) {
      if (v.needHost) continue;
      final cfg = _cfg[v.id];
      if (cfg != null && cfg.readyFor(v)) return v;
    }
    return null;
  }

  String get _curLabel {
    switch (_cur) {
      case 'system':
        return '系统离线朗读';
      case 'backend':
        return '家庭后端合成';
      case 'opensource':
        return '开源引擎直连';
    }
    for (final v in _all) {
      if (v.id == _cur) return v.name;
    }
    return '未选择';
  }

  Widget _vTile(TtsVendor v) {
    final cfg = _cfg[v.id] ?? const TtsConfig();
    final ready = cfg.readyFor(v);
    final selected = _cur == v.id;
    return Card(
      margin: const EdgeInsets.fromLTRB(12, 4, 12, 4),
      shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: selected
              ? BorderSide(
                  color: Theme.of(context).colorScheme.primary, width: 1.4)
              : BorderSide.none),
      child: ListTile(
        title: Row(children: [
          Expanded(
              child: Text(v.name,
                  style: const TextStyle(
                      fontSize: 14, fontWeight: FontWeight.w600))),
          if (ready)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
              decoration: BoxDecoration(
                  color: Colors.green.withValues(alpha: .14),
                  borderRadius: BorderRadius.circular(8)),
              child: const Text('已配置',
                  style: TextStyle(fontSize: 10, color: Colors.green)),
            )
          else
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
              decoration: BoxDecoration(
                  color: Colors.grey.withValues(alpha: .16),
                  borderRadius: BorderRadius.circular(8)),
              child: const Text('未配置',
                  style: TextStyle(fontSize: 10, color: Colors.grey)),
            ),
        ]),
        subtitle: Padding(
          padding: const EdgeInsets.only(top: 2),
          child: Text(v.note, style: const TextStyle(fontSize: 11)),
        ),
        trailing: IconButton(
          tooltip: '试听',
          icon: _busy == v.id
              ? const SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(strokeWidth: 2))
              : const Icon(Icons.play_circle_outline, size: 22),
          onPressed: _busy.isEmpty ? () => _preview(v) : null,
        ),
        onTap: () async {
          await Navigator.push(
              context,
              MaterialPageRoute(
                  builder: (_) => TtsVendorPage(vendor: v, config: cfg)));
          await _load();
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    // ★4.81.130：迁移到统一页面骨架 —— 加载态骨架屏 + 统一标题栏。
    if (_loading) {
      return const ThPage(title: '语音朗读', state: ThPageState.loading);
    }
    return ThPage(
      title: '语音朗读',
      subtitle: '选引擎 · 调音色 · 试听',
      padBody: false,
      body: ListView(
        padding: const EdgeInsets.only(bottom: 24),
        children: [
          // ★「填了 Key 却还在用系统朗读」—— 这是用户觉得"TTS 没做好"的最常见原因：
          //   他明明配了厂商，声音还是手机那个机械音，于是以为功能坏了。
          //   与其让他自己去一堆芯片里找，不如在这里直接提示一句。
          if (_cur == 'system' && _firstReady != null)
            Card(
              margin: const EdgeInsets.fromLTRB(12, 12, 12, 0),
              color: Theme.of(context).colorScheme.primaryContainer.withValues(alpha: 0.5),
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(14, 12, 14, 10),
                child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text('已配置「${_firstReady!.name}」的 Key',
                          style: const TextStyle(
                              fontSize: 13.5, fontWeight: FontWeight.w600)),
                      const SizedBox(height: 4),
                      const Text(
                        '现在用的还是手机自带的离线朗读（音色机械，各家手机差别很大）。'
                        '切到你自己配的厂商，音质会好很多。',
                        style: TextStyle(fontSize: 12, height: 1.55, color: Colors.black54),
                      ),
                      Align(
                        alignment: Alignment.centerRight,
                        child: TextButton(
                          onPressed: () => _pick(_firstReady!.id),
                          child: Text('切到 ${_firstReady!.name}'),
                        ),
                      ),
                    ]),
              ),
            ),
          Card(
            margin: const EdgeInsets.fromLTRB(12, 12, 12, 4),
            shape:
                RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
              child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text('当前朗读引擎',
                        style: TextStyle(fontSize: 12, color: Colors.grey)),
                    const SizedBox(height: 4),
                    Text(_curLabel,
                        style: const TextStyle(
                            fontSize: 16, fontWeight: FontWeight.w600)),
                    const SizedBox(height: 10),
                    Wrap(spacing: 8, runSpacing: 8, children: [
                      ChoiceChip(
                          label: const Text('系统离线'),
                          selected: _cur == 'system',
                          onSelected: (_) => _pick('system')),
                      if (TtsBackend.available)
                        ChoiceChip(
                            label: const Text('家庭后端'),
                            selected: _cur == 'backend',
                            onSelected: (_) => _pick('backend')),
                      ChoiceChip(
                          label: const Text('开源引擎直连'),
                          selected: _cur == 'opensource',
                          onSelected: (_) => _pick('opensource')),
                    ]),
                    const SizedBox(height: 6),
                    const Text('系统离线零配置零费用、音质一般；下面的在线厂商音质更好，需要各自申请 Key。',
                        style: TextStyle(fontSize: 11, color: Colors.grey)),
                    const SizedBox(height: 8),
                    OutlinedButton.icon(
                      icon: const Icon(Icons.memory, size: 16),
                      label: const Text('开源引擎接入指引（自己跑 piper 等）'),
                      onPressed: () => Navigator.push(
                          context,
                          MaterialPageRoute(
                              builder: (_) => const TtsEnginesPage())),
                    ),
                    const SizedBox(height: 8),
                    OutlinedButton.icon(
                      icon: const Icon(Icons.wifi_tethering, size: 16),
                      label: const Text('一键配对（拿一个 Key 试出它是哪家）'),
                      onPressed: () async {
                        await Navigator.push(
                            context,
                            MaterialPageRoute(
                                builder: (_) => const TtsAutoPairPage()));
                        await _load();
                      },
                    ),
                  ]),
            ),
          ),
          for (final g in ['国内', '海外', '自托管']) ..._group(g),
          if (_custom.isNotEmpty) _sectionTitle('自定义', '你手动添加的接口'),
          for (final v in _custom) _vTile(v),
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
            child: OutlinedButton.icon(
              icon: const Icon(Icons.add, size: 16),
              label: const Text('添加自定义 TTS 接口'),
              onPressed: () async {
                await Navigator.push(
                    context,
                    MaterialPageRoute(
                        builder: (_) =>
                            const TtsVendorPage(vendor: null, config: null)));
                await _load();
              },
            ),
          ),
          _pendingSection(),
        ],
      ),
    );
  }

  List<Widget> _group(String g) {
    final vs = [
      for (final v in _all)
        if (v.group == g) v
    ];
    if (vs.isEmpty) return const [];
    final hint = switch (g) {
      '国内' => '国内可直连 · 用支付宝/微信即可充值',
      '海外' => '多数需要能访问外网',
      '自托管' => '自己跑的开源引擎 · 填服务地址即可，不需要 Key',
      _ => '',
    };
    return [_sectionTitle(g, hint), for (final v in vs) _vTile(v)];
  }

  Widget _sectionTitle(String t, String hint) => Padding(
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 2),
        child: Row(
            crossAxisAlignment: CrossAxisAlignment.baseline,
            textBaseline: TextBaseline.alphabetic,
            children: [
              Text(t,
                  style: const TextStyle(
                      fontSize: 13, fontWeight: FontWeight.w600)),
              const SizedBox(width: 8),
              if (hint.isNotEmpty)
                Flexible(
                    child: Text(hint,
                        style:
                            const TextStyle(fontSize: 11, color: Colors.grey),
                        overflow: TextOverflow.ellipsis)),
            ]),
      );

  Widget _pendingSection() => Card(
        margin: const EdgeInsets.fromLTRB(12, 16, 12, 4),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
        child: Theme(
          data: Theme.of(context).copyWith(dividerColor: Colors.transparent),
          child: ExpansionTile(
            // 不能写成 const：const 表达式里不允许对 List 取 .length（常量求值报错）。
            title: Text('暂未适配的厂商（${kTtsPendingVendors.length} 家）',
                style:
                    const TextStyle(fontSize: 13, fontWeight: FontWeight.w600)),
            subtitle: const Text('这些厂商要客户端算签名或走 WebSocket，当前版本还接不了',
                style: TextStyle(fontSize: 11)),
            children: [
              for (final m in kTtsPendingVendors)
                ListTile(
                  dense: true,
                  title: Text(m['name'] ?? '',
                      style: const TextStyle(fontSize: 13)),
                  subtitle: Text('${m['why']}　${m['url']}',
                      style: const TextStyle(fontSize: 10)),
                ),
              const Padding(
                padding: EdgeInsets.fromLTRB(16, 0, 16, 12),
                child: Text(
                    '如果你的厂商不在上面任何一处，可以用「添加自定义 TTS 接口」把它的地址、鉴权头和请求体模板填进来 —— 只要它是 HTTP 接口就能用。',
                    style: TextStyle(fontSize: 11, color: Colors.grey)),
              ),
            ],
          ),
        ),
      );
}

/// 单个厂商的配置页。`vendor == null` 表示新建自定义接口。
class TtsVendorPage extends StatefulWidget {
  final TtsVendor? vendor;
  final TtsConfig? config;
  const TtsVendorPage({super.key, required this.vendor, required this.config});
  @override
  State<TtsVendorPage> createState() => _TtsVendorPageState();
}

class _TtsVendorPageState extends State<TtsVendorPage> {
  final _player = AudioPlayer();
  late TextEditingController _key, _host, _region, _voice, _model, _format;
  late TextEditingController _name,
      _url,
      _bodyTpl,
      _authHeader,
      _authValue,
      _audioPath;
  String _testResult = '';
  bool _busy = false;

  /// 选中的计费方案 id（只有"按量与套餐两套端点"的厂商才用得上，如小米）。
  String _planId = '';

  /// 这把 Key 的**来源层**（keychain / ai / tts）。
  ///
  /// 为什么要显示它：Key 现在是从**统一密钥库**带出来的 —— 用户可能压根没在
  /// 语音模块填过这把 Key（是在 AI 模块填的）。不说明来源的话，他会以为
  /// "这里怎么自己有了"，或者担心"改了会不会影响 AI"。
  String _keySrc = '';

  /// 是不是「用户自己添加的接口」。
  ///
  /// 不能只判 `vendor == null`：那样「编辑一条**已保存**的自定义接口」会被
  /// 当成内置厂商 —— 打开后走只读分支（表单不可改），删除按钮也不出现，
  /// 等于存进去就再也改不了、也删不掉。新建（vendor == null）与已保存的
  /// 自定义（group == '自定义'）都必须算自定义。
  bool get _isCustom => widget.vendor == null || widget.vendor!.group == '自定义';

  @override
  void initState() {
    super.initState();
    final v = widget.vendor;
    final c = widget.config;
    _key = TextEditingController(text: c?.key ?? '');
    _host = TextEditingController(text: c?.host ?? '');
    _region = TextEditingController(
        text: (c?.region ?? '').isEmpty ? 'eastasia' : c!.region);
    _voice = TextEditingController(
        text: (c?.voice ?? '').isEmpty ? (v?.voice ?? '') : c!.voice);
    _model = TextEditingController(
        text: (c?.model ?? '').isEmpty ? (v?.model ?? '') : c!.model);
    _format = TextEditingController(
        text: (c?.format ?? '').isEmpty ? (v?.format ?? 'mp3') : c!.format);
    _name = TextEditingController(text: v?.name ?? '');
    _url = TextEditingController(text: v?.url ?? '');
    _bodyTpl = TextEditingController(text: v?.bodyTpl ?? '');
    _authHeader = TextEditingController(text: v?.authHeader ?? 'Authorization');
    _authValue = TextEditingController(text: v?.authValue ?? 'Bearer {key}');
    _audioPath = TextEditingController(text: v?.audioPath ?? '');
    // 计费方案：已保存的优先；没存过就用厂商列出的第一套。
    _planId = (c?.planId ?? '').isNotEmpty
        ? c!.planId
        : (v == null ? '' : (ttsDefaultPlan(v)?.id ?? ''));
    // 查一下这把 Key 是从哪一层带出来的（密钥库 / AI 模块 / 语音模块）。
    // 只在内置厂商上做：自定义接口没有"别处填过"这回事。
    if (v != null && !_isCustom) {
      ApiKeys.find(v.id).then((h) {
        if (!mounted) return;
        setState(() => _keySrc = h.key == _key.text.trim() ? h.layer : '');
      });
    }
  }

  /// 当前选中的方案对象（没有方案 / 没选 → null）。
  TtsPlan? get _plan {
    final v = widget.vendor;
    if (v == null) return null;
    return ttsPlanOf(v, _planId);
  }

  /// 表单当前值与所选方案是否冲突（如"套餐 Key 打到按量端点"）。
  String get _mismatch => widget.vendor == null
      ? ''
      : keyPlanMismatchHint(widget.vendor!, _plan, _key.text);

  @override
  void dispose() {
    for (final c in [
      _key,
      _host,
      _region,
      _voice,
      _model,
      _format,
      _name,
      _url,
      _bodyTpl,
      _authHeader,
      _authValue,
      _audioPath,
    ]) {
      c.dispose();
    }
    _player.dispose();
    super.dispose();
  }

  /// 当前表单对应的厂商对象（自定义时按表单现建）。
  TtsVendor _effective() {
    if (!_isCustom) {
      final v = widget.vendor!;
      return TtsVendor(
        id: v.id, name: v.name, group: v.group, note: v.note, tier: v.tier,
        url: v.needHost ? _withHost(v.url) : v.url,
        method: v.method, auth: v.auth, authHeader: v.authHeader,
        authValue: v.authValue, extraHeaders: v.extraHeaders, body: v.body,
        bodyTpl: v.bodyTpl, resp: v.resp, audioPath: v.audioPath,
        encoding: v.encoding, voices: v.voices, models: v.models,
        voice: v.voice, model: v.model, format: v.format,
        needRegion: v.needRegion, needHost: v.needHost, docUrl: v.docUrl,
        // 少传这两个会让试听用不到"选中的计费方案"地址（小米：套餐/按量
        // 是两个域名），表现就是"明明选了套餐，试听却一直 401"。
        plans: v.plans, keyHint: v.keyHint,
      );
    }
    return buildCustomVendor(
      name: _name.text.trim(),
      url: _url.text.trim(),
      authHeader: _authHeader.text.trim(),
      authValue: _authValue.text.trim(),
      bodyTpl: _bodyTpl.text.trim(),
      audioPath: _audioPath.text.trim(),
      voice: _voice.text.trim(),
      model: _model.text.trim(),
      format: _format.text.trim().isEmpty ? 'mp3' : _format.text.trim(),
      resp: widget.vendor?.resp ?? TtsResp.binary,
    );
  }

  /// 自托管：把用户填的 host 塞进 `http://{host}/...`。
  String _withHost(String url) {
    final h = _host.text.trim();
    if (h.isEmpty) return url;
    final clean =
        h.replaceAll(RegExp(r'^https?://'), '').replaceAll(RegExp(r'/+$'), '');
    return url.replaceAll('{host}', clean);
  }

  Future<void> _save() async {
    final v = _effective();
    if (_isCustom) {
      if (_name.text.trim().isEmpty ||
          _url.text.trim().isEmpty ||
          _bodyTpl.text.trim().isEmpty) {
        setState(() => _testResult = '自定义接口至少要填：名称、请求地址、请求体模板。');
        return;
      }
      // 自定义厂商的 id 是「名称 + 地址」推导出来的，改了名或改了地址 id 就会变。
      // 只按新 id 去重会把**旧记录**留在列表里 —— 结果同一条接口存了两遍，
      // 设置页里冒出两个一模一样的条目，且删掉一个另一个还在。故旧 id 一并清掉。
      final oldId = widget.vendor?.id;
      final list = [...await TtsOnline.customVendors()];
      list.removeWhere((e) => e.id == v.id || (oldId != null && e.id == oldId));
      list.add(v);
      await TtsOnline.setCustomVendors(list);
    }
    await TtsOnline.saveConfig(v.id,
        key: _key.text.trim(),
        voice: _voice.text.trim(),
        model: _model.text.trim(),
        format: _format.text.trim(),
        region: _region.text.trim(),
        host: _host.text.trim(),
        planId: _planId);
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text('已保存「${v.name}」')));
  }

  Future<void> _preview() async {
    final v = _effective();
    setState(() {
      _busy = true;
      _testResult = '';
    });
    try {
      // 用表单里的当前值试听（含还没保存的计费方案）—— 所见即所试。
      final f = await TtsOnline.preview(v,
          override: TtsConfig(
            key: _key.text.trim(),
            voice: _voice.text.trim(),
            model: _model.text.trim(),
            format: _format.text.trim(),
            region: _region.text.trim(),
            host: _host.text.trim(),
            planId: _planId,
          ));
      await _player.setAudioSource(
          tagFile(f, title: '试听 · ${v.name}', album: 'ThirdHub 语音朗读'));
      await _player.play();
      if (mounted) setState(() => _testResult = '合成成功，正在播放。');
    } catch (e) {
      if (mounted) setState(() => _testResult = '$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _delete() async {
    final v = widget.vendor;
    if (v == null) return;
    final ok = await showDialog<bool>(
        context: context,
        builder: (c) => AlertDialog(
              title: const Text('删除这个自定义接口？'),
              content: Text('「${v.name}」的地址与模板会一并删除，已保存的 Key 也会清掉。'),
              actions: [
                TextButton(
                    onPressed: () => Navigator.pop(c, false),
                    child: Text(tr('取消'))),
                TextButton(
                    onPressed: () => Navigator.pop(c, true),
                    child: Text(tr('删除'))),
              ],
            ));
    if (ok != true) return;
    final list = [...await TtsOnline.customVendors()]
      ..removeWhere((e) => e.id == v.id);
    await TtsOnline.setCustomVendors(list);
    if (mounted) Navigator.pop(context);
  }

  /// 计费方式选择器（按量付费 / 会员套餐…）。
  ///
  /// 用 ListTile + 圆点图标而不是 RadioListTile：后者的 `groupValue`/`onChanged`
  /// 在新版 Flutter 已被 RadioGroup 取代，写法跨版本不稳定，这里不值得为它冒险。
  Widget _planSelector(TtsVendor v) {
    final primary = Theme.of(context).colorScheme.primary;
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      const Text('计费方式（决定请求打到哪个端点）',
          style: TextStyle(fontSize: 12, color: Colors.grey)),
      const SizedBox(height: 2),
      for (final p in v.plans)
        ListTile(
          dense: true,
          visualDensity: VisualDensity.compact,
          contentPadding: EdgeInsets.zero,
          leading: Icon(
            _planId == p.id
                ? Icons.radio_button_checked
                : Icons.radio_button_unchecked,
            size: 20,
            color: _planId == p.id ? primary : Colors.grey,
          ),
          title: Text(p.name, style: const TextStyle(fontSize: 13)),
          subtitle: Text(
            '${p.url.isEmpty ? v.url : p.url}'
            '${p.keyHint.isEmpty ? '' : '　Key 需 ${p.keyHint}'}',
            style: const TextStyle(fontSize: 10.5),
          ),
          onTap: () => setState(() => _planId = p.id),
        ),
    ]);
  }

  /// 黄色警示条：用来放"这样填一定会失败"的提醒。
  Widget _warnBox(String s) => Container(
        margin: const EdgeInsets.only(bottom: 10),
        padding: const EdgeInsets.all(10),
        decoration: BoxDecoration(
          color: Colors.orange.withValues(alpha: 0.12),
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: Colors.orange.withValues(alpha: 0.4)),
        ),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Icon(Icons.warning_amber_rounded,
              size: 18, color: Colors.orange),
          const SizedBox(width: 8),
          Expanded(
              child: Text(s,
                  style: const TextStyle(fontSize: 11.5, height: 1.45))),
        ]),
      );

  Widget _field(String label, TextEditingController c,
      {String? hint,
      bool obscure = false,
      int lines = 1,
      String? helper,
      ValueChanged<String>? onChanged}) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: TextField(
        controller: c,
        obscureText: obscure,
        maxLines: lines,
        onChanged: onChanged,
        style: const TextStyle(fontSize: 13),
        decoration: InputDecoration(
          labelText: label,
          hintText: hint,
          helperText: helper,
          helperMaxLines: 2,
          isDense: true,
          border: const OutlineInputBorder(
              borderRadius: BorderRadius.all(Radius.circular(10))),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final v = widget.vendor;
    return Scaffold(
      appBar: AppBar(
        title: Text(_isCustom ? (v?.name ?? '自定义 TTS 接口') : (v?.name ?? '')),
        actions: [
          if (_isCustom && v != null)
            IconButton(
                tooltip: tr('删除'),
                icon: const Icon(Icons.delete_outline),
                onPressed: _delete),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(14, 14, 14, 28),
        children: [
          if (!_isCustom && v != null) ...[
            Text(v.note,
                style: const TextStyle(fontSize: 12, color: Colors.grey)),
            const SizedBox(height: 4),
            SelectableText(
              v.url,
              style: const TextStyle(fontSize: 11, fontFamily: 'monospace'),
            ),
            if (v.docUrl.isNotEmpty)
              Text('文档：${v.docUrl}',
                  style: const TextStyle(fontSize: 11, color: Colors.blue)),
            const SizedBox(height: 4),
            // ★ 计费方式：只有真的存在"多套端点"的厂商才出现这一栏。
            //   小米是按量付费与会员套餐两个域名、两套互不通用的 Key，
            //   选错了必然 401 —— 对这类厂商，这一栏比 Key 本身还关键。
            if (v.plans.isNotEmpty) _planSelector(v),
            const SizedBox(height: 12),
          ] else ...[
            _field('名称', _name, hint: '例如 我的自建 TTS'),
            _field('请求地址', _url,
                hint: 'https://… 或 http://192.168.1.5:8000/v1/audio/speech',
                helper: '可用占位符：{text} {voice} {model} {format} {key} {host}'),
          ],
          if (v?.needHost == true)
            _field('服务地址', _host,
                hint: '192.168.1.5:8880', helper: '只填主机与端口，不用带 http://'),
          if (v?.needRegion == true)
            _field('区域 region', _region,
                hint: 'eastasia', helper: 'Azure 的区域拼在域名里，填错会连不上'),
          if (v?.auth != TtsAuth.none && v?.auth != TtsAuth.baidu)
            _field('API Key', _key,
                hint: (v?.keyHint ?? '').isEmpty ? '粘贴厂商控制台里的 Key' : v!.keyHint,
                obscure: true,
                // 要跟着输入实时判断"这个 Key 像不像所选计费方式的"。
                onChanged: (_) => setState(() {})),
          // Key 与所选计费方式明显冲突时当场拦一下。
          // 小米这类"一个厂商两套端点、两套 Key"的，用户拿到 401 时
          // 根本想不到是这个原因 —— 提前说比事后猜有用。
          if (_mismatch.isNotEmpty) _warnBox(_mismatch),
          // Key 是从**别的模块**带出来时，明确交代来源 —— 否则用户会以为
          // "这里怎么自己有了"，或者担心改了会影响 AI 那边。
          if (_keySrc.isNotEmpty && _keySrc != 'keychain')
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child:
                  Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                const Icon(Icons.link, size: 14, color: Colors.grey),
                const SizedBox(width: 6),
                Expanded(
                    child: Text(
                  '已从「${ApiKeyKeys.layerLabel(_keySrc)}」自动带出，无需重填。'
                  '在这里改动会同步到所有用到该厂商的模块。',
                  style: const TextStyle(
                      fontSize: 11, color: Colors.grey, height: 1.5),
                )),
              ]),
            ),
          if (v?.auth == TtsAuth.baidu)
            _field('APIKey|SecretKey', _key,
                hint: '两段用一根竖线隔开',
                obscure: true,
                helper: '百度要先用这两个值换 access_token'),
          if (_isCustom) ...[
            _field('鉴权头名', _authHeader,
                hint: 'Authorization',
                helper:
                    '常见：Authorization / xi-api-key / api-key / Ocp-Apim-Subscription-Key'),
            _field('鉴权值模板', _authValue,
                hint: 'Bearer {key}', helper: '用 {key} 代表上面那个 Key。不需要鉴权就留空'),
            _field('请求体模板', _bodyTpl,
                lines: 4,
                hint: '{"model":"{model}","input":"{text}","voice":"{voice}"}',
                helper: '文本用 {text}；不同厂商字段名不同（input/text/transcript/data）'),
            _field('响应音频路径', _audioPath,
                hint: 'data.audio',
                helper: '响应是音频文件就留空；是 JSON 就填取值路径，如 output.audio.url'),
          ],
          const SizedBox(height: 4),
          if (!_isCustom && v != null && v.voices.isNotEmpty) ...[
            const Text('常用音色（可直接选，也可自己填）',
                style: TextStyle(fontSize: 12, color: Colors.grey)),
            const SizedBox(height: 6),
            Wrap(spacing: 6, runSpacing: 6, children: [
              for (final x in v.voices.take(12))
                ActionChip(
                  label: Text(x, style: const TextStyle(fontSize: 11)),
                  onPressed: () => setState(() => _voice.text = x),
                ),
            ]),
            const SizedBox(height: 10),
          ],
          _field('音色 voice', _voice),
          if (!_isCustom && v != null && v.models.isNotEmpty) ...[
            const SizedBox(height: 2),
            Wrap(spacing: 6, runSpacing: 6, children: [
              for (final x in v.models.take(8))
                ActionChip(
                  label: Text(x, style: const TextStyle(fontSize: 11)),
                  onPressed: () => setState(() => _model.text = x),
                ),
            ]),
            const SizedBox(height: 10),
          ],
          _field('模型 model', _model),
          _field('输出格式 format', _format, hint: 'mp3 / wav'),
          const SizedBox(height: 6),
          Row(children: [
            Expanded(
              child: FilledButton.icon(
                icon: _busy
                    ? const SizedBox(
                        width: 14,
                        height: 14,
                        child: CircularProgressIndicator(strokeWidth: 2))
                    : const Icon(Icons.play_arrow, size: 18),
                label: const Text('试听'),
                onPressed: _busy ? null : _preview,
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: OutlinedButton.icon(
                icon: const Icon(Icons.save_outlined, size: 18),
                label: Text(tr('保存')),
                onPressed: _busy ? null : _save,
              ),
            ),
          ]),
          if (_testResult.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 12),
              child: Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: Theme.of(context).cardTheme.color,
                  borderRadius: BorderRadius.circular(12),
                ),
                child: SelectableText(_testResult,
                    style: const TextStyle(fontSize: 12, height: 1.5)),
              ),
            ),
          const SizedBox(height: 16),
          Text(
            _isCustom
                ? '只要是 HTTP 接口就能接：把厂商文档里的地址、鉴权头、请求体粘进来，'
                    '用 {text} 代表要朗读的文字即可。'
                : '填好 Key 后点「试听」。失败时这里会写明是哪一步、以及厂商返回的原话。',
            style: const TextStyle(fontSize: 11, color: Colors.grey),
          ),
        ],
      ),
    );
  }
}
