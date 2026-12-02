// ThirdHub v4 轻量 i18n: 中文为key, 切换语言全树立即重建
// 用法: tr('搜索')
//
// ★ 第十五轮改动（在此之前这里是「假完成」）：
//   旧注释写「zh/en/ja 完整; fr/ru/es/ar 核心词(逐步补全)」，而实际是
//   **fr/ru/es/ar 每语言只有 8 个词**（只有模块名旁边那几句），缺词回落中文 ——
//   于是切到法语/俄语/西语/阿语，屏幕上除少数几个词以外**全是中文**。
//   现在改成：
//     ① 译文集中在 `i18n_extra.dart`（fr/ru/es/ar 各 186 条，与 en 的键集逐条对齐），
//        在这里合并进来 —— 不动下面那个大 literal，避免碰坏既有 5 种语言；
//     ② 查找链改成 **当前语言 → 英文 → 中文原文**。加「英文」这一跳之后，
//        以后新增中文 key 即使忘了补译文，最差也只是显示英文，
//        不会再出现"选了外语还是满屏中文"的割裂感。
//
//   ★★但 ② 当时**把中文打穿了**（2026-09-28 用户实测「选中文却全是英文」）：
//     字典里没有 'zh' 块（中文原文即 key），而兜底链从 `d?[zh]` 直接跳到 `dict['en']`
//     ⇒ locale=='zh' 时返回的**全是英文**。已在 `tr()` 里加「中文短路」修掉，
//     并把行为断言补进 `tool/i18n_selfcheck.dart`（原来只查字典形状，查不出这个）。
//
//   ★★违规词清理的边界（2026-10-10）：
//     字典里仍存在 '书源' / '图源' / '音源' / '影视源' **这些 key 是翻译查找表，
//     不是 UI 文案**（UI 已统一改用「资料库 / 来源 / 内容来源」）。
//     保留它们的唯一原因：旧版本/旧引擎回传的文本仍是这些词，删掉就翻不出来、
//     会回退成中文。**判断"前端有没有违规词"要扫 UI 字面量与 tr() 调用点，
//     不能只看本字典的 key，否则会得出错误结论。**
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

import 'i18n_extra.dart';
import 'i18n_ui_words.dart';

class I18n extends ChangeNotifier {
  static final I18n instance = I18n._();
  I18n._();
  String locale = 'zh';
  static const supported = ['zh', 'en', 'ja', 'fr', 'ru', 'es', 'ar'];
  static const names = {
    'zh': '中文',
    'en': 'English',
    'ja': '日本語',
    'fr': 'Français',
    'ru': 'Русский',
    'es': 'Español',
    'ar': 'العربية'
  };

  Future<void> setLocale(String l) async {
    locale = l;
    notifyListeners();
  }

  // system → 系统语言映射(默认中文;  unsupported→en)
  static String resolve(String l) {
    if (l != 'system') return l;
    try {
      final code =
          WidgetsBinding.instance.platformDispatcher.locale.languageCode;
      if (code == 'zh') return 'zh';
      return supported.contains(code) ? code : 'en';
    } catch (_) {
      return 'zh';
    }
  }

