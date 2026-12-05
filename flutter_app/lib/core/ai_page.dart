// AI 模块: 1:1 复刻网站(thirdhub.pages.dev) AI 页
// 顶栏(菜单/模型胶囊/新对话) · 左侧抽屉(历史会话/AI模型/智能体/灵感广场 + Work/Chat)
// 手势: 边缘右滑开抽屉·抽屉左滑关闭·跟手拖动·松手≥40%吸附 · 输入栏贴底 · 流式渐进渲染
import '../main.dart' show RootNav;
import 'dart:async';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'haptic.dart';
import 'markdown_extras.dart';
import 'module_drawer.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:flutter/gestures.dart';
import 'ai.dart';
import 'ai_agent.dart';
import 'ai_agent_page.dart';
import 'ai_agents_snapshot.dart';
import 'ai_intros.dart';
import 'ai_rankings_snapshot.dart';
import 'ai_attach.dart';
import 'ai_caps.dart';
import 'ai_providers_page.dart';
import 'dsh_remote.dart';
import 'dsh_pack.dart';
import 'app_log.dart';
import 'dsh_remote_page.dart';
import 'ai_settings_page.dart';
import 'ai_skills.dart';
import 'agent/agent_inline.dart';
import 'agent/agent_targets.dart';
import 'asr_rec.dart';
import 'asr_service.dart';
import 'asr_settings_page.dart';
import 'asr_vendors.dart';
import 'api_keys_page.dart';
import 'local_agent_page.dart';
import 'local_tools.dart';
import 'mcp_page.dart';
import 'vendor_icons.dart';
import 'tts.dart';
import 'tts_settings_page.dart';
import 'ui_icons.dart';
import 'package:flutter_markdown/flutter_markdown.dart';
import 'package:flutter_markdown_latex/flutter_markdown_latex.dart';
import 'package:markdown/markdown.dart' as md;
import 'package:speech_to_text/speech_to_text.dart';
import 'in_app_open.dart';
import 'i18n.dart';

// 边缘滑动识别器: 按下即抢占(外层 PageView 抢不走), 与网站边缘30px右滑开抽屉一致
// ★2026-10-17 识别器已提取到 module_drawer.dart（与模块抽屉共用同一口径）

// 非对话模型过滤(与网站 NON_CHAT_RE 一致)
final _nonChatRe = RegExp(r'embed|whisper|tts|transcri|speech|audio|dall-e|image|imagen|moderation|rerank|babbage|davinci|clip|sora|veo|wanx|cogview|cogvideo|kolors|stable-diffusion|seedream|seedance|hailuo|sensemirage', caseSensitive: false);
// 音频模型(语音合成/音乐生成)与识别模型(语音识别/转写)分类
final _audioRe = RegExp(r'tts|speech|audio|voice|sound|music|suno|udio|song|melo', caseSensitive: false);
final _recogRe = RegExp(r'whisper|transcri|asr|sensevoice|recogn|paraformer|funasr', caseSensitive: false);

class AiSession {
  String id, title, providerId, model; String? agentId;
  /// ★4.81.83：从 Map<String,String> 放宽到 dynamic。
  /// 为什么必须改：带图片的用户消息，content 是**数组**（text + image_url），
  /// 用 String 存会在 Map<String,String>.from() 那一行直接抛类型异常 ——
  /// 也就是"发图后整个会话读不回来"。
  List<Map<String, dynamic>> messages;
  AiSession({required this.id, required this.title, required this.providerId, required this.model, this.agentId, required this.messages});
  factory AiSession.from(Map<String, dynamic> j) => AiSession(id: j['id'], title: j['title'] ?? '新对话',
    providerId: j['providerId'] ?? '', model: j['model'] ?? '', agentId: j['agentId'],
    messages: (j['messages'] as List? ?? []).map((e) => Map<String, dynamic>.from(e)).toList());
  Map<String, dynamic> toJson() => {'id': id, 'title': title, 'providerId': providerId, 'model': model, 'agentId': agentId, 'messages': messages};
}

class AiStore {
  static List<AiSession> sessions = [];
  static Future<void> load() async {
    final p = await SharedPreferences.getInstance();
    try { sessions = (jsonDecode(p.getString('ai_sessions') ?? '[]') as List).map((e) => AiSession.from(e)).toList(); } catch (_) { sessions = []; }
    // 自动清理没有任何消息的空会话(不浪费空间)
    final before = sessions.length;
    sessions.removeWhere((s) => s.messages.isEmpty);
    if (sessions.length != before) await save();
  }
  static Future<void> save() async {
    final p = await SharedPreferences.getInstance();
    await p.setString('ai_sessions', jsonEncode(sessions.map((e) => e.toJson()).toList()));
  }
  static AiSession create(String providerId, String model, {String? agentId, String? system}) {
    final s = AiSession(id: DateTime.now().millisecondsSinceEpoch.toString(), title: '新对话',
      providerId: providerId, model: model, agentId: agentId,
      messages: system != null ? [{'role': 'system', 'content': system}] : []);
    sessions.insert(0, s); save(); return s;
  }
  static Future<void> remove(String id) async { sessions.removeWhere((s) => s.id == id); await save(); }
}

// 入口: 直接就是 AI 对话页(与网站一致)
class AiSection extends StatefulWidget {
  // 顶栏「新会话」按钮: +1 触发(RootNav 调用)
  static final ValueNotifier<int> newSessionTick = ValueNotifier(0); const AiSection({super.key}); @override State<AiSection> createState() => _AiSec(); }
