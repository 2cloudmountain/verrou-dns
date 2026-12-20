import 'package:verroudns_core/verroudns_core.dart';
import 'package:verroudns_daemon/src/assets/embedded_assets.g.dart';

/// The anti-bypass list built into the binary (PLAN §4.4).
AntiBypassList builtInAntiBypassList() =>
    AntiBypassList.parse(embeddedAntiBypass);

/// The block templates built into the binary (PLAN §3.2), sorted by id.
List<BlockTemplate> builtInTemplates() =>
    [for (final source in embeddedTemplates.values) BlockTemplate.parse(source)]
      ..sort((a, b) => a.id.compareTo(b.id));