  static final Map<String, Map<String, String>> dict = _mergeExtra({
    'en': {
      '搜索': 'Search', '书架': 'Shelf', '小说': 'Novels', '漫画': 'Comics',
      '视频': 'Videos',
      '音乐': 'Music', '资源库': 'Library Hub', '我的': 'Me', '后端': 'Backend',
      '源': 'Sources', '导入': 'Import', '取消': 'Cancel', '保存': 'Save', '确定': 'OK',
      '完成': 'Done', '错误': 'Error', '全部': 'All',
      '总览': 'Overview', '上一章': 'Prev', '下一章': 'Next', '上一话': 'Prev', '下一话': 'Next',
      '上一集': 'Prev ep', '下一集': 'Next ep', '继续阅读': 'Continue reading',
      '已加入书架': 'Added to shelf', '已同步': 'Synced',
      '主题外观': 'Theme', '强调色': 'Accent color', '开屏动画': 'Splash animation',
      '深色': 'Dark', '浅色': 'Light', '跟随系统': 'System',
      '悬浮球默认位置': 'Orb default side', '左侧': 'Left', '右侧': 'Right',
      '连接器管理': 'Connectors', '贤者模式（内容保护）': 'Sage mode (content lock)',
      '清理缓存': 'Clear cache', '已清理': 'Cleared', '版本与更新': 'Version & updates',
      '云存储': 'Cloud storage', '会员等级': 'Membership', '云端同步': 'Cloud sync',
      '界面皮肤': 'Interface skin', '整套配色与质感，一键切换': 'Full palette and finish, one tap',
      '动效强度': 'Motion level', '关闭可提升低端机流畅度': 'Off improves low-end smoothness',
      '流畅': 'Smooth', '轻动效': 'Light', '关闭': 'Off',
      '阅读进度': 'Reading progress', '阅读设置': 'Reader', '字号': 'Font size',
      '阅读主题': 'Reader theme', '翻页模式': 'Page mode', '滚动': 'Scroll',
      '分页(开发中)': 'Paged (WIP)',
      '昵称': 'Nickname', '简介': 'Bio', '身份码': 'Identity code', '个人资料': 'Profile',
      '应用锁': 'App lock', '已锁定': 'Locked', '密码错误': 'Wrong PIN', '跳过': 'Skip',
      '下一页': 'Next', '开始连接': 'Get started', '连接资源库': 'Connect library hub',
      '资源库地址': 'Hub address', '密钥': 'Key', '连接中…': 'Connecting…',
      '设置PIN(4-6位)': 'Set PIN (4-6 digits)', '已开启': 'On', '已关闭': 'Off',
      '这个人很懒，什么都没写': 'This person is too lazy to write anything',
      '在线': 'online', '离线': 'offline', '待机': 'standby', '故障': 'error',
      '使用指南': 'User guide', '开源致谢': 'Open catalogue credits',
      '历史': 'History', '发现': 'Discover', '片库': 'Library', '歌单': 'Playlist',
      '直播': 'Live', '浏览器': 'Browser', '资料库直连': 'Direct library', '连接': 'Connect',
      '断开': 'Disconnect', '未连接资料库': 'No library connected',
      '去连接资料库': 'Connect library',
      '发现页需要先连接资料库': 'Connect a library to use Discover',
      '排行榜': 'Rankings', '联网搜索': 'Web search', '厂商与密钥': 'Providers & keys',
      '自动识别 Key': 'Auto-identify key', '中转站 Key': 'Relay key',
      '自定义厂商': 'Custom provider',
      '加载中': 'Loading', '暂无任务': 'No tasks', '暂无任务\n下载与同步任务会显示在这里': 'No tasks\nDownloads and syncs will appear here', '书目': 'Content sources',
      '影视源': 'Content sources', '图源': 'Content sources', '音源': 'Content sources',
      '搜索测试': 'Search test', '导出全部(JSON备份)': 'Export all (JSON backup)',
      '已添加下载': 'Download added', '选集': 'Episodes',
      '选照片同步': 'Sync photos',
      '存储服务': 'Storage services', '下载任务': 'Downloads', '网盘': 'Cloud disk',
      '资料库': 'Library', '导航': 'Navigation', '底部导航栏': 'Bottom navigation',
      '回收站': 'Recycle bin', '网络资料库(局域网设备)': 'Network libraries (LAN devices)',
      '内置资料库': 'Built-in libraries', '能力': 'Capabilities',
      'AI': 'AI',
      'Markdown': 'Markdown',
      '书签': 'Bookmarks',
      '二维码': 'QR Code',
      '代码片段': 'Snippets',
      '传感器': 'Sensors',
      '自动化任务': 'Automation',
      '学习中心': 'Study Hub',
      '音频中心': 'Audio Hub',
      '记录中心': 'Notes Hub',
      '备份迁移': 'Backup & Migration',
      '健康记录': 'Health',
      '共享清单': 'Shared Lists',
      '共享相册': 'Shared Album',
      '剪贴板': 'Clipboard',
      '壁纸': 'Wallpapers',
      '天气与快递': 'Weather & Express',
      '记忆卡': 'Flashcards',
      '家庭中心': 'Family Hub',
      '家庭影院': 'Home Cinema',
      '家庭日历': 'Family Calendar',
      '家庭音乐库': 'Home Music',
      '工具箱': 'Toolbox',
      '广播': 'Radio',
      '录音机': 'Recorder',
      '待办': 'To-do',
      '悬浮便签': 'Sticky Notes',
      '扫描仪': 'Scanner',
      '提醒中心': 'Reminders',
      '摄像头': 'Cameras',
      '播客': 'Podcasts',
      '文件': 'Files',
      '文件互传': 'File Share',
      '文本工具箱': 'Text Tools',
      '日历': 'Calendar',
      '日记': 'Diary',
      '智能家居': 'Smart Home',
      '有声书': 'Audiobooks',
      '游戏': 'Games',
      '白板': 'Whiteboard',
      '相册': 'Gallery',
      '短信备份': 'SMS Backup',
      '短剧': 'Short Drama',
      '社区': 'Community',
      '笔记': 'Notes',
      '翻译': 'Translate',
      '聊天': 'Chat',
      '局域网直连 · 端到端加密 · 后端补发': 'LAN direct · End-to-end encrypted · Backend relay',
      '菜谱': 'Recipes',
      '计算器': 'Calculator',
      '记账': 'Ledger',
      '论坛': 'Forum',
      '设备互联': 'Device Link',
      '课程表': 'Timetable',
      '资讯': 'News',
      '远程打印': 'Remote Print',
      '通讯录备份': 'Contacts Backup',
      '视频设置': 'Video Settings',
      '新会话': 'New Chat',
      // 4.40.0 进阶模块
      '进阶': 'Advanced', '阅读进阶': 'Reader Pro', '影音进阶': 'Casting & Media',
      '相册闭环': 'Gallery Suite',
      'AI 工作台': 'AI Workbench', '系统与生态': 'System & Ecosystem', '数据': 'Data',
      '换一批结果 · 批注 · 摘抄 · 追更': 'Sources · Annotations · Clips · Updates',
      '投屏 DLNA · 下载归一': 'DLNA cast · Unified downloads',
      '备份 · 秒传 · 加密柜 · 分享链': 'Backup · Instant upload · Vault · Share links',
      '工具 · 确认队列 · 定时 · 审计': 'Tools · Confirm queue · Cron · Audit',
      '模块 · 多后端 · 迁移 · 授权': 'Modules · Multi-backend · Migration · Grants',
      // 4.41.0 进阶模块补充(PiP / 照片地图 / 聊天)
      '投屏 DLNA · 下载归一 · 画中画': 'DLNA cast · Unified downloads · PiP',
      '备份 · 秒传 · 地图 · 加密柜 · 分享链': 'Backup · Instant upload · Map · Vault · Share links',
      '离线优先 · 多设备同步 · AI 摘要': 'Offline-first · Multi-device sync · AI summary',
      // ★2026-09-25 补：此前这些键连 en 都缺，任何语言都落回中文原文
      '主题': 'Theme',
      '预览: 卡片、按钮、进度条都会使用强调色': 'Preview: cards, buttons and progress bars all use the accent color',
      '固定保留': 'Always kept',
      '登录账号': 'Sign-in account',
      '· 前后端自动配对(局域网 / IPv6 / 内网穿透三路竞速)\n· 书架、阅读进度云端同步\n· 远程(外出)也能连家里的资源库': '· Front/back-end auto-pairing (LAN / IPv6 / tunnel — three paths, raced)\n· Shelf and reading progress synced to cloud\n· Reach your home library when away',
      '游客模式': 'Guest mode',
      '不登录也能用: 本地播放 + 局域网内手动连接/自动发现资源库。\n云端同步与远程连接需登录后解锁。': 'Usable without signing in: local playback + manual connect / auto-discovery on the LAN.\nCloud sync and remote access unlock after signing in.',
      '以游客身份进入': 'Continue as guest',
      '上一步': 'Back',
      '确认资源库指纹': 'Confirm library fingerprint',
      '信任': 'Trust',
      '外观': 'Appearance',
      '云端': 'Cloud',
      '系统': 'System',
      '个性化': 'Personalization',
      '低端机模式': 'Low-end mode',
      '压缩过渡动画、加大列表分帧步长、降低图片缓存；功能一个不少': 'Compress transitions, widen list frame steps, shrink image cache — no feature is lost',
      '关于': 'About',
    },
    'ja': {
      '搜索': '検索', '书架': '本棚', '小说': '小説', '漫画': '漫画', '视频': '動画',
      '音乐': '音楽', '资源库': 'ライブラリ', '我的': 'マイ', '后端': 'バックエンド',
      '源': 'ソース', '导入': 'インポート', '取消': 'キャンセル', '保存': '保存', '确定': 'OK',
      '完成': '完了', '错误': 'エラー', '全部': 'すべて',
      '总览': '概要', '上一章': '前へ', '下一章': '次へ', '上一话': '前へ', '下一话': '次へ',
      '继续阅读': '続きを読む', '已加入书架': '本棚に追加',
      '主题外观': 'テーマ', '深色': 'ダーク', '浅色': 'ライト', '跟随系统': 'システム',
      '字号': '文字サイズ', '阅读主题': '阅读テーマ', '翻页模式': 'ページめくり', '滚动': 'スクロール',
      '昵称': 'ニックネーム', '简介': '自己紹介', '应用锁': 'アプリロック',
      '在线': 'オンライン', '离线': 'オフライン', '底部导航栏': '下部ナビ', '书目': 'コンテンツソース',
      '图源': 'コンテンツソース',
      '书签': 'ブックマーク',
      '二维码': 'QRコード',
      '自动化任务': '自動化タスク',
      '学习中心': '学習ハブ',
      '音频中心': 'オーディオ',
      '记录中心': 'ノート',
      '备份迁移': 'バックアップ',
      '健康记录': '健康記録',
      '共享清单': '共有リスト',
      '共享相册': '共有アルバム',
      '剪贴板': 'クリップボード',
      '壁纸': '壁紙',
      '天气与快递': '天気・宅配',
      '记忆卡': '暗記カード',
      '家庭中心': 'ファミリー',
      '家庭影院': 'ホームシネマ',
      '家庭日历': '家族カレンダー',
      '家庭音乐库': 'ホーム音楽',
      '工具箱': 'ツール箱',
      '广播': 'ラジオ',
      '录音机': 'レコーダー',
      '待办': 'ToDo',
      '悬浮便签': '付箋',
      '扫描仪': 'スキャナー',
      '提醒中心': 'リマインダー',
      '摄像头': 'カメラ',
      '播客': 'ポッドキャスト',
      '文件': 'ファイル',
      '文件互传': 'ファイル共有',
      '文本工具箱': 'テキスト工具',
      '日历': 'カレンダー',
      '日记': '日記',
      '智能家居': 'スマートホーム',
      '有声书': 'オーディオブック',
      '游戏': 'ゲーム',
      '白板': 'ホワイトボード',
      '短信备份': 'SMSバックアップ',
      '短剧': '短編ドラマ',
      '社区': 'コミュニティ',
      '笔记': 'ノート',
      '翻译': '翻訳',
      '聊天': 'チャット',
      '局域网直连 · 端到端加密 · 后端补发': 'LAN 直結 · エンドツーエンド暗号化 · バックエンド補填',
      '菜谱': 'レシピ',
      '计算器': '電卓',
      '记账': '家計簿',
      '论坛': 'フォーラム',
      '设备互联': 'デバイス連携',
      '课程表': '時間割',
      '资讯': 'ニュース',
      '远程打印': 'リモート印刷',
      '通讯录备份': '連絡先バックアップ',
      '新会话': '新規チャット',
      // 4.40.0 进阶模块
      '进阶': '詳細設定', '阅读进阶': 'リーダー拡張', '影音进阶': 'キャスト・メディア', '相册闭环': 'アルバム統合',
      'AI 工作台': 'AIワークベンチ', '系统与生态': 'システム・エコ', '数据': 'データ',
      '换一批结果 · 批注 · 摘抄 · 追更': '結果更新 · 注釈 · 抜粋 · 追更',
      '投屏 DLNA · 下载归一': 'DLNAキャスト · ダウンロード統合',
      '备份 · 秒传 · 加密柜 · 分享链': 'バックアップ · 即時転送 · 金庫 · 共有リンク',
      '工具 · 确认队列 · 定时 · 审计': 'ツール · 確認キュー · 定期 · 監査',
      '模块 · 多后端 · 迁移 · 授权': 'モジュール · マルチバックエンド · 移行 · 認可',
      // 4.41.0 进阶模块补充(PiP / 照片地图 / 聊天)
      '投屏 DLNA · 下载归一 · 画中画': 'DLNAキャスト · DL統合 · ピクチャインピクチャ',
      '备份 · 秒传 · 地图 · 加密柜 · 分享链': 'バックアップ · 即時転送 · 地図 · 金庫 · 共有リンク',
      '离线优先 · 多设备同步 · AI 摘要': 'オフライン優先 · マルチデバイス同期 · AI要約',
      // ★2026-09-25 补：此前这些键连 en 都缺，任何语言都落回中文原文
      '主题': 'テーマ',
      '预览: 卡片、按钮、进度条都会使用强调色': 'プレビュー: カード・ボタン・進捗バーはすべてアクセントカラーを使用',
      '固定保留': '常に保持',
      '登录账号': 'ログインアカウント',
      '· 前后端自动配对(局域网 / IPv6 / 内网穿透三路竞速)\n· 书架、阅读进度云端同步\n· 远程(外出)也能连家里的资源库': '・フロント/バックエンドの自動ペアリング(LAN / IPv6 / トンネルの3経路競争)\n・本棚と読書進捗をクラウド同期\n・外出先からも自宅のライブラリに接続',
      '游客模式': 'ゲストモード',
      '不登录也能用: 本地播放 + 局域网内手动连接/自动发现资源库。\n云端同步与远程连接需登录后解锁。': 'ログインなしで利用可: ローカル再生 + LAN内の手動接続/自動検出。\nクラウド同期とリモート接続はログイン後に解放。',
      '以游客身份进入': 'ゲストとして続行',
      '上一步': '戻る',
      '确认资源库指纹': 'ライブラリの指紋を確認',
      '信任': '信頼する',
      '外观': '外観',
      '云端': 'クラウド',
      '系统': 'システム',
      '个性化': 'パーソナライズ',
      '低端机模式': '低スペック端末モード',
      '压缩过渡动画、加大列表分帧步长、降低图片缓存；功能一个不少': 'トランジションを圧縮し、リストの分割ステップを拡大、画像キャッシュを削減。機能はそのまま',
      '关于': 'このアプリについて',
      '强调色': 'アクセントカラー',
      '跳过': 'スキップ',
      '密码错误': '暗証番号が違います',
      '资源库地址': 'ライブラリのアドレス',
      '连接资源库': 'ライブラリに接続',
      '已关闭': 'オフ',
      '已开启': 'オン',
      '设置PIN(4-6位)': 'PINを設定(4〜6桁)',
      '网盘': 'クラウドディスク',
      '待机': '待機中',
      '故障': 'エラー',
      '网络资料库(局域网设备)': 'ネットワークライブラリ(LAN機器)',
      '已添加下载': 'ダウンロードを追加しました',
      '存储服务': 'ストレージサービス',
      '暂无任务': 'タスクなし', '暂无任务\n下载与同步任务会显示在这里': 'タスクなし\nダウンロードと同期がここに表示されます',
      '选照片同步': '写真を選んで同期',
      '上一集': '前のエピソード',
      '下一集': '次のエピソード',
      '开屏动画': '起動アニメーション',
      '导航': 'ナビゲーション',
      '悬浮球默认位置': 'フローティングボールの既定位置',
      '左侧': '左',
      '右侧': '右',
      '贤者模式（内容保护）': 'セージモード(コンテンツ保護)',
      '清理缓存': 'キャッシュを削除',
      '版本与更新': 'バージョンと更新',
      '云存储': 'クラウドストレージ',
      '会员等级': '会員ランク',
      '界面皮肤': 'スキン', '整套配色与质感，一键切换': '配色と質感を一括切替',
      '动效强度': 'モーション強度', '关闭可提升低端机流畅度': 'オフで低スペック端末が滑らかに',
      '流畅': 'なめらか', '轻动效': '軽め', '关闭': 'オフ',
      '开源致谢': 'オープンソース謝辞',
    },
    // fr/ru/es/ar: 核心词逐步补全(缺失回落中文)
    'fr': {
      '搜索': 'Rechercher',
      '书架': 'Bibliothèque',
      '漫画': 'BD',
      '视频': 'Vidéos',
      '音乐': 'Musique',
      '我的': 'Moi',
      '取消': 'Annuler',
      '保存': 'Sauver'
    },
    'ru': {
      '搜索': 'Поиск',
      '书架': 'Полка',
      '漫画': 'Комиксы',
      '视频': 'Видео',
      '音乐': 'Музыка',
      '我的': 'Я',
      '取消': 'Отмена',
      '保存': 'Сохранить'
    },
    'es': {
      '搜索': 'Buscar',
      '书架': 'Estantería',
      '漫画': 'Cómics',
      '视频': 'Vídeos',
      '音乐': 'Música',
      '我的': 'Yo',
      '取消': 'Cancelar',
      '保存': 'Guardar'
    },
    'ar': {
      '搜索': 'بحث',
      '书架': 'الرف',
      '漫画': 'مانغا',
      '视频': 'فيديو',
      '音乐': 'موسيقى',
      '我的': 'أنا',
      '取消': 'إلغاء',
      '保存': 'حفظ'
    },
  });

