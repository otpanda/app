import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import 'account_security/listenable_projection.dart';
import 'service_directory.dart';
import 'service_logo.dart';

class PublicService {
  final String id, name, host;
  const PublicService(this.id, this.name, this.host);
}

class PublicServiceCatalog {
  final List<PublicService> services;
  final int fetchedAt;
  const PublicServiceCatalog(this.services, this.fetchedAt);
  static PublicServiceCatalog? _bundled;
  static Future<PublicServiceCatalog> bundled() async {
    if (_bundled != null) return _bundled!;
    final text = await rootBundle.loadString('assets/service-catalog.json');
    return _bundled = PublicServiceCatalog.parse(text);
  }

  factory PublicServiceCatalog.parse(String text) {
    if (utf8.encode(text).length > 1024 * 1024) {
      throw const FormatException('Catalog too large');
    }
    final data = jsonDecode(text);
    if (data is! Map<String, dynamic> ||
        data['source'] != 'https://api.2fa.directory/v3/all.json' ||
        data['license'] != 'MIT' ||
        data['attribution'] !=
            'Data sourced from 2FA Directory by 2factorauth.' ||
        data['signatureVerified'] != false ||
        data['fetchedAt'] is! int ||
        data['fetchedAt'] < 0 ||
        data['fetchedAt'] > 8640000000000000 ||
        data['sha256'] is! String ||
        !RegExp(r'^[a-f0-9]{64}$').hasMatch(data['sha256']) ||
        data['services'] is! List) {
      throw const FormatException('Invalid public catalog');
    }
    final rows = data['services'] as List;
    if (rows.isEmpty || rows.length > 5000) {
      throw const FormatException('Catalog row limit');
    }
    final ids = <String>{};
    final services = <PublicService>[];
    for (final row in rows) {
      if (row is! Map<String, dynamic> ||
          row.keys.toSet().difference({'id', 'name', 'host'}).isNotEmpty ||
          row['id'] is! String ||
          row['id'] != row['host'] ||
          row['id'].length > 128 ||
          !RegExp(r'^[a-z0-9-]+(?:\.[a-z0-9-]+)+$').hasMatch(row['id']) ||
          RegExp(r'^[0-9.]+$').hasMatch(row['id']) ||
          [
            '.local',
            '.localhost',
            '.internal',
          ].any((suffix) => (row['id'] as String).endsWith(suffix)) ||
          (row['id'] as String)
              .split('.')
              .any(
                (part) =>
                    part.length > 63 ||
                    part.startsWith('-') ||
                    part.endsWith('-'),
              ) ||
          !ids.add(row['id']) ||
          row['name'] is! String ||
          row['name'].trim().isEmpty ||
          row['name'].length > 120 ||
          RegExp(
            r'[\u{0}-\u{1f}\u{7f}-\u{9f}\u{ad}\u{600}-\u{605}\u{61c}\u{6dd}\u{70f}\u{890}-\u{891}\u{8e2}\u{180e}\u{200b}-\u{200f}\u{2028}-\u{202e}\u{2060}-\u{206f}\u{feff}\u{fff9}-\u{fffb}\u{110bd}\u{110cd}\u{13430}-\u{1345f}\u{1bca0}-\u{1bca3}\u{1d173}-\u{1d17a}\u{e0001}\u{e0020}-\u{e007f}]',
            unicode: true,
          ).hasMatch(row['name'])) {
        throw const FormatException('Invalid public service');
      }
      services.add(PublicService(row['id'], row['name'], row['host']));
    }
    return PublicServiceCatalog(List.unmodifiable(services), data['fetchedAt']);
  }

  /// Runtime catalogue from the cached or fetched directory. Rows must pass the
  /// same id and name rules as the bundled file. The id is the primary host,
  /// as in the bundled file. Rows that fail are left out, never repaired.
  factory PublicServiceCatalog.fromDirectory(
    List<DirectoryService> rows,
    int fetchedAt,
  ) {
    final seen = <String>{};
    final out = <PublicService>[];
    for (final r in rows) {
      if (isPublicServiceId(r.host) &&
          isPublicServiceName(r.name) &&
          seen.add(r.host)) {
        out.add(PublicService(r.host, r.name, r.host));
      }
    }
    return PublicServiceCatalog(List.unmodifiable(out), fetchedAt);
  }

  List<PublicService> search(String query) {
    final q = query.trim().toLowerCase();
    if (q.isEmpty) return const [];
    return services
        .where((s) => s.name.toLowerCase().contains(q) || s.host.contains(q))
        .take(20)
        .toList(growable: false);
  }
}

final _publicNameForbidden = RegExp(
  r'[\u{0}-\u{1f}\u{7f}-\u{9f}\u{ad}\u{600}-\u{605}\u{61c}\u{6dd}\u{70f}\u{890}-\u{891}\u{8e2}\u{180e}\u{200b}-\u{200f}\u{2028}-\u{202e}\u{2060}-\u{206f}\u{feff}\u{fff9}-\u{fffb}\u{110bd}\u{110cd}\u{13430}-\u{1345f}\u{1bca0}-\u{1bca3}\u{1d173}-\u{1d17a}\u{e0001}\u{e0020}-\u{e007f}]',
  unicode: true,
);

/// The id and name rules the bundled catalogue enforces on every row.
bool isPublicServiceId(String id) =>
    id.length <= 128 &&
    RegExp(r'^[a-z0-9-]+(?:\.[a-z0-9-]+)+$').hasMatch(id) &&
    !RegExp(r'^[0-9.]+$').hasMatch(id) &&
    !['.local', '.localhost', '.internal'].any(id.endsWith) &&
    !id
        .split('.')
        .any((p) => p.length > 63 || p.startsWith('-') || p.endsWith('-'));

