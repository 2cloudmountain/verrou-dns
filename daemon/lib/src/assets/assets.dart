import 'package:verroudns_core/verroudns_core.dart';
import 'package:verroudns_daemon/src/assets/embedded_assets.g.dart';

/// The anti-bypass list built into the binary (PLAN §4.4).
AntiBypassList builtInAntiBypassList() =>
    AntiBypassList.parse(embeddedAntiBypass);

/// The block templates built into the binary (PLAN §3.2): the
/// categories, then the services, each sorted by name.
List<BlockTemplate> builtInTemplates() =>
    [for (final source in embeddedTemplates.values) BlockTemplate.parse(source)]
      ..sort((a, b) {
        final byKind = a.kind.index.compareTo(b.kind.index);
        return byKind != 0 ? byKind : a.name.compareTo(b.name);
      });