  /// 把 `i18n_extra.dart` 的补充译文合并进基础字典（补充的覆盖基础的）。
  ///
  /// 单独抽这一步而不是把译文直接写进上面那个 literal，理由：上面那个 literal 是
  /// 5 种语言混在一起的大块数据，直接改容易碰坏已有译文；这里只做一次浅合并，
  /// `dict` 的类型与所有既有用法完全不变。
  static Map<String, Map<String, String>> _mergeExtra(
      Map<String, Map<String, String>> base) {
    final out = <String, Map<String, String>>{
      for (final e in base.entries) e.key: Map<String, String>.from(e.value),
    };
    i18nExtra.forEach((lang, words) {
      out[lang] = <String, String>{...?out[lang], ...words};
    });
    // ★2026-10-31：把「硬编码文案包上 tr() 后新出现的 key」并进来。
    //   这一批原本连英文都没有 —— 只包 tr() 不补译文，英文用户照样看到中文。
    //   单独放一个文件（i18n_ui_words.dart），不碰上面的大 literal。
    i18nUiWords.forEach((lang, words) {
      out[lang] = <String, String>{...?out[lang], ...words};
    });
    // ★2026-11-01 第二批：main.dart 外壳的硬编码文案（见 i18n_ui_words.dart）。
    i18nUiWords2.forEach((lang, words) {
      out[lang] = <String, String>{...?out[lang], ...words};
    });
    // ★2026-11-02 第三批：「云存储」页的存储明细（清单第 2 项）。
    i18nUiWords3.forEach((lang, words) {
      out[lang] = <String, String>{...?out[lang], ...words};
    });
    // ★2026-11-03 第四批：社区云端化（清单第 3 项）。
    i18nUiWords4.forEach((lang, words) {
      out[lang] = <String, String>{...?out[lang], ...words};
    });
    // 第四批补遗：同步提示 / 入口副标题（清掉 hardcoded 闸门记的两条新增）
    i18nUiWords5.forEach((lang, words) {
      out[lang] = <String, String>{...?out[lang], ...words};
    });
    // ★2026-11-05 第五批：酒馆模块（4.81.19 新增）整体本地化。
    //   该模块上线时 39 条文案全是硬编码中文，棘轮闸门当时是红的 —— 已全部补齐。
    i18nUiWords6.forEach((lang, words) {
      out[lang] = <String, String>{...?out[lang], ...words};
    });
    // ★2026-11-05 第六批：酒馆「消息操作」（4.81.25）—— 长按菜单 + 编辑/删除确认框。
    i18nUiWords7.forEach((lang, words) {
      out[lang] = <String, String>{...?out[lang], ...words};
    });
    // ★2026-11-05 第七批：酒馆「.charx 导入」（4.81.26）。
    i18nUiWords8.forEach((lang, words) {
      out[lang] = <String, String>{...?out[lang], ...words};
    });
    // ★2026-11-06 第九批：推荐服务（4.81.27 新增）整体本地化。
    i18nUiWords9.forEach((lang, words) {
      out[lang] = <String, String>{...?out[lang], ...words};
    });
    // ★2026-11-06 第十批：应用商店视图（4.81.29）—— 分区标题与「获取」按钮。
    i18nUiWords10.forEach((lang, words) {
      out[lang] = <String, String>{...?out[lang], ...words};
    });

    // ★2026-11-06 第十一批：「DSH 遥控」配置页（4.81.30，清单第 6 项）。
    //   入口在「我的 → DSH 遥控」；失败原因的中文原文由 DshErr.text() 提供，
    //   UI 侧 tr() 查这张表 —— 改 key 必须同步 lib/core/dsh_remote.dart。
    i18nUiWords11.forEach((lang, words) {
      out[lang] = <String, String>{...?out[lang], ...words};
    });

    // ★2026-11-06 第十二批：角色卡导出「.charx 压缩包」（4.81.31）。
    i18nUiWords12.forEach((lang, words) {
      out[lang] = <String, String>{...?out[lang], ...words};
    });

    // ★2026-11-07 第十三批：「多资料库并行」开关（4.81.41，任务 #193）。
    i18nUiWords13.forEach((lang, words) {
      out[lang] = <String, String>{...?out[lang], ...words};
    });

    // ★2026-11-07 第十四批：补「资源包」「我的后端」两页的欠账（4.81.41）。
    //   这两页 4.81.35~40 加进来时文案写死中文，main 上的棘轮闸门因此一直红。
    i18nUiWords14.forEach((lang, words) {
      out[lang] = <String, String>{...?out[lang], ...words};
    });

    // ★2026-11-07 第十五批：「厂商公开数据源」清单页（4.81.43，全盘升级 #208）。
    i18nUiWords15.forEach((lang, words) {
      out[lang] = <String, String>{...?out[lang], ...words};
    });
    i18nUiWords16.forEach((lang, words) {
      out[lang] = <String, String>{...?out[lang], ...words};
    });
    i18nUiWords17.forEach((lang, words) {
      out[lang] = <String, String>{...?out[lang], ...words};
    });
    // ★2026-11-08 第十八批：AI 抽屉入口文案（4.81.51）。
    i18nUiWords18.forEach((lang, words) {
      out[lang] = <String, String>{...?out[lang], ...words};
    });
    // ★2026-11-08 第十九批：漫画双页阅读开关（4.81.54）。
    i18nUiWords19.forEach((lang, words) {
      out[lang] = <String, String>{...?out[lang], ...words};
    });
    // ★2026-11-14 第二十批：B 站独立模块（4.81.67）。
    i18nUiWords20.forEach((lang, words) {
      out[lang] = <String, String>{...?out[lang], ...words};
    });
    // ★2026-11-19 第二十一批：B 站沉浸刷视频 + 下载位置选择（4.81.68）。
    i18nUiWords21.forEach((lang, words) {
      out[lang] = <String, String>{...?out[lang], ...words};
    });
    // ★2026-11-20 第二十二批：B 站样式首页 + 视频详情/评论区（4.81.70）。
    i18nUiWords22.forEach((lang, words) {
      out[lang] = <String, String>{...?out[lang], ...words};
    });
    // ★2026-11-20 第二十三批：弹幕相关（4.81.71）。
    i18nUiWords23.forEach((lang, words) {
      out[lang] = <String, String>{...?out[lang], ...words};
    });
    // ★2026-11-20 第二十四批：更新公告页（4.81.72）。
    i18nUiWords24.forEach((lang, words) {
      out[lang] = <String, String>{...?out[lang], ...words};
    });
    // ★2026-11-26 第二十五批：全网搜五板块聚合（4.81.109）。
    i18nUiWords25.forEach((lang, words) {
      out[lang] = <String, String>{...?out[lang], ...words};
    });
    // ★2026-11-27 第二十六批：「我的」页重排 + 账号与安全页 + 头像弹层（4.81.115）。
    i18nUiWords26.forEach((lang, words) {
      out[lang] = <String, String>{...?out[lang], ...words};
    });
    // ★2026-11-27 第二十七批：AI 页「完全体」一键启用本机（4.81.117）。
    i18nUiWords27.forEach((lang, words) {
      out[lang] = <String, String>{...?out[lang], ...words};
    });
    // ★2026-11-27 第二十八批：并行资料库（4.81.118）。
    i18nUiWords28.forEach((lang, words) {
      out[lang] = <String, String>{...?out[lang], ...words};
    });
    // ★2026-11-27 第二十九批：短剧列表空态与到底提示（4.81.119）。
    i18nUiWords29.forEach((lang, words) {
      out[lang] = <String, String>{...?out[lang], ...words};
    });
    // ★2026-11-28 第三十批：红果匿名受限提示（4.81.120）。
    i18nUiWords30.forEach((lang, words) {
      out[lang] = <String, String>{...?out[lang], ...words};
    });
    // ★2026-11-28 第三十一批：相册模块重做（4.81.121）。
    i18nUiWords31.forEach((lang, words) {
      out[lang] = <String, String>{...?out[lang], ...words};
    });
    // ★2026-11-28 第三十二批：B站长按预取（4.81.121）。
    i18nUiWords32.forEach((lang, words) {
      out[lang] = <String, String>{...?out[lang], ...words};
    });
    // ★2026-11-28 第三十三批：发现页重做（4.81.122）。
    i18nUiWords33.forEach((lang, words) {
      out[lang] = <String, String>{...?out[lang], ...words};
    });
    // ★2026-12-02 第三十四批：分页列表到底提示（4.81.124）。
    i18nUiWords34.forEach((lang, words) {
      out[lang] = <String, String>{...?out[lang], ...words};
    });
    return out;
  }

