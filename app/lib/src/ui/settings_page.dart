import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:verroudns_app/src/desktop/login_item.dart';
import 'package:verroudns_app/src/state/notifications.dart';
import 'package:verroudns_app/src/state/providers.dart';
import 'package:verroudns_app/src/ui/format.dart';
import 'package:verroudns_app/src/ui/widgets.dart';
import 'package:verroudns_core/verroudns_core.dart';

/// Settings (PLAN §2.2): the NextDNS API key, the launch at login, and how
/// the app reaches the engine.
class SettingsPage extends ConsumerWidget {
  const SettingsPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) => ListView(
    padding: const EdgeInsets.all(24),
    children: [
      Text('Réglages', style: Theme.of(context).textTheme.headlineSmall),
      const SizedBox(height: 16),
      const _NextDnsCard(),
      const _LoginItemCard(),
      const _NotificationsCard(),
      const _ConnectionCard(),
    ],
  );
}

class _NextDnsCard extends ConsumerStatefulWidget {
  const _NextDnsCard();

  @override
  ConsumerState<_NextDnsCard> createState() => _NextDnsCardState();
}

class _NextDnsCardState extends ConsumerState<_NextDnsCard> {
  final _key = TextEditingController();
  var _visible = false;
  var _busy = false;

  @override
  void dispose() {
    _key.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    final key = _key.text.trim();
    if (key.isEmpty) return;
    setState(() => _busy = true);
    try {
      final status = await ref.read(apiProvider).setup(key);
      // NextDNS may take seconds: the page may be gone (Riverpod refuses
      // `ref` then). The engine's state.changed brings the status anyway.
      if (!mounted) return;
      ref.read(statusProvider.notifier).accept(status);
      _key.clear();
      showInfo(
        context,
        'Clé enregistrée. Profil NextDNS : ${status.profileId ?? '?'}.',
      );
    } on ApiException catch (e) {
      if (mounted) showError(context, e);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final profileId = ref.watch(
      statusProvider.select((s) => s.status?.profileId),
    );
    return SectionCard(
      title: 'NextDNS',
      icon: Icons.cloud_outlined,
      children: [
        Text(
          profileId != null
              ? 'Configuré : profil $profileId. Saisir une nouvelle '
                    'clé la remplace.'
              : 'Pas encore configuré. Collez votre clé API NextDNS (page '
                    '« Account » du site NextDNS). Le moteur crée et gère un '
                    'profil dédié.',
        ),
        const SizedBox(height: 12),
        TextField(
          key: const ValueKey('api-key'),
          controller: _key,
          obscureText: !_visible,
          autocorrect: false,
          enableSuggestions: false,
          enabled: !_busy,
          decoration: InputDecoration(
            labelText: 'Clé API NextDNS',
            suffixIcon: IconButton(
              tooltip: _visible ? 'Masquer' : 'Afficher',
              icon: Icon(_visible ? Icons.visibility_off : Icons.visibility),
              onPressed: () => setState(() => _visible = !_visible),
            ),
          ),
          onChanged: (_) => setState(() {}),
          onSubmitted: (_) => _submit(),
        ),
        const SizedBox(height: 12),
        Row(
          children: [
            FilledButton(
              key: const ValueKey('api-key-save'),
              onPressed: _busy || _key.text.trim().isEmpty ? null : _submit,
              child: const Text('Enregistrer la clé'),
            ),
            if (_busy) ...[
              const SizedBox(width: 16),
              const SizedBox.square(
                dimension: 20,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
            ],
          ],
        ),
        const SizedBox(height: 8),
        Text(
          'La clé va au moteur, qui la garde (chiffrée par le système une fois '
          'installé). L’app ne la conserve pas.',
          style: Theme.of(context).textTheme.bodySmall,
        ),
      ],
    );
  }
}

class _LoginItemCard extends ConsumerStatefulWidget {
  const _LoginItemCard();

  @override
  ConsumerState<_LoginItemCard> createState() => _LoginItemCardState();
}

class _LoginItemCardState extends ConsumerState<_LoginItemCard> {
  bool? _enabled;
  var _busy = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  LoginItem? get _item => ref.read(loginItemProvider);

  Future<void> _load() async {
    final item = _item;
    if (item == null) return;
    try {
      final enabled = await item.isEnabled();
      if (mounted) setState(() => _enabled = enabled);
    } on Object catch (e) {
      if (mounted) setState(() => _error = '$e');
    }
  }

  Future<void> _set(bool enabled) async {
    final item = _item;
    if (item == null) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      enabled ? await item.enable() : await item.disable();
      final now = await item.isEnabled();
      if (mounted) setState(() => _enabled = now);
    } on Object catch (e) {
      if (mounted) setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final item = ref.watch(loginItemProvider);
    return SectionCard(
      title: 'Démarrage',
      icon: Icons.power_settings_new,
      children: [
        if (item == null)
          const Text('Non disponible sur ce système.')
        else ...[
          SwitchListTile(
            key: const ValueKey('login-item'),
            contentPadding: EdgeInsets.zero,
            title: const Text('Ouvrir l’app à l’ouverture de session'),
            subtitle: const Text(
              'Elle démarre cachée, avec seulement son icône dans la zone de '
              'notification (Windows) ou la barre des menus (macOS).',
            ),
            value: _enabled ?? false,
            onChanged: _enabled == null || _busy ? null : _set,
          ),
          Text(
            'Réglage de votre session : ${item.location}',
            style: Theme.of(context).textTheme.bodySmall,
          ),
          if (_error case final error?)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Notice(error, kind: NoticeKind.error),
            ),
        ],
        const SizedBox(height: 8),
        Text(
          'Le blocage ne dépend pas de l’app : il est assuré par le moteur '
          '(service système). Quitter l’app ne l’arrête pas.',
          style: Theme.of(context).textTheme.bodySmall,
        ),
      ],
    );
  }
}

class _ConnectionCard extends ConsumerWidget {
  const _ConnectionCard();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final source = ref.watch(credentialsProvider);
    final engine = ref.watch(
      statusProvider.select(
        (s) => s.status == null
            ? null
            : '${s.status!.version} (${s.status!.buildMode})',
      ),
    );
    final token =
        source.tokenFile ??
        'introuvable (${source.candidateFiles.join(' ; ')})';
    return SectionCard(
      title: 'Connexion au moteur',
      icon: Icons.cable,
      children: [
        InfoRow('API locale', '127.0.0.1:${source.port}'),
        InfoRow('Jeton', token),
        const InfoRow('App', '$kVerrouVersion ($kBuildModeLabel)'),
        InfoRow('Moteur', engine ?? 'injoignable'),
      ],
    );
  }
}