bool isPublicServiceName(String name) =>
    name.trim().isNotEmpty &&
    name.length <= 120 &&
    !_publicNameForbidden.hasMatch(name);

class PublicServicePicker extends StatefulWidget {
  final ServiceDirectory? directory;
  const PublicServicePicker({super.key, this.directory});
  @override
  State<PublicServicePicker> createState() => _PublicServicePickerState();
}

final _publicCatalogReady = FutureProvider.autoDispose
    .family<void, ServiceDirectory>(
      (ref, directory) => directory.ensureReady(),
      retry: (_, _) => null,
    );

final _publicDirectoryRows = Provider.autoDispose
    .family<({List<DirectoryService> rows, int fetchedAt}), ServiceDirectory>(
      (ref, directory) => watchProjection(
        ref,
        directory,
        () => (rows: directory.services, fetchedAt: directory.fetchedAtMs),
      ),
    );

final _publicDirectoryCatalog = Provider.autoDispose
    .family<PublicServiceCatalog, ServiceDirectory>((ref, directory) {
      final rows = ref.watch(_publicDirectoryRows(directory));
      return PublicServiceCatalog.fromDirectory(rows.rows, rows.fetchedAt);
    });

final _publicDirectoryQuery = NotifierProvider<_PublicDirectoryQuery, String>(
  _PublicDirectoryQuery.new,
);

final class _PublicDirectoryQuery extends Notifier<String> {
  @override
  String build() => '';
  void update(String value) => state = value;
}

typedef _PickerFrame = ({
  DateTime checked,
  bool loading,
  bool available,
  bool emptyQuery,
  List<PublicService> results,
});

final _publicPickerFrame = Provider.autoDispose
    .family<_PickerFrame, ServiceDirectory>((ref, directory) {
      final ready = ref.watch(_publicCatalogReady(directory));
      final catalog = ref.watch(_publicDirectoryCatalog(directory));
      final query = ref.watch(_publicDirectoryQuery);
      return (
        checked: DateTime.fromMillisecondsSinceEpoch(
          catalog.fetchedAt,
          isUtc: true,
        ),
        loading: ready.isLoading,
        available: catalog.services.isNotEmpty,
        emptyQuery: query.trim().isEmpty,
        results: catalog.search(query),
      );
    });

class _PublicServicePickerState extends State<PublicServicePicker> {
  final _providers = ProviderContainer();
  ServiceDirectory get _directory =>
      widget.directory ?? ServiceDirectory.instance;

  @override
  void dispose() {
    _providers.dispose();
    super.dispose();
  }

  void _choose(ServiceDirectory directory, PublicService service) {
    if (!mounted ||
        !identical(directory, _directory) ||
        ModalRoute.of(context)?.isCurrent == false) {
      return;
    }
    final view = _providers.read(_publicPickerFrame(directory));
    if (!view.loading &&
        view.results.any(
          (row) => row.id == service.id && row.name == service.name,
        )) {
      Navigator.pop(context, service);
    }
  }

  @override
  Widget build(BuildContext context) => UncontrolledProviderScope(
    container: _providers,
    child: Consumer(
      builder: (context, ref, _) {
        final directory = _directory;
        return _build(
          context,
          directory,
          ref.watch(_publicPickerFrame(directory)),
        );
      },
    ),
  );

  Widget _build(
    BuildContext context,
    ServiceDirectory directory,
    _PickerFrame view,
  ) => AlertDialog(
    constraints: const BoxConstraints(maxWidth: 520),
    title: Row(
      children: [
        const Expanded(child: Text('Find a service')),
        IconButton(
          tooltip: 'Close service picker',
          onPressed: () => Navigator.pop(context),
          icon: const Icon(Icons.close),
        ),
      ],
    ),
    content: SizedBox(
      width: 440,
      height: 340,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const Text(
            'Public names only. Selecting a service does not connect it or recognize its OTP senders.',
          ),
          const SizedBox(height: 12),
          TextField(
            autofocus: true,
            maxLength: 120,
            decoration: const InputDecoration(
              labelText: 'Service name or website',
            ),
            onChanged: _providers.read(_publicDirectoryQuery.notifier).update,
          ),
          Expanded(
            child: view.loading
                ? const Center(child: CircularProgressIndicator())
                : !view.available
                ? const Text(
                    'Catalog unavailable. Close this picker and enter a custom label.',
                  )
                : ListView(
                    children: [
                      if (view.emptyQuery)
                        const Text(
                          'Type to search. You can always use a custom label instead.',
                        ),
                      if (!view.emptyQuery && view.results.isEmpty)
                        const Text(
                          'No matching service. Close this picker to use a custom label.',
                        ),
                      for (final service in view.results)
                        ListTile(
                          leading: ServiceAvatar(
                            directory: directory,
                            service: service.name,
                            serviceId: service.id,
                            color: Theme.of(context)
                                .colorScheme
                                .surfaceContainer,
                            ink: Theme.of(context).colorScheme.onSurface,
                          ),
                          title: Text(service.name),
                          subtitle: Text(service.host),
                          onTap: () => _choose(directory, service),
                        ),
                      const SizedBox(height: 12),
                      Text(
                        'Snapshot checked ${view.checked.toIso8601String().substring(0, 10)} UTC. Not proof of current service support.',
                      ),
                      const Text(
                        'Data sourced from 2FA Directory by 2factorauth. MIT license. https://2fa.directory',
                      ),
                    ],
                  ),
          ),
        ],
      ),
    ),
  );
}