  /// 带占位符的翻译：key 与译文都用 `{name}` 占位，按 vars 逐项替换。
  ///
  /// 为什么需要它：`tr()` 只做查表。像 `'第${i + 1}集'` 这种**在调用前就已经
  /// 拼好**的字符串，字典里永远查不到（`第7集` ≠ `第{n}集`），只能整句回落中文。
  /// 所以这类文案改成 `trf('第{n}集', {'n': '${i + 1}'})`：
  /// 先用**模板**查表拿到译文，再做替换 —— 语序也能跟着语言走
  /// （英文 `Ep 7`、日文 `第7話`，直接拼串是做不到的）。
  ///
  /// ★注意变量占位写 `{$k}`（花括号在外）**不是** `$k`：后者会被 Dart 当字符串
  ///   插值求值，查表前就拼死了，等于没做国际化。
  static String trf(String zh, Map<String, Object?> vars) {
    var s = tr(zh);
    vars.forEach((k, v) {
      s = s.replaceAll('{$k}', "${v ?? ''}");
    });
    return s;
  }

  /// 查找链：**当前语言 → 英文 → 中文原文**。
  ///
  /// 中间那跳「英文」是第十五轮加的：此前缺词直接落回中文，而 fr/ru/es/ar
  /// 只有 8 个词，切过去就是满屏中文（用户体感：选了外语根本没生效）。
  /// 加上英文兜底后，最差是英文，不会再有"半屏中文"的割裂感。
  ///
  /// ★★2026-09-28 用户实测反馈「选了中文，界面全是英文」——**这里是错的**：
  ///   `dict` 里**根本没有 'zh' 这一项**（下方 literal 只有 en/ja/fr/ru/es/ar，
  ///   中文原文本身就是 key）。于是 locale=='zh' 时：
  ///     `dict['zh']` → null  →  `d?[zh]` 为 null  →  顺着兜底链掉到 `dict['en']`
  ///   ⇒ **中文用户拿到的是英文译文**。第十五轮加「英文」这一跳时把 zh 打穿了：
  ///   改动前是 `d?[zh] ?? zh`，zh 会落到 `zh`（即原文，正确）；加了中间那跳之后
  ///   变成 `d?[zh] ?? dict['en']?[zh] ?? zh`，中文被英文截胡。
  ///
  ///   修法：**把「中文」当作一条显式的短路**，而不是依赖字典里存在 'zh' ——
  ///   中文是原文语言，`tr(k)` 的正确答案**恒等于 k 本身**，不需要查任何表。
  ///   这样也顺带消除了「字典里要不要放一个 zh 块」这个歧义（不放，靠短路）。
  static String tr(String zh) {
    if (instance.locale == 'zh') return zh; // ← 原文语言：直接返回 key 自身
    final d = dict[instance.locale];
    return d?[zh] ?? dict['en']?[zh] ?? zh;
  }
}

