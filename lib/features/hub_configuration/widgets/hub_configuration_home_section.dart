import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../../common/app_locale.dart';
import '../../../common/app_motion.dart';
import '../../../controllers/hub_controller.dart';
import '../../../features/skill_sync/skill_sync.dart';
import '../../../screens/client_mcp_screen.dart';
import 'catalog_sync_card.dart';
import 'folder_resource_sync_card.dart';
import 'hub_configuration_bulk_card.dart';
import 'section_header.dart';

class HubConfigurationHomeSection extends StatelessWidget {
  const HubConfigurationHomeSection({super.key});

  @override
  Widget build(BuildContext context) {
    context.watch<HubController>();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SectionHeader(tr('Hub 配置', 'Hub configuration')),
        const SizedBox(height: 8),
        const HubConfigurationBulkCard(),
        const SizedBox(height: 16),
        SectionHeader(tr('MCP 清单', 'Catalog')),
        const SizedBox(height: 8),
        CatalogSyncCard(
          onOpenMcpSettings: () {
            pushAppPage<void>(context, const ClientMcpScreen());
          },
        ),
        const SizedBox(height: 16),
        SectionHeader(tr('文件夹资源', 'Folder resources')),
        const SizedBox(height: 8),
        LayoutBuilder(
          builder: (context, constraints) {
            final twoColumns = constraints.maxWidth >= 820;
            final cardWidth = twoColumns
                ? (constraints.maxWidth - 12) / 2
                : constraints.maxWidth;

            return Wrap(
              spacing: 12,
              runSpacing: 12,
              children: [
                for (final resource in AgentResourceKind.values.where(
                  (r) => r != AgentResourceKind.command,
                ))
                  SizedBox(
                    width: cardWidth,
                    child: FolderResourceSyncCard(resource: resource),
                  ),
              ],
            );
          },
        ),
      ],
    );
  }
}
