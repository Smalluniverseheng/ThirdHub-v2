// 「厂商公开 / 免费开放数据源」清单页（全盘升级任务 #208）
//
// 移动端面向大众、准备上架苹果 → 这一页只展示 kPublicDataSources 里
// isMobilePublicSourceAllowed() 放行的条目；第三方内容源不在这里，
// 也不允许通过任何入口下发到移动端。
//
// 密钥不在这里重复实现：点「填写密钥」直接进已有的统一密钥库页面，
// 沿用 api_keys.dart 的厂商归一化（一把 Key 全模块复用）。
//
// ★4.81.129：迁移到统一页面骨架 ThPage / ThCard / ThSectionTitle ——
//   标题栏、分组标题、卡片、空态、安全区全部走设计系统，不再各自搭。
import 'package:flutter/material.dart';

import 'api_keys_page.dart';
import 'i18n.dart';
import 'in_app_open.dart';
import 'public_data_sources.dart';
import 'ui/th_page.dart';

/// 类别标签用技术名词（多语言里这些词本来就通用），避免又新增一批待译文案。
const Map<String, String> kSourceCategoryLabels = <String, String>{
  SourceCategory.ai: 'AI',
  SourceCategory.tts: 'TTS',
  SourceCategory.translate: 'Translate',
  SourceCategory.metadata: 'Metadata',
  SourceCategory.weather: 'Weather',
  SourceCategory.geo: 'Geo',
  SourceCategory.search: 'Search',
};

class PublicSourcesPage extends StatelessWidget {
  const PublicSourcesPage({super.key});

  Future<void> _open(BuildContext context, String url) async {
    final uri = Uri.tryParse(url);
    if (uri == null) return;
    // ★4.81.75：改走内置浏览器，不再把用户踢到系统浏览器。
    await InAppOpen.url(context, uri.toString());
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final list = mobileVisibleSources();
    final groups = <String, List<PublicDataSource>>{};
    for (final s in list) {
      groups.putIfAbsent(s.category, () => <PublicDataSource>[]).add(s);
    }

    return ThPage(
      title: tr('公开数据源'),
      subtitle: tr('共 {n} 项').replaceAll('{n}', '${list.length}'),
      state: list.isEmpty ? ThPageState.empty : ThPageState.content,
      emptyHint: const ThPageHint(
        icon: Icons.public_off_outlined,
        title: '当前没有可用的公开接口',
        detail: '换个网络或稍后再来看看',
      ),
      padBody: false,
      body: ListView(
        padding: const EdgeInsets.fromLTRB(0, 0, 0, Gap.xl),
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: Gap.md),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  tr('厂商官方开放接口'),
                  style: Types.h2.copyWith(
                    color: cs.onSurface,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: Gap.sm),
                Text(
                  tr('只列厂商官方公开、免费开放的接口；密钥由你自己申请填写。第三方内容源不在移动端，它们在桌面端管理后台。'),
                  style: Types.caption.copyWith(
                    color: cs.outline,
                    height: 1.5,
                  ),
                ),
              ],
            ),
          ),
          for (final cat in SourceCategory.all)
            if (groups[cat] != null) ...[
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: Gap.md),
                child: ThSectionTitle(kSourceCategoryLabels[cat] ?? cat),
              ),
              for (final s in groups[cat]!)
                Padding(
                  padding: const EdgeInsets.fromLTRB(Gap.md, 0, Gap.md, Gap.sm),
                  child: ThCard(
                    padding: const EdgeInsets.all(Gap.md),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(children: [
                          Expanded(
                            child: Text(
                              s.name,
                              style: Types.title.copyWith(
                                color: cs.onSurface,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                          const SizedBox(width: Gap.sm),
                          Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: Gap.sm, vertical: 3),
                            decoration: BoxDecoration(
                              color: s.needsKey
                                  ? cs.tertiaryContainer
                                  : cs.secondaryContainer,
                              borderRadius: BorderRadius.circular(Radii.sm),
                            ),
                            child: Text(
                              s.needsKey ? tr('需要密钥') : tr('无需密钥'),
                              style: Types.micro.copyWith(
                                color: s.needsKey
                                    ? cs.onTertiaryContainer
                                    : cs.onSecondaryContainer,
                              ),
                            ),
                          ),
                        ]),
                        const SizedBox(height: Gap.sm),
                        Text(
                          s.freeQuota,
                          style: Types.caption.copyWith(
                            color: cs.outline,
                            height: 1.4,
                          ),
                        ),
                        const SizedBox(height: Gap.xs),
                        Wrap(spacing: Gap.sm, children: [
                          TextButton(
                            onPressed: () => _open(context, s.docUrl),
                            child: Text(tr('官方文档'), style: Types.body),
                          ),
                          TextButton(
                            onPressed: () => _open(context, s.homeUrl),
                            child: Text(tr('官网'), style: Types.body),
                          ),
                          if (s.needsKey)
                            TextButton(
                              onPressed: () => Navigator.push(
                                context,
                                MaterialPageRoute(
                                  builder: (_) => const ApiKeysPage(),
                                ),
                              ),
                              child: Text(tr('填写密钥'), style: Types.body),
                            ),
                        ]),
                      ],
                    ),
                  ),
                ),
            ],
        ],
      ),
    );
  }
}