class _AiSec extends State<AiSection>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  AiSession? session; bool sending = false; String streaming = '';
  bool _autoRead = false; // 语音：自动朗读回复
  String _ttsLabel = '…'; // 语音：当前引擎显示名
  String _asrLabel = '…'; // 语音输入：当前识别厂商显示名
  // 思考链 + 工具步骤(当前正在生成的消息)
  String _reasoning = ''; final List<Map<String, String>> _steps = [];
  // 消息排队(Kimi 同款): 生成中继续发消息进入队列
  final List<String> _queue = []; bool queuePaused = false;
  // 技能注入 + 上下文管理
  String _skillId = ''; int _ctxTurns = 0; // 0=全部
  final input = TextEditingController(); final scroll = ScrollController();
  bool pinned = false; // 上拉钉住(回到底部按钮)
  // 抽屉状态
  /// 头像开关（默认关 —— Kimi 的对话里不显示头像，纯文字更省空间）
  /// 「我的 → 高级播放设置 → 通用 → 显示对话头像」可打开。
  bool _showAvatar = false;

  double _drawerP = 0; bool _drawerOpen = false; String _drawerTab = 'history'; String _drawerFilter = 'all'; String _historyQuery = '';
  String _rankCat = 'overall'; bool _webSearchOn = false; bool _mcpOn = true;
  // 语音输入(Kimi 同款: 点麦克风切语音条, 长按说话转文字, 点键盘切回)
  final SpeechToText _stt = SpeechToText();
  bool _sttReady = false; bool _sttTried = false; bool _listening = false; bool _voiceMode = false;
  // 语音输入：厂商 ASR 优先（系统识别只兜底）。录音器必须 wav 16k 单声道 ——
  // 见 asr_rec.dart 顶部注释：m4a 会被小米这类厂商直接拒。
  final AsrRec _arec = AsrRec();
  AsrVendor? _asrV;
  bool _asrBusy = false;
  bool _stopRequested = false; // 长按在录音器启动完成前就结束了
  Timer? _asrTimer;
  // 流式合帧: 逐 token setState 会让界面"一颤一颤", 攒 66ms 一帧(约 15fps)
  String _pendingDelta = ''; Timer? _flushT;
  // ★4.81.83「一卡一卡」修复之一：思考链以前是**逐 token setState**，
  //   推理模型（deepseek-reasoner / qwen / glm-z1）一吐就是几百上千 token，
  //   等于每 30ms 重建整页 —— 正文那点合帧省下的全被它吃掉。
  //   现在和正文共用同一套合帧：66ms 才落一次。
  String _pendingReason = '';
  // ★4.81.83 待发送附件（图片/视频/文件）
  final List<AiAttachment> _attach = [];
  // 顶栏模型胶囊三态: loading|noModel|noKey|ok
  String _capsule = 'loading';
  // TH-Agent v1: 文本工具协议兜底(不支持原生 function-calling 的厂商也能用工具) / MCP 工具是否需确认
  bool _toolFallback = true; bool _confirmMcp = false;
  StreamSubscription? _regSub;
  // ★4.81.92 融合：点进 AI 对话页，本体就是 DSH（配对后），没有分段、没有二次点击。
  //   _useLight 仅在未配对、用户主动选「轻量对话」临时降级时为真。
  bool _dshPaired = false; String _dshUrl = '';
  bool _useLight = false;
  /// 本机运行包正在起服务：给用户一个明确的「正在启动」而不是白屏
  bool _dshStarting = false;
  /// 本机启动失败原因（非空时引导页改成「重试」而不是「去连服务器」）
  String _dshErr = '';

  double _drawerW(BuildContext c) => (MediaQuery.of(c).size.width * 0.8).clamp(0.0, 340.0);

  @override void initState() { super.initState();
    // 4.81.107：本机运行会被系统在后台回收，回前台要能自己补起来
    WidgetsBinding.instance.addObserver(this);
    _boot();
    // ★2026-10-17 对话头像开关（默认**关** —— 对齐 Kimi 的纯文字对话；设置里可打开）
    SharedPreferences.getInstance().then((p) {
      final v = p.getBool('ai_show_avatar') ?? false;
      if (mounted && v != _showAvatar) setState(() => _showAvatar = v);
    });
    _loadTtsLabel(); // 语音：把当前引擎名读出来显示，别让设置项写着"当前：…"
    _loadAsrLabel(); // 语音输入：同上
    TtsManager.autoRead().then((v) { if (mounted) setState(() => _autoRead = v); });
    _regSub = AiRegistry.onChange.listen((_) {
      if (!mounted) return;
      setState(() {});
      // ★2026-10-17 修「密钥配了还显示未配置」：配置页回来只 setState 是不够的 ——
      //   顶部胶囊的状态是 _refreshCapsule() 单独算的，必须跟着重算。
      _refreshCapsule();
    });
    // 切模块时静默收起抽屉(修复: 切模块回来侧边栏莫名展开/遮罩残留)
    RootNav.moduleTick.addListener(_onModuleTick);
    // 右上角「新会话」按钮触发
    AiSection.newSessionTick.addListener(_onNewSessionTick);
    scroll.addListener(() {
      final dist = scroll.position.maxScrollExtent - scroll.position.pixels;
      final p = dist > 60;
      if (p != pinned) setState(() => pinned = p);
    });
  }
  @override void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _regSub?.cancel();
    RootNav.moduleTick.removeListener(_onModuleTick);
    AiSection.newSessionTick.removeListener(_onNewSessionTick);
    _flushT?.cancel(); _stt.cancel();
    _asrTimer?.cancel(); _arec.dispose();
    input.dispose(); scroll.dispose(); super.dispose(); }
  void _onModuleTick() { if (RootNav.currentModuleKey != 'AI') _closeDrawerSilent(); }
  Future<void> _onNewSessionTick() async {
    final (p, m) = await AiRegistry.lastModel(); // 与启动逻辑一致: 沿用上次用的模型
    setState(() { session = AiStore.create(p, m); _closeDrawerSilent(); });
    _refreshCapsule();
    Haptic.light();
  }
  Future<void> _boot() async {
    // ★4.81.127：整条启动链加硬超时。原先 8 个 await 串行且无上限，
    //   任一 load() 卡住（比如存储读取被系统冻结）页面就永远停在 session==null 的转圈上。
    try {
      await _bootInner().timeout(const Duration(seconds: 25));
    } catch (e) {
      AppLog.add('ai', 'warn', 'AI 启动链超时/异常，已降级: $e');
      if (!mounted) return;
      setState(() {
        _dshStarting = false;
        _useLight = true;
        session ??= AiStore.create('deepseek', 'deepseek-chat');
      });
    }
  }

  Future<void> _bootInner() async {
    await AiStore.load();
    await Mcp.init();
    await AiAgents.load();
    await AiInstruct.load();
    await AiMemory.load();
    final prefs = await SharedPreferences.getInstance();
    _webSearchOn = prefs.getBool('ai_websearch_on') ?? false;
    _mcpOn = prefs.getBool('ai_mcp_on') ?? true;
    _skillId = prefs.getString('ai_skill') ?? '';
    _ctxTurns = prefs.getInt('ai_ctx_turns') ?? 0;
    _toolFallback = prefs.getBool('ai_tool_fallback') ?? true;
    _confirmMcp = prefs.getBool('ai_confirm_mcp') ?? false;
    // ★4.81.92 融合：AI 对话页默认就是 DSH，不再有模式切换/档位记忆。
    await DshRemote.load();
    // ★4.81.106 两种形态：装了运行包并选了「本机运行」就走 127.0.0.1 上的 PRoot 容器；
    //   否则仍是连家里那台。启动要几十秒，所以先让页面出来、再异步起服务。
    await DshPack.I.load();
    _dshUrl = DshRemote.consoleUrl();
    _dshPaired = DshRemote.base.isNotEmpty && DshRemote.token.trim().isNotEmpty;
    if (DshPack.I.enabled) {
      _dshStarting = true;
      if (mounted) setState(() {});
      // 不 await：首帧不能被 180 秒的启动预算堵住
      unawaited(_startLocalDsh());
    }
    final (p, m) = await AiRegistry.lastModel();
    if (AiStore.sessions.isEmpty) { session = AiStore.create(p, m); }
    else { session = AiStore.sessions.first; }
    _refreshCapsule();
    if (mounted) setState(() {});
  }

  /// 起本机 DSH：成功后 _dshUrl 必须用**带 token 的地址**，
  /// 否则 DSH 一律 401（它会下发 dsh-auth cookie，只用拿一次 token 换）。
  Future<void> _startLocalDsh() async {
    // ★4.81.127 修「AI 页转一小时都进不去」：start() 内部虽有 180s 预算，但
    //   runtimeReady()/_pickPort()/进程 spawn 任一环节挂住就永远不返回，
    //   而 _dshStarting 一旦为真，body 只剩一个转圈、没有任何出口 —— 死胡同。
    //   这里加外层硬超时 + 失败自动降级到轻量对话，页面永远可进。
    bool ok = false;
    try {
      ok = await DshPack.I.start().timeout(const Duration(seconds: 200),
          onTimeout: () => false);
    } catch (e) {
      AppLog.add('dsh', 'warn', '本机 DSH 启动异常: $e');
      ok = false;
    }
    if (!mounted) return;
    setState(() {
      _dshStarting = false;
      if (ok) {
        _dshUrl = DshPack.I.consoleUrl;
        _dshPaired = true;
        _useLight = false;
      } else {
        // 起不来就别把人挡在门外：自动退回轻量对话，顶部给原因。
        _dshErr = DshPack.I.message.isEmpty ? '本机运行未能在限定时间内启动' : DshPack.I.message;
        _useLight = true;
        AppLog.add('dsh', 'warn', '本机 DSH 未启动，已自动降级: $_dshErr');
      }
    });
  }

  /// 回到前台时把本机运行补齐。
  ///
  /// 为什么必须做：Android 会在后台冻结/回收进程，PRoot 里的 node 跟着一起没。
  /// 用户看到的是「AI 页白屏/连不上」，而修复动作（重启 PRoot）本来可以自动完成。
  /// 三种情况要分开：
  ///   · 用户根本没选本机运行 → 什么都不做；
  ///   · 还活着 → 什么都不做（无脑重起会换 token、WebView 重载，白闪一下）；
  ///   · 死了 → 重起；起完 token 变了，`ValueKey(url)` 会让 WebView 换新页重新鉴权。
  @override
  void didChangeAppLifecycleState(AppLifecycleState s) {
    if (s != AppLifecycleState.resumed) return;
    unawaited(_healLocalDsh());
  }

  Future<void> _healLocalDsh() async {
    if (!DshPack.I.enabled || _dshStarting) return;
    if (await DshPack.I.healthOk()) return;
    _dshStarting = true;
    _dshErr = '';
    AppLog.add('dsh', 'info', '回到前台发现本机运行已断开，自动重启');
    if (mounted) setState(() {});
    await _startLocalDsh();
  }

  // ── 抽屉手势(边缘36px右滑开·跟手·速度/距离双判定·惯性动画·震动反馈) ──
  double _cum = 0;
  late final AnimationController _drawerAnim = AnimationController(vsync: this, duration: const Duration(milliseconds: 260));
  void _applyDrag(double dx) {
    final w = _drawerW(context);
    final base = _drawerOpen ? w : 0.0;
    setState(() => _drawerP = ((base + dx) / w).clamp(0.0, 1.0));
  }
  void _settleDrag(double dx, double vx) {
    _applyDrag(dx);
    // 速度优先(惯性): 快甩即开/关; 慢拖看距离阈值 0.4
    final open = vx > 350 ? true : vx < -350 ? false : _drawerP >= 0.4;
    _animateDrawerTo(open);
  }
  void _animateDrawerTo(bool open) {
    if (open && !_drawerOpen) Haptic.medium(); // 滑出抽屉震动
    if (!open && _drawerOpen) Haptic.light(); // 收起轻震
    _drawerOpen = open;
    final from = _drawerP;
    _drawerAnim.stop();
    _drawerAnim.removeListener(_drawerTick);
    void tick() => setState(() => _drawerP = from + ((open ? 1.0 : 0.0) - from) * Curves.easeOutCubic.transform(_drawerAnim.value));
    _drawerTick = tick;
    _drawerAnim.addListener(tick);
    _drawerAnim.forward(from: 0);
  }
  VoidCallback _drawerTick = () {};
  void _openDrawer() { _animateDrawerTo(true); }
  void _closeDrawer() => _animateDrawerTo(false);
  void _closeDrawerSilent() { // 切模块时静默收起(不震动不动画)
    _drawerAnim.stop();
    if (_drawerOpen || _drawerP > 0) setState(() { _drawerOpen = false; _drawerP = 0.0; });
  }

  // ── 模型快捷切换面板(Kimi 同款): 常用模型(可在抽屉长按模型设置) + 思考等级 + 对话长度 ──
  static final _thinkRe = RegExp(r'reason|thinking|qwq|\bo1|\bo3|\bo4|\br1|k1\.5|k2|glm-4\.5|hunyuan-t', caseSensitive: false);
  bool get _supportsThinking => session != null && _thinkRe.hasMatch(session!.model);
  Future<List<String>> _quickModels() async {
    final p = await SharedPreferences.getInstance();
    return p.getStringList('ai_quick_models') ?? [];
  }
  Future<void> _toggleQuick(String prov, String model) async {
    final p = await SharedPreferences.getInstance();
    final list = p.getStringList('ai_quick_models') ?? [];
    final e = '$prov|$model';
    if (list.contains(e)) { list.remove(e); } else { list.insert(0, e); if (list.length > 3) list.removeLast(); }
    await p.setStringList('ai_quick_models', list);
  }
  Future<String> _thinkLevel() async {
    final p = await SharedPreferences.getInstance();
    return p.getString('ai_think_${session?.model}') ?? '标准';
  }
  void _quickSheet() {
    Haptic.tap();
    showModalBottomSheet(context: context, builder: (c2) => StatefulBuilder(builder: (c2, setD) {
      return FutureBuilder<List<String>>(future: _quickModels(), builder: (_, snap) {
        final list = snap.data ?? (session == null ? <String>[] : ['${session!.providerId}|${session!.model}']);
        return SafeArea(child: Padding(padding: const EdgeInsets.fromLTRB(8, 16, 8, 16), child: Column(mainAxisSize: MainAxisSize.min, children: [
          for (final e in list) () {
            final parts = e.split('|'); final pid = parts.first; final mid = parts.length > 1 ? parts.sublist(1).join('|') : '';
            final prov = AiRegistry.byId(pid);
            final on = session?.providerId == pid && session?.model == mid;
            return ListTile(
              leading: VendorIcon(pid, size: 26),
              title: Text(mid, style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600)),
              subtitle: Text(prov?.name ?? pid, style: const TextStyle(fontSize: 11)),
              trailing: on ? const Icon(Icons.check, color: Colors.blueAccent) : IconButton(icon: const Icon(Icons.star_border, size: 18),
                tooltip: '移出常用', onPressed: () async { await _toggleQuick(pid, mid); setD(() {}); }),
              onTap: () async { await AiRegistry.setLastModel(pid, mid);
                if (session != null) { session!.providerId = pid; session!.model = mid; }
                setState(() {}); AiStore.save(); if (c2.mounted) Navigator.pop(c2); });
          }(),
          if (list.isEmpty) const Padding(padding: EdgeInsets.all(20),
            child: Text('还没有常用模型 · 去抽屉模型列表长按任意模型设为常用', style: TextStyle(fontSize: 12, color: Colors.grey))),
          const Divider(),
          ListTile(dense: true, leading: const Icon(Icons.add_circle_outline, size: 20), title: const Text('新会话', style: TextStyle(fontSize: 14)),
            subtitle: const Text('快速对话, 即时响应', style: TextStyle(fontSize: 11)),
            onTap: () { Navigator.pop(c2); _newChat(); }),
          if (_supportsThinking)
            ListTile(dense: true, leading: const Icon(Icons.psychology_outlined, size: 20), title: const Text('思考等级', style: TextStyle(fontSize: 14)),
              trailing: FutureBuilder<String>(future: _thinkLevel(), builder: (_, s) => Text(s.data ?? '标准', style: const TextStyle(fontSize: 12, color: Colors.grey))),
              onTap: () async {
                final p = await SharedPreferences.getInstance();
                const lv = ['低', '标准', '高'];
                final cur = p.getString('ai_think_${session?.model}') ?? '标准';
                final nxt = lv[(lv.indexOf(cur) + 1) % 3];
                await p.setString('ai_think_${session?.model}', nxt);
                setD(() {});
              }),
          ListTile(dense: true, leading: const Icon(Icons.history_edu, size: 20), title: const Text('对话长度', style: TextStyle(fontSize: 14)),
            trailing: const Icon(Icons.chevron_right, size: 18),
            onTap: () { Navigator.pop(c2); _ctxSheet(context); }),
        ])));
      });
    }));
  }


  void _newChat({String? agentId, String? system}) {
    // 空对话复用: 当前会话一条消息都没有时直接沿用, 不产生垃圾会话
    if (session != null && session!.messages.isEmpty && agentId == null && system == null) {
      _closeDrawer(); return;
    }
    setState(() { session = AiStore.create(session?.providerId ?? 'deepseek', session?.model ?? 'deepseek-chat', agentId: agentId, system: system); streaming = ''; });
    _refreshCapsule();
    _closeDrawer();
  }

  // ── 厂商能力自适应: 记住"这家不吃原生 tools 参数", 之后直接把工具清单写进 system 走文本协议 ──
  static const _kNoNative = 'ai_no_native_tools';
  Future<bool> _noNativeTools(String provId) async {
    final p = await SharedPreferences.getInstance();
    return (p.getStringList(_kNoNative) ?? const []).contains(provId);
  }
  Future<void> _markNoNativeTools(String provId) async {
    final p = await SharedPreferences.getInstance();
    final l = p.getStringList(_kNoNative) ?? <String>[];
    if (l.contains(provId)) return;
    l.add(provId);
    await p.setStringList(_kNoNative, l);
  }

  // 工具审批闸门: confirm 级工具(改文件/删文件/写剪贴板/打开链接/分享/朗读)默认要用户点一下
  Future<bool> _approveTool(String name, Map<String, dynamic> args) async {
    if (!mounted) return false;
    var pretty = '';
    try { pretty = const JsonEncoder.withIndent('  ').convert(args); } catch (_) { pretty = '$args'; }
    if (pretty.length > 900) pretty = '${pretty.substring(0, 900)}…';
    final ok = await showDialog<bool>(context: context, builder: (c) => AlertDialog(
      title: Row(children: [const Icon(Icons.gpp_maybe_outlined, size: 20), const SizedBox(width: 8),
        const Expanded(child: Text('AI 想执行一个操作', style: TextStyle(fontSize: 15)))]),
      content: SingleChildScrollView(child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text(name, style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 13.5)),
        const SizedBox(height: 8),
        Container(padding: const EdgeInsets.all(10), decoration: BoxDecoration(
          color: Theme.of(c).colorScheme.surfaceContainerHighest.withValues(alpha: 0.5),
          borderRadius: BorderRadius.circular(8)),
          child: SelectableText(pretty.isEmpty ? '(无参数)' : pretty, style: const TextStyle(fontSize: 12, fontFamily: 'monospace'))),
      ])),
      actions: [
        TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('拒绝')),
        FilledButton(onPressed: () => Navigator.pop(c, true), child: const Text('允许执行')),
      ]));
    return ok == true;
  }

  // 统一工具执行: 本机工具(local_*)走 LocalTools, 其余走 MCP
  Future<String> _runTool(String serverId, String name, Map<String, dynamic> args) async {
    final agent = AiAgents.byId(session?.agentId);
    final isLocal = serverId == 'local';
    final needConfirm = !(agent?.autoApprove ?? false) &&
      (AiTools.risk(name) == ToolRisk.confirm || (!isLocal && _confirmMcp));
    if (needConfirm && !await _approveTool(name, args)) return '用户拒绝了本次工具调用「$name」, 请改用其他方式或直接说明你无法完成。';
    if (isLocal) return LocalTools.call(name, args);
    final result = await Mcp.callTool(serverId, name, args);
    final out = [ for (final c in (result['content'] as List? ?? [])) '${c['text'] ?? c}' ].join('\n');
    return out.isEmpty ? jsonEncode(result) : out;
  }

  // ── 5.1.2(i) 第三方 AI 数据披露（Apple 2025-11 新增）──────────────────
  // 指南原文："you must clearly disclose where personal data will be shared with
  // third parties, including with third-party AI, and obtain explicit permission
  // before doing so." ⇒ 发送前必须**先披露、拿到显式同意**，不能事后补一句。
  // 同意落 prefs 只问一次；欢迎页另有常驻披露文案兜底（新用户/换设备都看得见）。
  static const _disclosureOkKey = 'ai_disclosure_ok';

  Future<bool> _ensureAiDisclosure() async {
    final p = await SharedPreferences.getInstance();
    if (p.getBool(_disclosureOkKey) == true) return true;
    if (!mounted) return false;
    final ok = await showDialog<bool>(
        context: context,
        builder: (c2) => AlertDialog(
              title: const Text('AI 数据使用说明'),
              content: const Text(
                  'AI 功能由第三方大模型服务提供（如 OpenAI、Google、DeepSeek 等，'
                  '取决于你选择的模型）。\n\n'
                  '· 你输入的文字、对话上下文与联网搜索内容会发送到所选第三方 AI '
                  '服务商进行处理，用于生成回复；\n'
                  '· 这些内容会离开本设备，请勿输入密码、身份证号等敏感信息；\n'
                  '· 各服务商的隐私政策以其官方公布为准。\n\n'
                  '同意后才可使用 AI 对话。',
                  style: TextStyle(fontSize: 13, height: 1.6)),
              actions: [
                TextButton(
                    onPressed: () => Navigator.pop(c2, false),
                    child: const Text('暂不使用')),
                FilledButton(
                    onPressed: () => Navigator.pop(c2, true),
                    child: const Text('同意并继续')),
              ],
            ));
    if (ok != true) return false;
    await p.setBool(_disclosureOkKey, true);
    return true;
  }

  Future<void> _send() async {
    final text = input.text.trim();
    // ★4.81.83：只发附件不打字也算一条消息（否则"发了张图"会被当成空输入忽略）
    if ((text.isEmpty && _attach.isEmpty) || session == null) return;
    // ★ 5.1.2(i)：发送前先披露并取得显式同意。拒绝 → 不发送（内容不出设备）。
    if (!await _ensureAiDisclosure()) return;
    // 生成中 → 进入排队(Kimi 同款)
    if (sending) { input.clear(); setState(() => _queue.add(text));
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('已加入排队, 上一条完成后自动发送')));
      return; }
    final prov = AiRegistry.byId(session!.providerId);
    if (prov == null) return;
    if ((await AiRegistry.keyOf(prov.id)).isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('当前模型未配置 API Key · 点抽屉顶部设置去配置 ${prov.name}')));
      return;
    }
    // ── 附件 → 多模态 content ──
    // 会话里存**OpenAI 形状**：它是安卓端唯一的真相，切到 Claude 时由
    // AiAttach.openaiToAnthropic 现算（而不是存两份，存两份必然漂移）。
    final atts = List<AiAttachment>.from(_attach);
    final provNow = AiRegistry.byId(session!.providerId);
    final visionOk = provNow == null
        ? true
        : await AiCaps.supports(provNow.id, session!.model, AiCaps.visionKey);
    final videoOk = provNow == null
        ? true
        : await AiCaps.supports(provNow.id, session!.model, AiCaps.videoKey);
    final content = AiAttach.contentFor(
        text: text, items: atts, vision: visionOk, video: videoOk);
    input.clear();
    setState(() {
      session!.messages.add({
        'role': 'user',
        'content': content,
        // 展示用的图片副本：缩略图直接进气泡，不用再从 content 里反解
        if (atts.where((a) => a.isImage).isNotEmpty)
          'imgs': [for (final a in atts.where((a) => a.isImage)) {'data': a.dataUri, 'name': a.name}],
      });
      if (session!.title == '新对话') {
        final t = text.isNotEmpty ? text : (atts.isEmpty ? '新对话' : '${atts.length} 个附件');
        session!.title = t.length > 18 ? '${t.substring(0, 18)}…' : t;
      }
      _attach.clear();
      sending = true; streaming = ''; _reasoning = ''; _steps.clear();
      _pendingDelta = ''; _pendingReason = '';
    });
    AiStore.save();
    _jumpBottom();
    // 上下文管理: 系统消息 + 最近 N 轮(0=全部), 技能注入上下文
    var msgs = session!.messages;
    if (_ctxTurns > 0) {
      final sys = msgs.where((m) => m['role'] == 'system').toList();
      final rest = msgs.where((m) => m['role'] != 'system').toList();
      final keep = rest.length > _ctxTurns ? rest.sublist(rest.length - _ctxTurns) : rest;
      msgs = [...sys, ...keep];
    }
    // ── TH-Agent v1 上下文装配 ──
    // 顺序(由弱到强): 全局指令/人格 → 智能体人格 → 技能 → 长期记忆 → 会话钉注 → 工具清单
    final agent = AiAgents.byId(session!.agentId);
    final pins = await AiPins.get(session!.id);
    var skillSys = '';
    if (_skillId.isNotEmpty) {
      for (final s in kAiSkills) { if (s['id'] == _skillId) { skillSys = '${s['system']}'; break; } }
    }
    // 工具表: MCP + 本机, 并受当前智能体的授权(allow/deny)约束
    final toolTable = AiTools.filter(
      _mcpOn ? [...Mcp.allTools(), ...LocalTools.schemas()] : <Map<String, dynamic>>[], agent);
    // 工具清单只在"该厂商确实不吃原生 tools 参数"(前几轮探测出来的)时才注入 system —— 否则平白多烧 token
    final noNative = await _noNativeTools(prov.id);
    final stack = await AiContext.systemStack(agent: agent, skillSystem: skillSys, pins: pins,
      toolManifest: _toolFallback && noNative && toolTable.isNotEmpty, tools: toolTable);
    msgs = [...stack, ...msgs.where((m) => m['role'] != 'system')];
    // 上下文预算压缩: 超预算时把早期消息折叠成摘要, 保留最近若干轮原文
    msgs = AiCompress.compress(msgs);
    // 联网搜索: 先检索再把结果注入上下文(会话里只保留用户原文)
    if (_webSearchOn) {
      try {
        if (await WebSearch.configured()) {
          setState(() => _steps.add({'icon': 'search', 'text': '联网搜索: $text', 'status': 'running'}));
          final items = await WebSearch.search(text);
          if (items.isNotEmpty) {
            msgs = [...msgs.sublist(0, msgs.length - 1),
              {'role': 'user', 'content': WebSearch.toContext(text, items)}, msgs.last];
          }
          setState(() { _steps.last['status'] = 'done'; _steps.last['text'] = '联网搜索完成 · ${items.length} 条结果'; });
        } else {
          ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('联网搜索未配置 · 点输入框左侧 + → 联网搜索 去配置')));
        }
      } catch (e) {
        setState(() { if (_steps.isNotEmpty) { _steps.last['status'] = 'error'; } });
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('联网搜索失败: $e')));
      }
    }
    try {
      // 思考等级: 仅支持思考类模型时注入 reasoning_effort
      Map<String, dynamic>? extra;
      if (_thinkRe.hasMatch(session!.model)) {
        final lv = await _thinkLevel();
        if (lv != '标准') extra = {'reasoning_effort': lv == '低' ? 'low' : 'high'};
      }
      final full = await AiChat.chat(provider: prov, model: session!.model, messages: msgs,
        mcpTools: toolTable.isEmpty ? null : toolTable,
        toolExecutor: _runTool, extraBody: extra,
        // 智能体决定这轮最多能"想-做-看"几轮; 不支持原生 function-calling 的厂商走文本协议
        maxRounds: agent?.maxRounds ?? 8, textToolFallback: _toolFallback,
        onToolsUnsupported: () => _markNoNativeTools(prov.id),
        // 思考链同样合帧（见 _pendingReason 注释）。不 setState，只攒字符串。
        onReasoning: (r) { _pendingReason += r; _scheduleFlush(); },
        onToolCall: (name) { setState(() {
          for (final s in _steps) { if (s['status'] == 'running') s['status'] = 'done'; }
          _steps.add({'icon': 'tool', 'text': '正在调用工具 $name', 'status': 'running'});
        }); if (!pinned) _jumpBottom(); },
        onDelta: (d) { _pendingDelta += d; _scheduleFlush(); });
      // 收尾前把未落盘的尾巴冲掉, 避免最后几个 token 延迟一帧
      _flushT?.cancel(); _flushT = null;
      if (_pendingDelta.isNotEmpty) { streaming += _pendingDelta; _pendingDelta = ''; }
      if (_pendingReason.isNotEmpty) { _reasoning += _pendingReason; _pendingReason = ''; }
      setState(() {
        for (final s in _steps) { if (s['status'] == 'running') s['status'] = 'done'; }
        session!.messages.add({'role': 'assistant', 'content': full,
          if (_reasoning.isNotEmpty) 'reasoning': _reasoning,
          if (_steps.isNotEmpty) 'steps': jsonEncode(_steps)});
        streaming = '';
      });
    } catch (e) {
      // ★4.81.83：发失败才降级，且只记"像是这类输入不被支持"的错。
      //   下一次用户再发图会收到一句提醒（不是拦截），这比预判能力表可靠得多。
      if (atts.isNotEmpty) {
        final msg = '$e';
        if (AiCaps.looksLikeUnsupported(msg, AiCaps.visionKey)) {
          await AiCaps.markFail(session!.providerId, session!.model,
              atts.any((a) => a.isImage) ? AiCaps.visionKey : AiCaps.videoKey, msg);
        }
      }
      setState(() { session!.messages.add({'role': 'assistant', 'content': '出错了: $e',
        if (_reasoning.isNotEmpty) 'reasoning': _reasoning,
        if (_steps.isNotEmpty) 'steps': jsonEncode(_steps)}); streaming = ''; });
    }
    AiStore.save();
    setState(() { sending = false; _reasoning = ''; _steps.clear(); });
    _jumpBottom();
    _maybeAutoRead();
    // 队列下一条自动发送
    if (!queuePaused && _queue.isNotEmpty) { input.text = _queue.removeAt(0); _send(); }
  }

  // 排队面板: 立即发送/编辑/删除 + 暂停排队/清空排队
  void _queueSheet() {
    showModalBottomSheet(context: context, builder: (c2) => StatefulBuilder(builder: (c2, setD) => SafeArea(child: Column(mainAxisSize: MainAxisSize.min, children: [
      Padding(padding: const EdgeInsets.fromLTRB(16, 12, 8, 4), child: Row(children: [
        Text('排队中 (${_queue.length})', style: const TextStyle(fontSize: 15, fontWeight: FontWeight.bold)),
        const Spacer(),
        PopupMenuButton<String>(icon: const Icon(Icons.more_vert, size: 20), onSelected: (v) {
          if (v == 'pause') { setState(() => queuePaused = !queuePaused); setD(() {}); }
          if (v == 'clear') { setState(() => _queue.clear()); Navigator.pop(c2); }
        }, itemBuilder: (_) => [
          PopupMenuItem(value: 'pause', child: Text(queuePaused ? '▶ 继续排队' : '⏸ 暂停排队')),
          const PopupMenuItem(value: 'clear', child: Text('清空排队', style: TextStyle(color: Colors.redAccent))),
        ]),
      ])),
      Flexible(child: ListView(shrinkWrap: true, children: [
        for (var i = 0; i < _queue.length; i++)
          Card(margin: const EdgeInsets.symmetric(horizontal: 12, vertical: 4), child: Padding(padding: const EdgeInsets.all(10), child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              CircleAvatar(radius: 10, child: Text('${i + 1}', style: const TextStyle(fontSize: 10))),
              const SizedBox(width: 8),
              Expanded(child: Text(_queue[i], maxLines: 4, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 13))),
            ]),
            Row(children: [
              TextButton.icon(onPressed: () { final t = _queue.removeAt(i); input.text = t; Navigator.pop(c2); _send(); },
                icon: const Icon(Icons.send, size: 14), label: const Text('立即发送', style: TextStyle(fontSize: 12))),
              TextButton.icon(onPressed: () { input.text = _queue.removeAt(i); setState(() {}); Navigator.pop(c2); },
                icon: Icon(Icons.edit_outlined, size: 14), label: Text(tr('编辑'), style: TextStyle(fontSize: 12))),
              TextButton.icon(onPressed: () { setState(() => _queue.removeAt(i)); setD(() {}); if (_queue.isEmpty) Navigator.pop(c2); },
                icon: Icon(Icons.delete_outline, size: 14, color: Colors.redAccent), label: Text(tr('删除'), style: TextStyle(fontSize: 12, color: Colors.redAccent))),
            ]),
          ]))),
      ])),
    ]))));
  }
  /// 合帧落地：66ms 一次 setState，正文与思考链共用同一个定时器。
  /// 之所以要合并：以前正文合帧了、思考链没合帧，推理模型的输出照旧把界面
  /// 打成 PPT —— 用户看到的"一卡一卡"多半就是这一段。
  void _scheduleFlush() {
    _flushT ??= Timer(const Duration(milliseconds: 66), () {
      _flushT = null;
      if (!mounted) return;
      if (_pendingDelta.isEmpty && _pendingReason.isEmpty) return;
      setState(() {
        if (_pendingDelta.isNotEmpty) { streaming += _pendingDelta; _pendingDelta = ''; }
        if (_pendingReason.isNotEmpty) { _reasoning += _pendingReason; _pendingReason = ''; }
        for (final st in _steps) { if (st['status'] == 'running') st['status'] = 'done'; }
      });
      if (!pinned) _jumpBottom();
    });
  }

  /// 消息里存的图片条目可能是 {'data': dataUri} 也可能是裸 dataUri 字符串，
  /// 统一取 base64 字节（Image.memory 不认 data URI）。
  Uint8List _imgBytesOf(Object? e) {
    var raw = e is Map ? '${e['data'] ?? ''}' : '${e ?? ''}';
    final comma = raw.indexOf(',');
    if (raw.startsWith('data:') && comma > 0) raw = raw.substring(comma + 1);
    try { return base64Decode(raw); } catch (_) { return Uint8List(0); }
  }

  void _previewImage(String dataUri) {
    final b = _imgBytesOf(dataUri);
    if (b.isEmpty) return;
    showDialog<void>(context: context, builder: (c) => Dialog(
      backgroundColor: Colors.black,
      insetPadding: const EdgeInsets.all(8),
      child: GestureDetector(onTap: () => Navigator.pop(c),
        child: InteractiveViewer(child: Image.memory(b, fit: BoxFit.contain)))));
  }

  /// 把当前界面截下来当附件发（排查"这里显示不对"最快的手段）。
  /// 走 AgentTargets.shoot()：它截的是根 RepaintBoundary，不含系统栏，
  /// 也不会把 App 自己截掉一半 —— 比系统截屏 API 更可控。
  Future<void> _attachScreenshot() async {
    try {
      final png = await AgentTargets.shoot();
      if (png == null || png.isEmpty) {
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(tr('截屏失败，换个页面再试'))));
        return;
      }
      setState(() => _attach.add(AiAttachment(
            kind: AiAttachKind.image,
            name: 'screenshot.png',
            bytes: AiAttach.compressImage(png),
            mime: 'image/jpeg',
          )));
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(trf('截屏失败：{e}', {'e': '$e'}))));
    }
  }

  /// 附件选择：图/视频/文件。选完先按"上次失败记录"提醒一句，**仍然放行**。
  Future<void> _pickAttach(String kind) async {
    try {
      final got = <AiAttachment>[];
      if (kind == 'camera') {
        final a = await AiAttach.pickCamera();
        if (a != null) got.add(a);
      } else if (kind == 'gallery') {
        got.addAll(await AiAttach.pickImages());
      } else if (kind == 'video') {
        final a = await AiAttach.pickFile(videoOnly: true);
        if (a != null) got.add(a);
      } else {
        final a = await AiAttach.pickFile();
        if (a != null) got.add(a);
      }
      if (got.isEmpty || !mounted) return;
      // ★提醒而非拦截（用户明确要求）：上次这个模型发图失败过，就先说一句，
      //   用户点头照发。绝不出现"按钮灰掉/弹窗禁止"。
      final prov = session == null ? null : AiRegistry.byId(session!.providerId);
      if (prov != null) {
        for (final a in got) {
          final cap = a.isImage ? AiCaps.visionKey : 'file';
          final why = await AiCaps.lastFail(prov.id, session!.model, cap);
          if (why == null || !mounted) continue;
          final go = await showDialog<bool>(context: context, builder: (c) => AlertDialog(
            title: Text(tr('这个模型上次没发成功')),
            // 注意：**不要**在 trf 的 key 里写 \n —— 自检器会把转义还原成真换行，
            //   于是"键"变成多行字符串，字典里永远对不上（也会污染自检输出）。
            //   多行文案一律拆成多个 Text。
            content: Column(mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(trf('{m} 上次处理这类附件失败过：{w}', {'m': session!.model, 'w': why})),
              const SizedBox(height: 10),
              Text(tr('可能不支持。仍然发送吗？')),
            ]),
            actions: [
              TextButton(onPressed: () => Navigator.pop(c, false), child: Text(tr('先不发'))),
              FilledButton(onPressed: () => Navigator.pop(c, true), child: Text(tr('仍然发送'))),
            ]));
          if (go != true) return;
        }
      }
      setState(() => _attach.addAll(got));
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(trf('选择附件失败：{e}', {'e': '$e'}))));
    }
  }

  void _jumpBottom() { WidgetsBinding.instance.addPostFrameCallback((_) {
    if (scroll.hasClients) scroll.jumpTo(scroll.position.maxScrollExtent); }); }

  @override Widget build(BuildContext c) {
    final w = _drawerW(c);
    final dark = Theme.of(c).brightness == Brightness.dark;
    return Scaffold(body: Stack(children: [
      // 主内容(抽屉打开时整体右移, 与网站一致)
      Transform.translate(offset: Offset(_drawerP * w, 0), child: _mainBody(c, dark)),
      // 遮罩(右侧露出1/5, 点击关闭)
      if (_drawerP > 0) Positioned.fill(child: GestureDetector(onTap: _closeDrawer,
        child: Container(color: Colors.black.withValues(alpha: 0.35 * _drawerP)))),
      // 抽屉(打开时其上左滑可关: 普通手势即可, 抽屉在最上层)
      Transform.translate(offset: Offset(-w * (1 - _drawerP), 0),
        child: SizedBox(width: w, child: GestureDetector(
          onHorizontalDragStart: _drawerOpen ? (_) => _cum = 0 : null,
          onHorizontalDragUpdate: _drawerOpen ? (d) { _cum += d.delta.dx; _applyDrag(_cum); } : null,
          onHorizontalDragEnd: _drawerOpen ? (d) { _settleDrag(_cum, d.velocity.pixelsPerSecond.dx); } : null,
          child: _drawer(c, dark)))),
      // 边缘热区: 整页可右滑开抽屉（2026-10-17 用户要求）
      // ★★2026-10-30 真 bug 修复（用户反馈「AI 页各种点击输入都没反应」）：
      //   原来这里是 `Positioned.fill(child: RawGestureDetector(child: Container(color: Colors.transparent)))`，
      //   RawGestureDetector 默认 deferToChild + 不透明 Container ⇒ 这层**把底下整页的点击/滚动全吞了**：
      //   ☰（左上角）、输入框、消息列表全都点不动。视觉上"什么都没有反应"，但日志里一个异常都没有。
      //   对齐 module_drawer.dart 的正确写法：HitTestBehavior.translucent（事件往下传，自己只认横向滑动）
      //   + SizedBox.expand（不画不透明色块）。点按归按钮、竖滑归列表、横滑才归它。
      if (!_drawerOpen) Positioned.fill(
        child: RawGestureDetector(
          behavior: HitTestBehavior.translucent,
          gestures: { EdgeSwipeRecognizer: GestureRecognizerFactoryWithHandlers<EdgeSwipeRecognizer>(
          () => EdgeSwipeRecognizer(),
          (r) { r.onUpdate = (dx) { if (dx > 0) _applyDrag(dx); };
                r.onEnd = (dx, vx) { if (dx > 0) _settleDrag(dx, vx); }; }) },
          child: const SizedBox.expand())),
    ]));
  }

  /// 完全体页签的配对引导：没配对时直接推配对页，回来自动刷新成控制台。
  Future<void> _pairDsh(BuildContext c) async {
    await Navigator.push(c,
        MaterialPageRoute<void>(builder: (_) => const DshRemotePage()));
    await DshRemote.load();
    if (!mounted) return;
    setState(() {
      _dshPaired = DshRemote.base.isNotEmpty && DshRemote.token.trim().isNotEmpty;
      _dshUrl = DshRemote.consoleUrl();
      if (_dshPaired) _useLight = false; // 连上就直接进 DSH 对话
    });
    if (_dshPaired) Haptic.medium();
  }

  // ── 主区: 已配对=AI 对话本体就是 DSH；未配对=引导页；可临时降级轻量对话 ──
  Widget _mainBody(BuildContext c, bool dark) {
    final s = session;
    final dshMode = _dshPaired && !_useLight;
    return Scaffold(
      appBar: AppBar(
        leading: IconButton(icon: const Icon(Icons.menu), onPressed: _openDrawer),
        title: dshMode
          ? Text(tr('完全体'), style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600))
          : GestureDetector(onTap: () {
              // 未配密钥时点胶囊直达厂商配置页; 已配则开快捷切换
              if (_capsule == 'noKey') {
                Navigator.push(c, MaterialPageRoute(builder: (_) => const AiProvidersPage()))
                  .then((_) => _refreshCapsule());
              } else { _quickSheet(); }
            },
            child: Container(padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
              decoration: BoxDecoration(color: Theme.of(c).cardTheme.color, borderRadius: BorderRadius.circular(18)),
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                Flexible(child: Text(
                  _capsule == 'noKey' ? '未配置密钥 · 点我配置'
                    : (s == null || s.model.isEmpty) ? '当前无模型' : s.model,
                  style: TextStyle(fontSize: 13, color: _capsule == 'noKey' ? Colors.orange : null),
                  overflow: TextOverflow.ellipsis)),
                const Icon(Icons.arrow_drop_down, size: 18)]))),
        actions: dshMode ? [] : [
          if (_useLight) IconButton(icon: const Icon(Icons.bolt_outlined), tooltip: tr('完全体'),
            onPressed: () => setState(() => _useLight = false)),
          IconButton(icon: const Icon(Icons.add), tooltip: '新对话', onPressed: () => _newChat()),
        ]),
      body: _dshStarting
        ? Center(child: Column(mainAxisSize: MainAxisSize.min, children: [
            const SizedBox(width: 28, height: 28,
                child: CircularProgressIndicator(strokeWidth: 2.5)),
            const SizedBox(height: 14),
            Text(tr('正在启动本机 AI'),
                style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600)),
            const SizedBox(height: 6),
            Text(tr('首次启动要展开运行环境，之后会快很多'),
                style: TextStyle(fontSize: 12, color: Theme.of(c).colorScheme.outline)),
            const SizedBox(height: 18),
            // ★4.81.127：转圈页必须有出口。原先只能干等，起不来就是一小时进不去。
            OutlinedButton.icon(
              onPressed: () => setState(() {
                _dshStarting = false;
                _useLight = true;
              }),
              icon: const Icon(Icons.bolt_outlined, size: 18),
              label: Text(tr('不等了，先用轻量对话')),
            ),
          ]))
        : dshMode
        // ★融合关键：不再有分段/IndexedStack —— 配对后这一整块就是 DSH 对话。
        // ★4.81.106：url 里带 token，且必须随 url 变而重建 WebView（改 key），
        //   否则第二次启动换了 token 还在用旧 cookie 的页面。
        ? DshConsolePage(key: ValueKey(_dshUrl), url: _dshUrl, title: tr('完全体'), embedded: true, autoChat: true)
        : (_useLight
          ? Column(children: [
              if (_queue.isNotEmpty) InkWell(onTap: _queueSheet, child: Container(
                margin: const EdgeInsets.fromLTRB(12, 6, 12, 0), padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
                decoration: BoxDecoration(color: Theme.of(c).cardTheme.color, borderRadius: BorderRadius.circular(12)),
                child: Row(children: [
                  Icon(queuePaused ? Icons.pause_circle_outline : Icons.playlist_play, size: 18, color: Colors.grey),
                  const SizedBox(width: 8),
                  Expanded(child: Text('排队 | ${_queue.length} 条消息排队中${queuePaused ? ' (已暂停)' : ''}',
                    style: const TextStyle(fontSize: 13))),
                  const Icon(Icons.keyboard_arrow_up, size: 18, color: Colors.grey),
                ]))),
              Expanded(child: s == null ? const Center(child: CircularProgressIndicator())
                : (s.messages.where((m) => m['role'] != 'system').isEmpty && streaming.isEmpty && _reasoning.isEmpty && _steps.isEmpty)
                  ? _emptyHint(c) : _msgList(c, s)),
              _inputBar(c, dark),
            ])
          : _dshGuide(c)),
    );
  }

  // 未配对引导。
  //
  // ★4.81.117 改版（用户截图反馈）：安装包里**已经带了** 170MB 运行环境，
  //   但这一页只给了「去连接（服务器）」一个主按钮 —— 用户看到的就是
  //   「明明塞进来了却还要我连服务器」。现在把「用手机自带的完全体」提为主操作：
  //   点一下 = 从安装包提取（内置包不联网）→ 启动 PRoot → 进对话。
  //   「连家里的服务器」降为次操作（多智能体/插件更强时再用）。
  Widget _dshGuide(BuildContext c) {
    if (DshPack.I.usable) return _localFailed(c);
    final cs = Theme.of(c).colorScheme;
    final p = DshPack.I;
    return Center(
        child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 30),
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              Icon(Icons.bolt_outlined, size: 52, color: cs.primary),
              const SizedBox(height: 14),
              Text(tr('完全体'),
                  style: const TextStyle(
                      fontSize: 17, fontWeight: FontWeight.w600)),
              const SizedBox(height: 8),
              Text(
                tr('运行环境就在安装包里，点一下就能在这台手机上跑；也可以连家里的服务器用多智能体与插件'),
                textAlign: TextAlign.center,
                style: TextStyle(
                    fontSize: 12.5,
                    height: 1.6,
                    color: cs.onSurface.withValues(alpha: 0.6)),
              ),
              const SizedBox(height: 18),
              if (_dshStarting) ...[
                LinearProgressIndicator(
                    value: (p.progress > 0 && p.progress < 1) ? p.progress : null),
                const SizedBox(height: 10),
                Text(
                    p.progressText.isEmpty
                        ? tr('正在准备运行环境')
                        : p.progressText,
                    textAlign: TextAlign.center,
                    style: TextStyle(
                        fontSize: 11.5,
                        color: cs.onSurface.withValues(alpha: 0.55))),
                if (_dshErr.isNotEmpty) ...[
                  const SizedBox(height: 8),
                  Text(_dshErr,
                      textAlign: TextAlign.center,
                      style: const TextStyle(
                          fontSize: 11, color: Colors.redAccent)),
                ],
              ] else ...[
                FilledButton.icon(
                  icon: const Icon(Icons.offline_bolt_outlined, size: 18),
                  label: Text(tr('启用本机完全体')),
                  onPressed: _enableLocal,
                ),
                const SizedBox(height: 8),
                OutlinedButton.icon(
                  icon: const Icon(Icons.link, size: 18),
                  label: Text(tr('连接家里的服务器')),
                  onPressed: () => _pairDsh(c),
                ),
                const SizedBox(height: 4),
                TextButton(
                    onPressed: () => setState(() => _useLight = true),
                    child: Text(tr('轻量对话'))),
              ],
            ])));
  }

  /// 一键启用本机完全体：装（需要时）→ 打开开关 → 启动 → 进对话。
  ///
  /// 「装」这一步对内置包是**纯本地**的（assets 里 170MB 流式落盘 + 解压），
  /// 所以断网也能完成；只有旧包没带资产时才会去云端拉分片（dsh_pack 内部兜底）。
  Future<void> _enableLocal() async {
    if (_dshStarting) return;
    setState(() {
      _dshStarting = true;
      _dshErr = '';
    });
    try {
      if (DshPack.I.state != DshPackState.ready) {
        final ok = await DshPack.I.install(onTick: () {
          if (mounted) setState(() {});
        });
        if (!ok) {
          if (!mounted) return;
          setState(() {
            _dshStarting = false;
            _dshErr = DshPack.I.message.isEmpty
                ? tr('运行环境没装好')
                : DshPack.I.message;
          });
          return;
        }
      }
      await DshPack.I.setEnabled(true);
      await _startLocalDsh();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _dshStarting = false;
        _dshErr = '$e';
      });
    }
  }

  /// 本机运行包在、但服务没起来时的卡片（重试而不是劝用户去连服务器）
  Widget _localFailed(BuildContext c) {
    final cs = Theme.of(c).colorScheme;
    return Center(
        child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 28),
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              Icon(Icons.memory, size: 48, color: cs.primary),
              const SizedBox(height: 12),
              Text(tr('本机运行'),
                  style: const TextStyle(
                      fontSize: 16, fontWeight: FontWeight.w600)),
              const SizedBox(height: 8),
              Text(
                _dshErr.isEmpty ? tr('正在启动本机 AI') : _dshErr,
                textAlign: TextAlign.center,
                style: TextStyle(
                    fontSize: 12,
                    height: 1.6,
                    color: cs.onSurface.withValues(alpha: 0.6)),
              ),
              const SizedBox(height: 16),
              FilledButton.icon(
                icon: const Icon(Icons.refresh, size: 18),
                label: Text(tr('重试')),
                onPressed: () {
                  setState(() {
                    _dshStarting = true;
                    _dshErr = '';
                  });
                  unawaited(_startLocalDsh());
                },
              ),
              const SizedBox(height: 6),
              TextButton(
                  onPressed: () => setState(() => _useLight = true),
                  child: Text(tr('轻量对话'))),
            ])));
  }

  Widget _emptyHint(BuildContext c) {
    // 欢迎页问候(与网站一致): 「你好，我是 X」+ 该模型简介
    final s = session;
    final prov = s == null ? null : AiRegistry.byId(s.providerId);
    final hasModel = s != null && s.model.isNotEmpty;
    return Center(child: Padding(padding: const EdgeInsets.symmetric(horizontal: 28), child: Column(mainAxisSize: MainAxisSize.min, children: [
      const Icon(Icons.smart_toy_outlined, size: 56, color: Colors.grey),
      const SizedBox(height: 10),
      if (hasModel) ...[
        Text('你好，我是 ${s.model}', textAlign: TextAlign.center,
          style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600)),
        const SizedBox(height: 6),
        Text(modelIntro(s.providerId, s.model, prov?.name ?? ''), textAlign: TextAlign.center,
          style: const TextStyle(color: Colors.grey, fontSize: 12, height: 1.5)),
        const SizedBox(height: 10),
      ],
      Text('${AiRegistry.providers.length} 家厂商 · ${AiRegistry.providers.fold<int>(0, (a, b) => a + b.models.length)} 个模型',
        style: const TextStyle(color: Colors.grey, fontSize: 12)),
      const SizedBox(height: 4),
      const Text('左滑边缘或点菜单打开抽屉: 历史/模型/智能体/灵感', style: TextStyle(color: Colors.grey, fontSize: 11)),
      // ★ 5.1.2(i) 常驻披露：第三方 AI 数据流向必须"看得见"（首次同意弹层之外的兜底）
      const SizedBox(height: 14),
      const Text('AI 回复由第三方大模型服务生成 · 你输入的内容会发送给所选 AI 服务商处理',
          textAlign: TextAlign.center, style: TextStyle(color: Colors.grey, fontSize: 10.5)),
    ])));
  }

  // 思考链卡片(Kimi 同款: 思考已完成/思考中…, 可展开)
  Widget _thinkingCard(BuildContext c, String reasoning, bool done) {
    final dark = Theme.of(c).brightness == Brightness.dark;
    return Container(margin: const EdgeInsets.only(bottom: 4),
      decoration: BoxDecoration(color: dark ? const Color(0xFF1A1D26) : const Color(0xFFF6F5FA),
        borderRadius: BorderRadius.circular(12)),
      child: Theme(data: Theme.of(c).copyWith(dividerColor: Colors.transparent), child: ExpansionTile(
        dense: true, initiallyExpanded: !done,
        title: Row(children: [
          Icon(done ? Icons.check_circle_outline : Icons.psychology_outlined, size: 14, color: Colors.grey),
          const SizedBox(width: 6),
          Text(done ? '思考已完成' : '思考中…', style: const TextStyle(fontSize: 12, color: Colors.grey)),
        ]),
        children: [Padding(padding: const EdgeInsets.fromLTRB(14, 0, 14, 10),
          child: Text(reasoning, style: const TextStyle(fontSize: 12, color: Colors.grey, height: 1.5)))],
      )));
  }

  // 工具步骤卡片(Kimi 同款: 步骤列表 + 状态)
  Widget _stepsCard(BuildContext c, List<Map<String, String>> steps, bool done) {
    final dark = Theme.of(c).brightness == Brightness.dark;
    return Container(margin: const EdgeInsets.only(bottom: 4),
      decoration: BoxDecoration(color: dark ? const Color(0xFF1A1D26) : const Color(0xFFF6F5FA),
        borderRadius: BorderRadius.circular(12)),
      child: Theme(data: Theme.of(c).copyWith(dividerColor: Colors.transparent), child: ExpansionTile(
        dense: true, initiallyExpanded: !done,
        title: Row(children: [
          Icon(done ? Icons.playlist_add_check : Icons.handyman_outlined, size: 14, color: Colors.grey),
          const SizedBox(width: 6),
          Text(done ? '工具调用完成 (${steps.length})' : steps.last['text'] ?? '工具调用中…',
            style: const TextStyle(fontSize: 12, color: Colors.grey), overflow: TextOverflow.ellipsis),
        ]),
        children: [ for (final s in steps) Padding(padding: const EdgeInsets.fromLTRB(14, 0, 14, 8),
          child: Row(children: [
            // 步骤类型用矢量图标（D-H2）。此前这里是 Text(s['icon'])，靠 emoji 区分
            // 「联网搜索 / 调用工具」；换成 uiIcon 之后同一个字段既能吃历史 emoji
            // 数据，也能吃新的图标键。
            uiIcon(s['icon'] ?? '', size: 13, color: Colors.grey),
            const SizedBox(width: 8),
            Expanded(child: Text(s['text'] ?? '', style: const TextStyle(fontSize: 12, color: Colors.grey), overflow: TextOverflow.ellipsis)),
            Icon(s['status'] == 'done' ? Icons.check : s['status'] == 'error' ? Icons.error_outline : Icons.hourglass_top,
              size: 13, color: s['status'] == 'error' ? Colors.redAccent : Colors.grey),
          ])) ],
      )));
  }

  Widget _msgList(BuildContext c, AiSession s) {
    final list = s.messages.where((m) => m['role'] != 'system').toList();
    final liveActive = streaming.isNotEmpty || _reasoning.isNotEmpty || _steps.isNotEmpty;
    return Stack(children: [
      ListView.builder(controller: scroll, padding: const EdgeInsets.all(14),
        itemCount: list.length + (liveActive ? 1 : 0), itemBuilder: (_, i) {
          final live = i >= list.length;
          final m = live ? <String, dynamic>{'role': 'assistant', 'content': streaming} : list[i];
          final reasoning = live ? _reasoning : (m['reasoning'] ?? '');
          List<Map<String, String>> steps = live ? _steps : [];
          if (!live && m['steps'] != null) {
            try { steps = [ for (final e in jsonDecode(m['steps']!) as List) Map<String, String>.from(e) ]; } catch (_) {}
          }
          final me = m['role'] == 'user';
          final accent = Theme.of(c).colorScheme.primary;
          final dark = Theme.of(c).brightness == Brightness.dark;
          // ★2026-10-17 对齐 Kimi：用户是**小圆角浅灰气泡**（无头像），
          //   助手是**无气泡的正文文字**（左右只留页面 padding）——
          //   这正是"人家的空间利用那么好"的来源：头像和卡片边距全都不占地方了。
          // ★4.81.83：content 可能是数组（带图），展示与复制都先取纯文字
          final plain = AiAttach.textOf(m['content']);
          final bubble = GestureDetector(onLongPress: () => _msgActions(c, plain),
            child: Container(
              margin: EdgeInsets.only(
                  left: me ? 56 : 0, right: me ? 0 : 0, top: 3, bottom: 3),
              padding: me
                  ? const EdgeInsets.symmetric(horizontal: 14, vertical: 9)
                  : EdgeInsets.zero,
              constraints: me
                  ? BoxConstraints(maxWidth: MediaQuery.of(c).size.width * 0.76)
                  : const BoxConstraints(),
              decoration: me
                  ? BoxDecoration(
                      color: dark ? const Color(0xFF2A2D38) : const Color(0xFFF2F2F5),
                      borderRadius: BorderRadius.circular(18))
                  : null,
              child: me
                ? Column(crossAxisAlignment: CrossAxisAlignment.end, mainAxisSize: MainAxisSize.min, children: [
                    // 用户发的图片：缩略图直接显示在气泡里（点了能看大图），
                    // 否则用户完全不知道"刚才那张图到底发出去没有"。
                    if (m['imgs'] is List && (m['imgs'] as List).isNotEmpty)
                      Padding(padding: const EdgeInsets.only(bottom: 6),
                        child: Wrap(spacing: 4, runSpacing: 4, children: [
                          for (final e in (m['imgs'] as List))
                            GestureDetector(
                              onTap: () => _previewImage('${e is Map ? e['data'] : e}'),
                              child: ClipRRect(borderRadius: BorderRadius.circular(10),
                                child: Image.memory(_imgBytesOf(e), width: 92, height: 92,
                                  fit: BoxFit.cover, gaplessPlayback: true)),
                            ),
                        ])),
                    if (plain.isNotEmpty)
                      Text(plain,
                          style: TextStyle(
                              fontSize: 15,
                              height: 1.5,
                              color: dark ? const Color(0xFFE6E6EE) : const Color(0xE6000000))),
                  ])
                // 助手消息走真 Markdown 渲染(表格/代码块/标题/列表全量), 长按仍可复制原文
                // ★4.81.83「一卡一卡」修复之二：**流式中不走 Markdown**。
                //   flutter_markdown 每次 build 都从头解析整篇，66ms 一帧 × 越来越长的
                //   正文 = 越写越卡（长的回答后半段几乎是逐字顿）。流式期间先用纯文本，
                //   收尾那一刻再切成正式排版 —— 视觉上几乎无感，帧率差一个数量级。
                : (live && plain.isNotEmpty)
                    ? Text(plain, style: TextStyle(fontSize: 15.5, height: 1.7,
                        color: dark ? const Color(0xFFE6E6EE) : const Color(0xE6000000)))
                : MarkdownBody(data: plain, selectable: !live, styleSheet: _mdStyle(c),
                    // ★2026-10-17 对齐 Kimi：代码块带语言/复制/折叠/横滚，表格宽表横滚
                    builders: {
                      'pre': CodeBlockBuilder(accent: Theme.of(c).colorScheme.primary),
                      'table': TableBuilder(accent: Theme.of(c).colorScheme.primary),
                      // ★2026-10-17 LaTeX 公式（Kimi 同款）：$…$ 行内 / $…$ 块级
                      'latex': LatexElementBuilder(
                        textStyle: TextStyle(
                            fontSize: 15.5,
                            color: Theme.of(c).brightness == Brightness.dark
                                ? const Color(0xFFE6E6EE)
                                : const Color(0xE6000000)),
                      ),
                    },
                    // ★必须**追加**到 gitHubWeb 之后：ExtensionSet 是整体替换，
                    //   直接 new 一个空的会丢掉 GFM（表格/删除线/任务列表全废）。
                    extensionSet: md.ExtensionSet(
                      [...md.ExtensionSet.gitHubWeb.blockSyntaxes, LatexBlockSyntax()],
                      [...md.ExtensionSet.gitHubWeb.inlineSyntaxes, LatexInlineSyntax()],
                    ),
                    onTapLink: (t, h, _) { if (h != null) InAppOpen.url(c, h); })));
          final avatar = CircleAvatar(radius: 14,
            backgroundColor: me ? accent.withValues(alpha: 0.15) : const Color(0xFFEDE9FE),
            child: Icon(me ? Icons.person_outline : Icons.smart_toy_outlined, size: 15,
              color: me ? accent : const Color(0xFF7C6CFF)));
          // 有头像时才排头像；默认（Kimi 风格）单列、左右顶满
          final row = Row(
            mainAxisAlignment: me ? MainAxisAlignment.end : MainAxisAlignment.start,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: !_showAvatar
                ? [Expanded(child: bubble)]
                : (me
                    ? [Flexible(child: bubble), const SizedBox(width: 8), avatar]
                    : [avatar, const SizedBox(width: 8), Flexible(child: bubble)]));
          // 助手消息: 思考链 + 工具步骤卡片在气泡上方(Kimi 同款)
          if (!me && (reasoning.isNotEmpty || steps.isNotEmpty)) {
            return Padding(padding: const EdgeInsets.symmetric(vertical: 2), child: Row(
              crossAxisAlignment: CrossAxisAlignment.start, children: [
              if (_showAvatar) ...[avatar, const SizedBox(width: 8)],
              Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                if (reasoning.isNotEmpty) _thinkingCard(c, reasoning, !live || streaming.isNotEmpty || !sending),
                if (steps.isNotEmpty) _stepsCard(c, steps, !live || streaming.isNotEmpty || !sending),
                if (live && streaming.isEmpty) const Padding(padding: EdgeInsets.all(8),
                  child: SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2)))
                // ★2026-10-18 修灰屏：原来写 row.children[2]，但无头像时 row 只有 1 个 child
                //   → 取第 3 个越界 → 整块消息区渲染失败（release 下就是一片灰）。
                else bubble, // 气泡（直接引用，不再从 row.children 取）
              ])) ]));
          }
          return Padding(
              padding: EdgeInsets.symmetric(
                  vertical: 2, horizontal: _showAvatar ? 8 : 0),
              child: row);
        }),
      if (pinned) Positioned(right: 16, bottom: 12, child: FloatingActionButton.small(
        onPressed: () { setState(() => pinned = false); _jumpBottom(); },
        child: const Icon(Icons.arrow_downward, size: 18))),
    ]);
  }

  // Markdown 样式表(助手消息): 表格边框/代码块/引用条/标题层级, 深浅色自适应
  /// Markdown 样式（★2026-10-17 按 Kimi 官网的设计 token 对齐）
  ///
  /// 数据来源：kimi.com 的 CSS 变量（设计层逆向，非代码复制）——
  ///   H1 22 / H2 20 / H3 18 / 正文 16 / 代码块 14 / 行内代码 16（px）。
  /// 手机屏等比收一档（正文 15.5、标题 21/19/17），保证一行字数不挤。
  /// 代码块圆角 12（Kimi 的输入框 24、按钮 8，这里取中间偏大的 12 更贴观感）。
  Color _mdFg(BuildContext c) => Theme.of(c).brightness == Brightness.dark
      ? const Color(0xFFE6E6EE)
      : const Color(0xE6000000); // 0.9 黑，同 Kimi

  MarkdownStyleSheet _mdStyle(BuildContext c) {
    final dark = Theme.of(c).brightness == Brightness.dark;
    final base = (Theme.of(c).textTheme.bodyMedium ?? const TextStyle())
        .copyWith(letterSpacing: 0.1);
    final accent = Theme.of(c).colorScheme.primary;
    return MarkdownStyleSheet(
      // 正文：Kimi 16px / lh 1.5；手机取 15.5 / 1.7（中文行距松一点更耐读）
      p: base.copyWith(fontSize: 15.5, height: 1.7, color: _mdFg(c)),
      // 标题：Kimi 22/20/18 → 手机 21/19/17，字重 700（Kimi 的标题很实）
      h1: base.copyWith(
          fontSize: 21, height: 1.35, fontWeight: FontWeight.w700, color: _mdFg(c)),
      h2: base.copyWith(
          fontSize: 19, height: 1.4, fontWeight: FontWeight.w700, color: _mdFg(c)),
      h3: base.copyWith(
          fontSize: 17, height: 1.45, fontWeight: FontWeight.w600, color: _mdFg(c)),
      // 行内代码：Kimi 16px；这里 14（在 15.5 正文里略小更协调）
      code: base.copyWith(
          fontFamily: 'monospace',
          fontSize: 14,
          height: 1.45,
          backgroundColor:
              dark ? const Color(0xFF23262F) : const Color(0xFFF4F3F8),
          color: dark ? const Color(0xFFFFC9A3) : const Color(0xFFB4341C)),
      // 代码块：Kimi 14px / 圆角 12
      codeblockPadding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
      codeblockDecoration: BoxDecoration(
          color: dark ? const Color(0xFF12141C) : const Color(0xFFF7F6FA),
          borderRadius: BorderRadius.circular(12),
          border: Border.all(
              color: dark ? Colors.white10 : const Color(0xFFEBE8F2),
              width: 0.6)),
      // 表格：轻边框 + 足内边距（不画满格线，观感更干净）
      tableHead: base.copyWith(
          fontSize: 13.5, fontWeight: FontWeight.w700, color: _mdFg(c)),
      tableBody: base.copyWith(fontSize: 13.5, height: 1.5, color: _mdFg(c)),
      tableBorder: TableBorder.all(
          color: dark ? Colors.white24 : const Color(0xFFE4E0EE), width: 0.6),
      tableCellsPadding:
          const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
      tableColumnWidth: const IntrinsicColumnWidth(),
      // 引用：用**左竖线**而不是整块底色（更克制）
      blockquoteDecoration: BoxDecoration(
          color: dark
              ? Colors.white.withValues(alpha: 0.04)
              : const Color(0xFFF7F6FA),
          borderRadius: const BorderRadius.only(
              topRight: Radius.circular(6), bottomRight: Radius.circular(6)),
          border: Border(
              left: BorderSide(
                  color: accent.withValues(alpha: 0.55), width: 3))),
      blockquotePadding: const EdgeInsets.fromLTRB(12, 8, 10, 8),
      listBullet: base.copyWith(fontSize: 15, color: _mdFg(c)),
      listIndent: 22,
      horizontalRuleDecoration: BoxDecoration(
          border: Border(
              top: BorderSide(
                  color: dark ? Colors.white12 : const Color(0xFFE8E5F0)))),
      a: TextStyle(
          color: accent, decoration: TextDecoration.none, fontSize: 15.5),
    );
  }

  // 顶栏胶囊三态: 无模型→当前无模型; 有模型但没配该厂商密钥→未配置密钥; 正常→模型名
  Future<void> _refreshCapsule() async {
    final s = session;
    String v;
    if (s == null || s.model.isEmpty) { v = 'noModel'; }
    else if ((await AiRegistry.keyOf(s.providerId)).isEmpty) { v = 'noKey'; }
    else { v = 'ok'; }
    if (mounted && v != _capsule) setState(() => _capsule = v);
  }

  // ── 语音输入(Kimi 同款) ──
  //
  // ★ 2026-10-18 改：原来只走系统 `speech_to_text`。那不是"我们做的语音"，
  //   是借手机自带的识别 —— 没装语音包、或系统不开放时直接不可用，
  //   用户填的厂商 Key 一个都用不上（这才是"语音根本没做好"的真根因）。
  //   现在顺序是：**用户配好的厂商 ASR 优先**，系统识别只当兜底。
  Future<void> _enterVoice() async {
    final v = await AsrService.defaultVendor();
    if (v != null) {
      _asrV = v;
      if (mounted) setState(() => _voiceMode = true);
      return;
    }
    // 没有配任何厂商 → 退回系统识别
    if (!_sttTried) {
      _sttTried = true;
      try { _sttReady = await _stt.initialize(); } catch (_) { _sttReady = false; }
    }
    if (!_sttReady) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: const Text('还没有可用的语音识别。\n'
              '去「我的 → 语音识别」选一家填上 Key，就能用厂商的识别；'
              '本机也没有系统语音资料库。'),
          action: SnackBarAction(label: '去设置', onPressed: () {
            Navigator.push(context, MaterialPageRoute(builder: (_) => const AsrSettingsPage()));
          }),
        ));
      }
      return;
    }
    setState(() => _voiceMode = true);
  }

  Future<void> _startListen() async {
    if (_listening) return;

    // ① 厂商 ASR：录 wav 16k 单声道（m4a 会被小米这类厂商直接拒）
    final v = _asrV;
    if (v != null) {
      // ★先把 _listening 同步置位：`_arec.start()` 要 await 权限检查，
      //   而长按可能在这之前就结束了 —— 若等 await 完再置位，onLongPressEnd
      //   会看到 `_listening == false` 直接返回，录音就会一直跑到 120 秒上限。
      _stopRequested = false;
      if (mounted) setState(() => _listening = true);
      final ok = await _arec.start();
      if (!mounted) return;
      if (!ok) {
        setState(() { _listening = false; _voiceMode = false; });
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('没有麦克风权限，或录音器被占用。到系统设置里允许后再试。')));
        return;
      }
      // 启动期间用户已经松手 → 立刻收尾，别继续录
      if (_stopRequested) {
        _stopRequested = false;
        await _stopListen();
        return;
      }
      Haptic.light();
      _asrTimer?.cancel();
      _asrTimer = Timer(const Duration(seconds: AsrRec.maxSeconds), () {
        if (_listening) _stopListen();
      });
      return;
    }

    // ② 系统识别兜底
    if (!_sttReady) return;
    setState(() => _listening = true);
    try {
      await _stt.listen(
        onResult: (r) { input.text = r.recognizedWords; },
        localeId: 'zh_CN', pauseFor: const Duration(seconds: 4),
        listenOptions: SpeechListenOptions(partialResults: true, cancelOnError: true));
    } catch (_) {}
  }

  Future<void> _stopListen() async {
    if (!_listening) return;
    _asrTimer?.cancel();

    // ① 厂商 ASR：停录 → 上传 → 文字落进输入框
    final v = _asrV;
    if (v != null) {
      // 录音器还没真正开始（start 仍在 await 权限）→ 打个标记让它自己收尾
      if (!_arec.on) {
        _stopRequested = true;
        return;
      }
      final (path, secs) = await _arec.stop();
      if (!mounted) return;
      setState(() => _listening = false);
      if (path == null) {
        setState(() => _voiceMode = false);
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('没录到声音。靠近麦克风按住再说一次。')));
        return;
      }
      if (secs < 1) {
        setState(() => _voiceMode = false);
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('太短了，按住说完整一句话再松手。')));
        return;
      }
      setState(() => _asrBusy = true);
      final t0 = DateTime.now();
      try {
        final text = await AsrService.transcribe(
          v,
          AsrRequest(
            filePath: path,
            language: 'zh',
            host: await AsrService.selfHost(),
          ),
        );
        if (!mounted) return;
        // 已有文字就接在后面，别把用户打了一半的字冲掉
        final cur = input.text.trim();
        input.text = cur.isEmpty ? text : '$cur $text';
        input.selection = TextSelection.fromPosition(TextPosition(offset: input.text.length));
        final ms = DateTime.now().difference(t0).inMilliseconds;
        setState(() { _asrBusy = false; _voiceMode = false; });
        Haptic.success();
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text('已识别（${v.name} · ${(ms / 1000).toStringAsFixed(1)}s）'),
          duration: const Duration(seconds: 2)));
      } catch (e) {
        if (!mounted) return;
        setState(() { _asrBusy = false; _voiceMode = false; });
        _showAsrError(v, '$e');
      }
      return;
    }

    // ② 系统识别兜底
    try { await _stt.stop(); } catch (_) {}
    if (mounted) setState(() { _listening = false; _voiceMode = false; });
  }

  /// 识别失败要说清"是谁的问题、去哪改"，而不是甩一串 HTTP 码。
  void _showAsrError(AsrVendor v, String msg) {
    showDialog<void>(context: context, builder: (c) => AlertDialog(
      title: Text('「${v.name}」没能识别'),
      content: SingleChildScrollView(child: Text(msg, style: const TextStyle(fontSize: 13, height: 1.6))),
      actions: [
        TextButton(onPressed: () => Navigator.pop(c), child: Text(tr('知道了'))),
        FilledButton(onPressed: () async {
          Navigator.pop(c);
          await Navigator.push(context, MaterialPageRoute(builder: (_) => const AsrSettingsPage()));
          if (!mounted) return;
          _asrV = await AsrService.defaultVendor();
        }, child: const Text('去语音设置')),
      ]));
  }

  Widget _voiceBar(BuildContext c) {
    final primary = Theme.of(c).colorScheme.primary;
    final v = _asrV;
    final String hint;
    if (_asrBusy) {
      hint = '正在识别…';
    } else if (_listening) {
      hint = '正在录音… 松手结束';
    } else if (v != null) {
      hint = '按住 说话（${v.name}）';
    } else {
      hint = '按住 说话（系统识别）';
    }
    final active = _listening || _asrBusy;
    return GestureDetector(
      onLongPressStart: _asrBusy ? null : (_) => _startListen(),
      onLongPressEnd: _asrBusy ? null : (_) => _stopListen(),
      child: Container(height: 46, alignment: Alignment.center,
        decoration: BoxDecoration(
          color: active ? primary : Theme.of(c).cardTheme.color,
          borderRadius: BorderRadius.circular(22)),
        child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
          if (_asrBusy)
            const SizedBox(width: 14, height: 14,
              child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white))
          else
            Icon(_listening ? Icons.mic : Icons.mic_none, size: 18,
              color: active ? Colors.white : Colors.grey),
          const SizedBox(width: 6),
          Flexible(child: Text(hint, maxLines: 1, overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: 14, color: active ? Colors.white : Colors.grey))),
        ])));
  }

  // 长按消息: 复制 / 朗读 / 停止 / 语音设置
  //
  // ★ 副标题原来写死"系统离线语音资料库, 无需联网" —— 但 TtsManager 实际走的是
  //   用户在「语音朗读设置」里选定的引擎（可能是某个在线厂商）。写死会让人
  //   以为自己配的 Key 没生效，于是反复去改 Key。这里改成显示**真实**引擎。
  void _msgActions(BuildContext c, String text) {
    if (text.isEmpty) return;
    showModalBottomSheet(context: c, builder: (c2) => SafeArea(child: Column(mainAxisSize: MainAxisSize.min, children: [
      ListTile(leading: const Icon(Icons.copy_outlined), title: const Text('复制'),
        onTap: () { Clipboard.setData(ClipboardData(text: text)); Navigator.pop(c2);
          ScaffoldMessenger.of(c).showSnackBar(SnackBar(content: Text(tr('已复制')))); }),
      FutureBuilder<String>(future: TtsManager.engineLabel(), builder: (_, snap) => ListTile(
        leading: const Icon(Icons.record_voice_over_outlined), title: const Text('朗读这条'),
        subtitle: Text('当前资料库：${snap.data ?? '…'}', style: const TextStyle(fontSize: 11)),
        onTap: () { Navigator.pop(c2); TtsManager.speak(text); })),   // 走当前引擎，不再强制系统朗读
      ListTile(leading: const Icon(Icons.stop_circle_outlined, color: Colors.redAccent), title: const Text('停止朗读'),
        onTap: () { Navigator.pop(c2); TtsManager.stop(); }),
      ListTile(leading: const Icon(Icons.settings_outlined), title: const Text('语音朗读设置'),
        subtitle: const Text('换资料库 / 给厂商填 Key / 试听', style: TextStyle(fontSize: 11)),
        onTap: () async { Navigator.pop(c2);
          await Navigator.push(c, MaterialPageRoute(builder: (_) => const TtsSettingsPage())); }),
    ])));
  }

  /// 收到回复后自动朗读（开关在 TtsManager.autoRead）。
  ///
  /// ★ 默认**关**，只认用户手动打开。默认开的话每次问答都突然出声，
  ///   在开会/坐地铁时是灾难，而且用户不知道怎么关。
  Future<void> _maybeAutoRead() async {
    if (!await TtsManager.autoRead()) return;
    if (!mounted) return;
    final msgs = session?.messages ?? const [];
    if (msgs.isEmpty) return;
    final last = msgs.last;
    if ('${last['role']}' != 'assistant') return;
    final text = '${last['content'] ?? ''}'.trim();
    if (text.isEmpty) return;
    await TtsManager.speak(text);
  }

  /// 读当前引擎显示名（用户在语音设置里改了之后要能刷新）。
  Future<void> _loadTtsLabel() async {
    final s = await TtsManager.engineLabel();
    if (mounted) setState(() => _ttsLabel = s);
  }

  /// 读当前语音输入厂商名（没配过就写明"未配置"，别显示成"可用"）。
  Future<void> _loadAsrLabel() async {
    final v = await AsrService.defaultVendor();
    if (!mounted) return;
    setState(() => _asrLabel = v?.name ?? '未配置（点此选一家）');
  }

  Widget _inputBar(BuildContext c, bool dark) => SafeArea(child: Padding(
    padding: const EdgeInsets.fromLTRB(10, 4, 10, 8),
    child: Column(mainAxisSize: MainAxisSize.min, children: [
      // 待发送附件条：缩略图 + 大小 + 叉。没有它就是"发出去之后才想起发错图"。
      if (_attach.isNotEmpty)
        SizedBox(
          height: 62,
          child: ListView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.only(bottom: 4),
            children: [
              for (var i = 0; i < _attach.length; i++)
                Padding(
                  padding: const EdgeInsets.only(right: 6),
                  child: Stack(clipBehavior: Clip.none, children: [
                    Container(
                      width: 56, height: 56,
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(10),
                        color: Theme.of(c).cardTheme.color,
                      ),
                      clipBehavior: Clip.antiAlias,
                      child: _attach[i].isImage
                          ? Image.memory(_attach[i].bytes, fit: BoxFit.cover, gaplessPlayback: true)
                          : Center(
                              child: Icon(
                                  _attach[i].kind == AiAttachKind.video
                                      ? Icons.movie_outlined
                                      : Icons.description_outlined,
                                  size: 22)),
                    ),
                    Positioned(
                      right: -6, top: -6,
                      child: GestureDetector(
                        onTap: () => setState(() => _attach.removeAt(i)),
                        child: Container(
                          padding: const EdgeInsets.all(2),
                          decoration: const BoxDecoration(
                              color: Colors.black54, shape: BoxShape.circle),
                          child: const Icon(Icons.close, size: 12, color: Colors.white),
                        ),
                      ),
                    ),
                  ]),
                ),
              Padding(
                padding: const EdgeInsets.only(left: 4, top: 18),
                child: Text(
                  trf('{n} 个附件 · {s}',
                      {'n': '${_attach.length}', 's': _attach.fold<int>(0, (a, b) => a + b.size) > 1048576
                          ? '${(_attach.fold<int>(0, (a, b) => a + b.size) / 1048576).toStringAsFixed(1)} MB'
                          : '${(_attach.fold<int>(0, (a, b) => a + b.size) / 1024).toStringAsFixed(0)} KB'}),
                  style: TextStyle(fontSize: 10, color: Theme.of(c).hintColor),
                ),
              ),
            ],
          ),
        ),
      Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
      IconButton(icon: const Icon(Icons.add_circle_outline), tooltip: '更多功能', onPressed: () => _plusSheet(c)),
      Expanded(child: _voiceMode ? _voiceBar(c) : TextField(controller: input, minLines: 1, maxLines: 5,
        decoration: InputDecoration(hintText: '输入消息…', isDense: true, filled: true,
          fillColor: Theme.of(c).cardTheme.color,
          border: const OutlineInputBorder(borderRadius: BorderRadius.all(Radius.circular(22)), borderSide: BorderSide.none),
          contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10)),
        // 打字实时切换尾键(空→麦克风 / 有字→发送), Kimi 同款
        onChanged: (_) => setState(() {}),
        onSubmitted: (_) => _send())),
      // 尾键三态: 语音条模式→键盘图标; 有文字→发送; 空→麦克风
      if (_voiceMode)
        IconButton(icon: const Icon(Icons.keyboard_outlined), tooltip: '切换键盘输入',
          onPressed: () => setState(() => _voiceMode = false))
      else if (sending)
        const SizedBox(width: 40, height: 40, child: Padding(padding: EdgeInsets.all(8), child: CircularProgressIndicator(strokeWidth: 2)))
      else if (input.text.trim().isNotEmpty || _attach.isNotEmpty)
        IconButton.filled(onPressed: _send, icon: const Icon(Icons.send, size: 18))
      else
        IconButton(icon: const Icon(Icons.mic_none), tooltip: '语音输入(点按进入, 按住说话)', onPressed: _enterVoice),
      ]),
    ])));

  void _plusSheet(BuildContext c) {
    // 面板里要显示"用哪个模型跑"，所以先把当前厂商解析出来
    final prov = (session == null ? null : AiRegistry.byId(session!.providerId)) ??
        (AiRegistry.all.isEmpty ? null : AiRegistry.all.first);
    showModalBottomSheet(context: c, builder: (c2) => SafeArea(child: Padding(padding: const EdgeInsets.all(16),
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        // ★4.81.83：这排图标以前点了只弹「准备开放」—— 摆样子。现在都是真入口。
        Row(mainAxisAlignment: MainAxisAlignment.spaceEvenly, children: [
          for (final e in [
            ('拍照', Icons.photo_camera, 'camera'),
            ('相册', Icons.image_outlined, 'gallery'),
            ('文件', Icons.insert_drive_file_outlined, 'file'),
            ('视频', Icons.videocam_outlined, 'video'),
          ])
            Column(children: [
              IconButton.filledTonal(icon: Icon(e.$2), onPressed: () {
                Navigator.pop(c2);
                _pickAttach(e.$3);
              }),
              Text(e.$1, style: const TextStyle(fontSize: 11)),
            ]),
        ]),
        ListTile(
          dense: true,
          leading: const Icon(Icons.screenshot_monitor_outlined, size: 20),
          title: Text(tr('截一张屏给它看'), style: const TextStyle(fontSize: 14)),
          subtitle: Text(tr('把当前画面当图片发出去（排查界面问题最快）'),
              style: const TextStyle(fontSize: 11)),
          onTap: () async { Navigator.pop(c2); await _attachScreenshot(); },
        ),
        const Divider(height: 24),
        // 语音朗读：开关 + 设置入口。放这里是因为"朗读回复"属于对话行为的一部分，
        // 用户在会话页就该找到，不必去别处翻设置。
        StatefulBuilder(builder: (c3, setS) => SwitchListTile(dense: true,
          secondary: const Icon(Icons.record_voice_over_outlined),
          title: const Text('自动朗读回复', style: TextStyle(fontSize: 14)),
          subtitle: const Text('每条回答生成后自动念出来（默认关）', style: TextStyle(fontSize: 11)),
          value: _autoRead, onChanged: (v) async {
            setState(() => _autoRead = v); setS(() {});
            await TtsManager.setAutoRead(v);
            if (!v) await TtsManager.stop(); })),
        ListTile(dense: true, leading: const Icon(Icons.graphic_eq), title: const Text('语音朗读设置', style: TextStyle(fontSize: 14)),
          subtitle: Text('当前：$_ttsLabel', style: const TextStyle(fontSize: 11)),
          trailing: const Icon(Icons.chevron_right),
          onTap: () async { Navigator.pop(c2);
            await Navigator.push(c, MaterialPageRoute(builder: (_) => const TtsSettingsPage()));
            if (mounted) _loadTtsLabel(); }),
        // ★语音输入（识别）的入口。以前这一项在「我的」里，对话页拿不到 ——
        //   于是麦克风点了没反应时，用户根本不知道去哪儿配。
        ListTile(dense: true, leading: const Icon(Icons.mic_none), title: const Text('语音输入设置', style: TextStyle(fontSize: 14)),
          subtitle: Text('当前：$_asrLabel', style: const TextStyle(fontSize: 11)),
          trailing: const Icon(Icons.chevron_right),
          onTap: () async { Navigator.pop(c2);
            await Navigator.push(c, MaterialPageRoute(builder: (_) => const AsrSettingsPage()));
            if (!mounted) return;
            _loadAsrLabel();
            _asrV = await AsrService.defaultVendor(); }),
        StatefulBuilder(builder: (c3, setS) => SwitchListTile(dense: true,
          secondary: Icon(Icons.travel_explore, color: _webSearchOn ? Colors.blueAccent : null),
          title: const Text('联网搜索', style: TextStyle(fontSize: 14)),
          subtitle: const Text('先检索再把结果注入模型上下文', style: TextStyle(fontSize: 11)),
          value: _webSearchOn, onChanged: (v) async {
            setState(() => _webSearchOn = v); setS(() {});
            final p = await SharedPreferences.getInstance(); await p.setBool('ai_websearch_on', v); })),
        ListTile(dense: true, leading: const Icon(Icons.settings_ethernet), title: const Text('联网搜索服务配置', style: TextStyle(fontSize: 14)),
          subtitle: const Text('Tavily / Brave / SerpAPI / SearXNG', style: TextStyle(fontSize: 11)),
          trailing: const Icon(Icons.chevron_right), onTap: () { Navigator.pop(c2); _searchConfigSheet(c); }),
        StatefulBuilder(builder: (c3, setS) => SwitchListTile(dense: true,
          secondary: Icon(Icons.hub_outlined, color: _mcpOn ? Colors.blueAccent : null),
          title: const Text('工具调用(Harness)', style: TextStyle(fontSize: 14)),
          subtitle: Text('本机工具 ${LocalTools.all.length} 个 + MCP ${Mcp.servers.where((s) => s.enabled && s.status == 'connected').length} 个服务 · 多轮自动调用', style: const TextStyle(fontSize: 11)),
          value: _mcpOn, onChanged: (v) async {
            setState(() => _mcpOn = v); setS(() {});
            final p = await SharedPreferences.getInstance(); await p.setBool('ai_mcp_on', v); })),
        ListTile(dense: true, leading: const Icon(Icons.phone_android), title: const Text('本机工具清单', style: TextStyle(fontSize: 14)),
          subtitle: const Text('设备信息/剪贴板/朗读/文件/分享/打开链接…', style: TextStyle(fontSize: 11)),
          trailing: const Icon(Icons.chevron_right), onTap: () { Navigator.pop(c2); _localToolsSheet(c); }),
        // ★4.81.83 应用内自驱动：用当前会话的模型看截图、自己点。
        //   用户要求「融进 AI 模块，不要独立模块」，所以就是这里一行。
        if (session != null && prov != null)
          AgentInlineTile(provider: prov, model: session!.model),
        // ★本机 Agent（从「我的」挪过来）：模型调本机工具自动完成任务
        ListTile(dense: true, leading: const Icon(Icons.smart_toy_outlined), title: Text(tr('本机 Agent'), style: const TextStyle(fontSize: 14)),
          subtitle: Text(tr('模型调本机工具自动完成任务'), style: const TextStyle(fontSize: 11)),
          trailing: const Icon(Icons.chevron_right), onTap: () async { Navigator.pop(c2);
            await Navigator.push(c, MaterialPageRoute(builder: (_) => const LocalAgentPage())); }),
        // ★API 密钥库（从「我的」挪过来）：一处填写，AI/语音共用
        ListTile(dense: true, leading: const Icon(Icons.key_outlined), title: Text(tr('API 密钥库'), style: const TextStyle(fontSize: 14)),
          subtitle: Text(tr('一处填写 · 多模块共用'), style: const TextStyle(fontSize: 11)),
          trailing: const Icon(Icons.chevron_right), onTap: () async { Navigator.pop(c2);
            await Navigator.push(c, MaterialPageRoute(builder: (_) => const ApiKeysPage())); }),
        ListTile(dense: true, leading: const Icon(Icons.compress), title: const Text('上下文管理', style: TextStyle(fontSize: 14)),
          subtitle: Text(_ctxTurns == 0 ? '携带全部历史消息' : '只携带最近 $_ctxTurns 条消息', style: const TextStyle(fontSize: 11)),
          trailing: const Icon(Icons.chevron_right), onTap: () { Navigator.pop(c2); _ctxSheet(c); }),
        ListTile(dense: true, leading: const Icon(Icons.cable), title: const Text('MCP 服务管理', style: TextStyle(fontSize: 14)),
          trailing: const Icon(Icons.chevron_right), onTap: () { Navigator.pop(c2);
            Navigator.push(c, MaterialPageRoute(builder: (_) => const McpPage())); }),
        ListTile(dense: true, leading: const Icon(Icons.smart_toy_outlined), title: const Text('厂商与 Key 管理', style: TextStyle(fontSize: 14)),
          trailing: const Icon(Icons.chevron_right), onTap: () { Navigator.pop(c2);
            Navigator.push(c, MaterialPageRoute(builder: (_) => const AiProvidersPage())); }),
      ]))));
  }

  // 本机工具清单弹层
  void _localToolsSheet(BuildContext c) {
    showModalBottomSheet(context: c, builder: (c2) => SafeArea(child: SizedBox(height: 420, child: Column(children: [
      const Padding(padding: EdgeInsets.all(12), child: Text('本机工具(开启工具调用后 AI 自动使用)', style: TextStyle(fontWeight: FontWeight.bold))),
      Expanded(child: ListView(children: [ for (final t in LocalTools.all)
        ListTile(dense: true, leading: const Icon(Icons.build_circle_outlined, size: 20),
          title: Text(t.name, style: const TextStyle(fontSize: 13)),
          subtitle: Text(t.description, style: const TextStyle(fontSize: 11, color: Colors.grey))) ])),
    ]))));
  }

  // 上下文管理弹层
  void _ctxSheet(BuildContext c) {
    showModalBottomSheet(context: c, builder: (c2) => StatefulBuilder(builder: (c2, setD) => SafeArea(child: Padding(padding: const EdgeInsets.all(16),
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        const Text('上下文管理', style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
        const SizedBox(height: 4),
        const Text('限制每次请求携带的历史消息条数, 省 token、防超长; 系统提示词始终携带',
          style: TextStyle(fontSize: 11, color: Colors.grey)),
        const SizedBox(height: 8),
        for (final n in [0, 6, 10, 20, 40])
          RadioListTile<int>(dense: true, value: n, groupValue: _ctxTurns,
            title: Text(n == 0 ? '全部历史' : '最近 $n 条', style: const TextStyle(fontSize: 13)),
            onChanged: (v) async { setState(() => _ctxTurns = v!); setD(() {});
              final p = await SharedPreferences.getInstance(); await p.setInt('ai_ctx_turns', v!); }),
      ])))));
  }

  // 联网搜索服务配置(与网站 web-search.js 一致)
  void _searchConfigSheet(BuildContext c) async {
    final cfg = await WebSearch.config();
    var svc = cfg['service']!; final keyC = TextEditingController(text: cfg['key']); final urlC = TextEditingController(text: cfg['url']);
    if (!c.mounted) return;
    await showModalBottomSheet(context: c, isScrollControlled: true, builder: (c2) => StatefulBuilder(builder: (c2, setD) {
      final cur = WebSearch.serviceOf(svc);
      return Padding(padding: EdgeInsets.fromLTRB(16, 16, 16, MediaQuery.of(c2).viewInsets.bottom + 16), child: SafeArea(child: Column(mainAxisSize: MainAxisSize.min, children: [
        const Text('联网搜索服务', style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
        const SizedBox(height: 8),
        for (final s in WebSearch.services)
          RadioListTile<String>(dense: true, value: s.id, groupValue: svc, title: Text(s.name, style: const TextStyle(fontSize: 13)),
            subtitle: Text(s.desc, style: const TextStyle(fontSize: 10)), onChanged: (v) => setD(() => svc = v!)),
        if (cur != null && !cur.needUrl) TextField(controller: keyC, obscureText: true,
          decoration: InputDecoration(labelText: 'API Key', hintText: cur.keyHint, isDense: true, border: const OutlineInputBorder())),
        if (cur != null && cur.needUrl) ...[
          TextField(controller: urlC, decoration: const InputDecoration(labelText: '实例地址', hintText: 'https://searx.example.com', isDense: true, border: OutlineInputBorder())),
          const SizedBox(height: 8),
          TextField(controller: keyC, obscureText: true, decoration: const InputDecoration(labelText: 'API Key(可留空)', isDense: true, border: OutlineInputBorder())),
        ],
        const SizedBox(height: 12),
        FilledButton(onPressed: () async { await WebSearch.setConfig(svc, keyC.text, urlC.text);
          if (c2.mounted) Navigator.pop(c2);
          if (c.mounted) ScaffoldMessenger.of(c).showSnackBar(const SnackBar(content: Text('已保存联网搜索配置'))); },
          child: Text(tr('保存'))),
      ])));
    }));
  }



  // ── 抽屉(与网站一致: 头部 / AI模型入口 / Work·Chat / 四页签 / 底部搜索+新建) ──
  Widget _drawer(BuildContext c, bool dark) {
    final bg = dark ? const Color(0xFF181B22) : Colors.white;
    // 与网站一致: 头部 + 页签 + 内容滚动区 + 吸底栏(搜索历史对话 + 新对话)
    // 历史页签的搜索/新建固定在抽屉底部, 不再跟着列表一起滚走
    return Material(color: bg, elevation: 8, child: SafeArea(child: Column(children: [
      // 头部: 头像+名称+设置
      // ★2026-10-31：设置齿轮原来是「厂商与密钥」，用户要求这里进**AI 功能设置**
      //   （对话风格/上下文/工具/语音/记忆），厂商与密钥降为本页的「高级」组。
      ListTile(dense: true, leading: const CircleAvatar(radius: 16, child: Icon(Icons.smart_toy, size: 16)),
        title: const Text('ThirdHub AI', style: TextStyle(fontSize: 14, fontWeight: FontWeight.bold)),
        trailing: const Icon(Icons.settings_outlined, size: 18),
        onTap: () { _closeDrawer(); Navigator.push(c, MaterialPageRoute(builder: (_) => const AiSettingsPage())); }),
      // ★2026-10-31 去重：这行原来也叫「AI模型」、点了只是切到下面的「AI模型」页签（纯重复）。
      //   现在改成「AI 设置」，页签里的「AI模型」保留 —— 那才是模型列表。
      ListTile(dense: true, leading: const Icon(Icons.tune, size: 20), title: const Text('AI 设置', style: TextStyle(fontSize: 14)),
        subtitle: const Text('对话风格 · 上下文 · 工具 · 语音 · 记忆', style: TextStyle(fontSize: 11)),
        trailing: const Icon(Icons.chevron_right, size: 18),
        onTap: () { _closeDrawer(); Navigator.push(c, MaterialPageRoute(builder: (_) => const AiSettingsPage())); }),
      const SizedBox(height: 4),
      // 四页签(顶部, 固定不滚)
      Padding(padding: const EdgeInsets.symmetric(horizontal: 12), child: Row(children: [
        for (final t in [('history', '历史会话'), ('models', 'AI模型'), ('agents', '智能体'), ('inspire', '灵感'), ('rank', '排行榜')])
          Expanded(child: GestureDetector(onTap: () => setState(() => _drawerTab = t.$1),
            child: Container(padding: const EdgeInsets.symmetric(vertical: 7),
              decoration: BoxDecoration(border: Border(bottom: BorderSide(width: 2,
                color: _drawerTab == t.$1 ? Theme.of(c).colorScheme.primary : Colors.transparent))),
              child: Text(t.$2, textAlign: TextAlign.center,
                style: TextStyle(fontSize: 12, color: _drawerTab == t.$1 ? Theme.of(c).colorScheme.primary : Colors.grey))))),
      ])),
      if (_drawerTab == 'models') Padding(padding: const EdgeInsets.only(top: 6), child: SingleChildScrollView(scrollDirection: Axis.horizontal, child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
        for (final f in [('all', '全部'), ('chat', '聊天'), ('image', '图片'), ('video', '视频'), ('audio', '音频'), ('recog', '识别')])
          Padding(padding: const EdgeInsets.symmetric(horizontal: 3), child: ChoiceChip(
            label: Text(f.$2, style: const TextStyle(fontSize: 11)), selected: _drawerFilter == f.$1,
            onSelected: (_) => setState(() => _drawerFilter = f.$1), visualDensity: VisualDensity.compact)),
      ]))),
      const SizedBox(height: 4),
      // 内容滚动区
      Expanded(child: ListView(children: [
        _drawerTab == 'history' ? _historyList(c)
          : _drawerTab == 'models' ? _modelsList(c)
          : _drawerTab == 'agents' ? _agentsList(c)
          : _drawerTab == 'rank' ? _rankList(c) : _inspireList(c),
      ])),
      // 吸底栏(仅历史页签): 搜索历史对话 + 新对话 —— 与网站 ai-drawer-bottom 一致
      if (_drawerTab == 'history') Padding(padding: const EdgeInsets.all(10), child: Row(children: [
        Expanded(child: TextField(decoration: const InputDecoration(hintText: '搜索历史对话', isDense: true,
          prefixIcon: Icon(Icons.search, size: 18),
          border: OutlineInputBorder(borderRadius: BorderRadius.all(Radius.circular(20)), borderSide: BorderSide.none),
          filled: true), onChanged: (v) => setState(() => _historyQuery = v))),
        const SizedBox(width: 8),
        IconButton.filledTonal(icon: const Icon(Icons.add, size: 20), tooltip: '新对话', onPressed: () => _newChat()),
      ])),
    ])));
  }

  Widget _historyList(BuildContext c) {
    var list = AiStore.sessions;
    if (_historyQuery.isNotEmpty) list = list.where((s) => s.title.contains(_historyQuery)).toList();
    if (list.isEmpty) return const Padding(padding: EdgeInsets.all(32), child: Center(child: Text('暂无会话', style: TextStyle(color: Colors.grey, fontSize: 12))));
    return ListView(shrinkWrap: true, physics: const NeverScrollableScrollPhysics(), children: [ for (final s in list)
      Dismissible(key: Key(s.id), direction: DismissDirection.endToStart,
        background: Container(color: Colors.redAccent, alignment: Alignment.centerRight,
          padding: const EdgeInsets.only(right: 16), child: const Icon(Icons.delete_outline, color: Colors.white)),
        onDismissed: (_) { AiStore.remove(s.id); if (session?.id == s.id) _newChat(); setState(() {}); },
        child: ListTile(dense: true, selected: session?.id == s.id,
          title: Text(s.title, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 13)),
          subtitle: Text('${s.model} · ${s.messages.where((m) => m['role'] == 'user').length} 条', style: const TextStyle(fontSize: 10)),
          onTap: () { setState(() => session = s); _closeDrawer(); })) ]);
  }

  Widget _modelsList(BuildContext c) => ListView(shrinkWrap: true, physics: const NeverScrollableScrollPhysics(), children: [ for (final p in AiRegistry.all) () {
    var models = switch (_drawerFilter) {
      'chat' => p.models.where((m) => !_nonChatRe.hasMatch(m)).toList(),
      'image' => p.image, 'video' => p.video,
      'audio' => p.models.where((m) => _audioRe.hasMatch(m) && !_recogRe.hasMatch(m)).toList(),
      'recog' => p.models.where((m) => _recogRe.hasMatch(m)).toList(),
      _ => p.models };
    if (models.isEmpty) return const SizedBox();
    return ExpansionTile(dense: true, initiallyExpanded: AiRegistry.providers.length <= 3,
      leading: VendorIcon(p.id, size: 24),
      title: Text(p.name, style: const TextStyle(fontSize: 13)),
      subtitle: Text('${models.length} 个模型', style: const TextStyle(fontSize: 10)),
      children: [ for (final m in models)
        ListTile(dense: true, title: Text(m, style: const TextStyle(fontSize: 12)),
          subtitle: Text(modelIntro(p.id, m, p.name) + (_thinkRe.hasMatch(m) ? ' · 支持思考等级' : ''),
            maxLines: 2, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 10, color: Colors.grey, height: 1.35)),
          trailing: session?.providerId == p.id && session?.model == m ? const Icon(Icons.check, size: 16, color: Colors.blueAccent) : null,
          onLongPress: () async { await _toggleQuick(p.id, m); setState(() {});
            ScaffoldMessenger.of(c).showSnackBar(const SnackBar(content: Text('已更新常用模型(顶栏模型名下拉里可快速切换)'), duration: Duration(seconds: 1))); },
          onTap: () async { await AiRegistry.setLastModel(p.id, m);
            if (session != null) { session!.providerId = p.id; session!.model = m; }
            setState(() {}); AiStore.save(); _closeDrawer(); _refreshCapsule(); }),
        // 历史模型(默认折叠, 与网站一致)
        if (p.deprecated.isNotEmpty && _drawerFilter != 'image' && _drawerFilter != 'video' && _drawerFilter != 'audio' && _drawerFilter != 'recog')
          ExpansionTile(dense: true, tilePadding: const EdgeInsets.only(left: 30, right: 16),
            title: Text('历史模型 (${p.deprecated.length})', style: const TextStyle(fontSize: 11, color: Colors.grey)),
            children: [ for (final m in p.deprecated)
              ListTile(dense: true, title: Text(m, style: const TextStyle(fontSize: 11, color: Colors.grey)),
                trailing: session?.providerId == p.id && session?.model == m ? const Icon(Icons.check, size: 16, color: Colors.blueAccent) : null,
                onTap: () async { await AiRegistry.setLastModel(p.id, m);
                  if (session != null) { session!.providerId = p.id; session!.model = m; }
                  setState(() {}); AiStore.save(); _closeDrawer(); }) ]) ]);
  }() ]);

  Widget _agentsList(BuildContext c) => Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
    // 智能体 = 人格 + 工具授权 + 轮数上限(不再只是"换一段提示词")
    GridView.count(shrinkWrap: true, physics: const NeverScrollableScrollPhysics(), crossAxisCount: 2,
      padding: const EdgeInsets.all(10), childAspectRatio: 1.2, children: [
      for (final a in AiAgents.all)
        Card(
          color: session?.agentId == a.id ? Theme.of(c).colorScheme.primaryContainer : null,
          child: InkWell(borderRadius: BorderRadius.circular(12), onTap: () => _newChat(agentId: a.id, system: a.system),
          child: Padding(padding: const EdgeInsets.all(9), child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [
              uiIcon(a.icon, size: 15),
              const SizedBox(width: 5),
              Expanded(child: Text(a.name, maxLines: 1, overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.bold))),
            ]),
            const SizedBox(height: 4),
            Expanded(child: Text(a.desc, maxLines: 3, overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 10, color: Colors.grey))),
            Text('${a.grant} · ≤${a.maxRounds}轮', maxLines: 1, overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 9, color: Theme.of(c).colorScheme.primary)),
          ])))),
    ]),
    // 管理入口: 自定义智能体 / 全局指令人格 / 长期记忆 / 会话钉注 / 工具授权与审批
    ListTile(dense: true, contentPadding: const EdgeInsets.symmetric(horizontal: 14),
      leading: const Icon(Icons.tune, size: 20),
      title: const Text('智能体 · 指令 · 记忆', style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600)),
      subtitle: Text('人格与全局指令 / 长期记忆 / 工具授权审批'
        '${AiInstruct.active ? " · 已启用全局指令" : ""}${AiMemory.entries.isEmpty ? "" : " · ${AiMemory.entries.length} 条记忆"}',
        style: const TextStyle(fontSize: 10, color: Colors.grey)),
      trailing: const Icon(Icons.chevron_right, size: 18),
      onTap: () {
        final nav = Navigator.of(context);
        _closeDrawer();
        nav.push(MaterialPageRoute(builder: (_) => const AiAgentPage())).then((_) { if (mounted) setState(() {}); });
      }),
    // 技能(注入对话上下文, 单选, 再点取消)
    const Padding(padding: EdgeInsets.fromLTRB(14, 4, 14, 4),
      child: Text('技能(注入上下文)', style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: Colors.grey))),
    for (final sk in kAiSkills)
      ListTile(dense: true,
        leading: uiIcon(sk['icon'], size: 18),
        title: Text(sk['name']!, style: const TextStyle(fontSize: 13)),
        subtitle: Text(sk['desc']!, style: const TextStyle(fontSize: 10, color: Colors.grey)),
        trailing: _skillId == sk['id'] ? const Icon(Icons.check_circle, size: 18, color: Colors.blueAccent) : null,
        onTap: () async {
          setState(() => _skillId = _skillId == sk['id'] ? '' : sk['id']!);
          final p = await SharedPreferences.getInstance();
          await p.setString('ai_skill', _skillId);
          if (c.mounted) ScaffoldMessenger.of(c).showSnackBar(SnackBar(content: Text(
            _skillId.isEmpty ? '已取消技能' : '已启用技能「${sk['name']}」, 后续对话自动注入')));
        }),
    const SizedBox(height: 8),
  ]);

  // 排行榜(与网站 ai-rankings.js 一致: 分类榜 + 综合分)
  Widget _rankList(BuildContext c) {
    final rows = kRankings[_rankCat] ?? const <Map<String, dynamic>>[];
    return Column(mainAxisSize: MainAxisSize.min, children: [
      SizedBox(height: 34, child: ListView(scrollDirection: Axis.horizontal, padding: const EdgeInsets.symmetric(horizontal: 8), children: [
        for (final cat in kRankCategories)
          Padding(padding: const EdgeInsets.symmetric(horizontal: 2), child: ChoiceChip(
            label: Text(cat.$2, style: const TextStyle(fontSize: 10)), selected: _rankCat == cat.$1,
            onSelected: (_) => setState(() => _rankCat = cat.$1), visualDensity: VisualDensity.compact)),
      ])),
      const Padding(padding: EdgeInsets.symmetric(vertical: 4), child: Text('数据综合自公开榜单约值快照 · 随版本更新',
        style: TextStyle(fontSize: 10, color: Colors.grey))),
      ListView(shrinkWrap: true, physics: const NeverScrollableScrollPhysics(), children: [
        for (var i = 0; i < rows.length; i++) () {
          final r = rows[i];
          // 前三名用奖杯图标 + 金银铜色，其余显示名次数字。
          // 此前是 🥇🥈🥉 三个 emoji：在部分安卓 ROM 上会渲染成彩色方块，
          // 且与旁边的名次数字字号不一致、对不齐。
          return ListTile(dense: true,
            leading: SizedBox(width: 56, child: Row(children: [
              SizedBox(width: 26, child: i < 3
                ? Icon(Icons.emoji_events, size: 15, color: const [
                    Color(0xFFD4A017), Color(0xFF9AA4AE), Color(0xFFB06A34)][i])
                : Text('${i + 1}', style: const TextStyle(fontSize: 12, color: Colors.grey))),
              VendorIcon('${r['p']}', size: 22) ])),
            title: Text('${r['m']}', style: const TextStyle(fontSize: 13)),
            trailing: Container(padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
              decoration: BoxDecoration(color: Colors.blue.withValues(alpha: 0.12), borderRadius: BorderRadius.circular(10)),
              child: Text('${r['s']}', style: const TextStyle(fontSize: 12, color: Colors.blueAccent, fontWeight: FontWeight.bold))));
        }() ]),
    ]);
  }

  Widget _inspireList(BuildContext c) {
    final cats = <String>{ for (final i in kAiInspirations) i['cat'] ?? '' };
    return ListView(shrinkWrap: true, physics: const NeverScrollableScrollPhysics(), children: [ for (final cat in cats) ...[
      Padding(padding: const EdgeInsets.fromLTRB(14, 10, 14, 4), child: Text(cat, style: const TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: Colors.grey))),
      for (final i in kAiInspirations.where((e) => e['cat'] == cat))
        ListTile(dense: true, title: Text(i['title'] ?? '', style: const TextStyle(fontSize: 13)),
          subtitle: Text(i['prompt'] ?? '', maxLines: 2, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 10, color: Colors.grey)),
          onTap: () { input.text = i['prompt'] ?? ''; _closeDrawer();
            ScaffoldMessenger.of(c).showSnackBar(const SnackBar(content: Text('已填入输入框'))); }),
    ] ]);
  }
}