String tr(String s) => I18n.tr(s);

/// 顶层 `trf` 快捷入口 —— 与 `tr` 保持同一套用法（页面里一律写 `trf(...)`）。
///
/// ★必须有这一层：`trf` 先写成 `I18n` 的静态方法，而页面里全都裸写 `trf(...)`。
///   少了这个 wrapper，`main.dart` 里会出现 `Undefined function 'trf'`。
String trf(String zh, Map<String, Object?> vars) => I18n.trf(zh, vars);

/// 分段控件（`SegmentedButton`）专用标签：**强制单行 + 超出省略**。
///
/// 为什么单独来一个：`Text(tr('书架'))` 在法语下是 `Bibliothèque`（12 字符）。
/// 四个分段并排放在 360dp 宽的手机上，每段可用宽度只有 ~78dp，而 Flutter 的
/// `Text` **默认允许换行** —— 于是一个按钮被折成 `Bibli` / `othè` / `que` 三行，
/// 分段条从 40dp 被撑到 ~90dp，整页排版跟着往下跳（Android 模拟器实测，法语/俄语必现）。
/// 分段按钮的语义是「若干并列的互斥选项」，**它不该换行**；放不下就省略。
Widget segLabel(String zh, {double fontSize = 12.5}) => Text(
      tr(zh),
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      softWrap: false,
      style: TextStyle(fontSize: fontSize),
    );