/// When and about what the app warns (proposal §3.5).
class _NotificationsCard extends ConsumerWidget {
  const _NotificationsCard();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final settings = ref.watch(notificationSettingsProvider);
    final controller = ref.read(notificationSettingsProvider.notifier);
    return SectionCard(
      title: 'Notifications',
      icon: Icons.notifications_outlined,
      children: [
        SwitchListTile(
          key: const ValueKey('notifications-enabled'),
          contentPadding: EdgeInsets.zero,
          title: const Text('Prévenir avant un changement'),
          subtitle: const Text(
            'Dans l’app et dans l’icône de la barre des menus (ou des '
            'tâches).',
          ),
          value: settings.enabled,
          onChanged: (v) => controller.change(settings.copyWith(enabled: v)),
        ),
        if (settings.enabled) ...[
          const SizedBox(height: 8),
          const Text('Combien de temps avant :'),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 4,
            children: [
              for (final lead in kNotificationLeads)
                ChoiceChip(
                  key: ValueKey('notification-lead-${lead.inMinutes}'),
                  label: Text(formatLockDuration(lead)),
                  selected: settings.lead == lead,
                  onSelected: (_) =>
                      controller.change(settings.copyWith(lead: lead)),
                ),
            ],
          ),
          const SizedBox(height: 8),
          for (final kind in kNotifiableKinds)
            CheckboxListTile(
              key: ValueKey('notification-kind-${kind.jsonName}'),
              contentPadding: EdgeInsets.zero,
              dense: true,
              title: Text(transitionLabel(kind)),
              value: settings.kinds.contains(kind),
              onChanged: (v) => controller.change(
                settings.copyWith(
                  kinds: v ?? false
                      ? {...settings.kinds, kind}
                      : ({...settings.kinds}..remove(kind)),
                ),
              ),
            ),
        ],
      ],
    );
  }
}
